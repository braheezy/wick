"""Native detector and verified guest index. Run via zig build scale-bench."""

from collections import deque
from contextlib import ExitStack
import hashlib
import json
import math
import os
from pathlib import Path
import re
import resource
from statistics import median
import struct
import subprocess
import sys
import tempfile
import threading
import time

from discovery_bench import now_ns
import assembly_bench as assembly

PREEMPT = ("small", "large", "adaptive")
WRITES = ("fragmented", "batch4", "batch16")
RETIRE = ("retire1", "retire4", "retire16")
CHECKED = ("observe4", "stop4")
FRAMED = WRITES + RETIRE + CHECKED
CANCEL_POLICIES = PREEMPT + FRAMED
WAITS = ("poll", "backoff", "wake", "notify", "shared", "second", "quiet", "output", "single", "burst") + CANCEL_POLICIES
CASES = ("overwrite", "atomic", "remove", "move", "create")
MODES = ("explicit", "scan", "vnode", "directory", "recursive")


def name(root, index):
    return root / f"pkg{index // 12}/part{index % 12}"


def data(index, version):
    return struct.pack("<II", index, version) * 16


NOTIFIED = ("notified", "notifydelay", "notifyfault")
PARKED = ("parked", "parkdelay", "parkfault") + NOTIFIED
BATCH_MODES = ("batched", "faults", "delayed") + PARKED
STRESS_MODES = ("stress", "rollback", "selective") + BATCH_MODES


def editor(root, count, build=False, hints=True, graph=False, recovery=False, snapshot=None):
    # No detector, journal, or expected keys are visible to the writer.
    for step in range(1, 24):
        command = sys.stdin.readline()
        if snapshot in STRESS_MODES:
            for attempt in range(assembly.conflicts(step - 1)):
                if command != "inject\n":
                    raise RuntimeError("missing injection")
                batch = snapshot if snapshot in BATCH_MODES else None
                cpu_start = time.thread_time_ns()
                work = assembly.inject(root, step - 1, attempt, revert=snapshot != "stress", batch=batch)
                print(now_ns(), *work, time.thread_time_ns() - cpu_start, flush=True)
                command = sys.stdin.readline()
        if command != "edit\n":
            break
        case = (step - 1) % 5
        if build:
            if snapshot:
                cpu_start = time.thread_time_ns()
                # The last generation coalesces two writes. Give the first
                # its own even version so no completed version is reused.
                version = 174 if step == 22 else min(step, 22) * 8
                assembly.epoch(root, version - 1)
            mask = assembly.edit(root, step, graph, recovery, snapshot in STRESS_MODES)
            if snapshot:
                assembly.epoch(root, version)
            if snapshot:
                print(now_ns(), time.thread_time_ns() - cpu_start, flush=True)
            elif hints:
                print(now_ns(), mask, flush=True)
            else:
                print(now_ns(), flush=True)
            continue
        elif step == 23:
            tmp = root / "pkg0/.saving"
            tmp.write_bytes(data(0, step))
            tmp.replace(name(root, 0))
        elif step <= 20 and case == 0:
            path = name(root, 0)
            old = path.stat()
            with path.open("r+b") as out:
                out.write(data(0, step))
            os.utime(path, ns=(old.st_atime_ns, old.st_mtime_ns))
        elif step > 20 or case == 1:
            path = name(root, count - 2)
            tmp = path.with_suffix(".saving")
            tmp.write_bytes(data(count - 2, step))
            tmp.replace(path)
        elif case == 2:
            name(root, count - 1).unlink()
        elif case == 3:
            name(root, 23).rename(name(root, count - 1))
        else:
            name(root, 23).write_bytes(data(23, step))
        print(now_ns(), flush=True)


def reference(state, step):
    # Construct a clean root from all expected bytes outside the timed interval.
    last = len(state) - 1
    ids = []
    if step:
        if step > 20 or step % 5 == 2:
            ids = [last - 1]
            state[last - 1] = data(last - 1, step)
            if step == 22:
                ids.insert(0, 0)
                state[0] = data(0, 23)
        elif step % 5 == 1:
            ids = [0]
            state[0] = data(0, step)
        elif step % 5 == 3:
            ids = [last]
            state[last] = None
        elif step % 5 == 4:
            ids = [23, last]
            state[last], state[23] = state[23], None
        else:
            ids = [23]
            state[23] = data(23, step)
    keys = [hashlib.sha256(x).digest() if x is not None else bytes(32) for x in state]
    packages = [hashlib.sha256(b"".join(keys[i:i + 12])).digest() for i in range(0, len(keys), 12)]
    return ids, hashlib.sha256(b"".join(packages)).digest(), packages[0].hex()


def change(child, changes=None, command=b"edit\n", work=None, editor_cpu=None):
    start = now_ns()
    child.stdin.write(command)
    child.stdin.flush()
    result = child.stdout.readline().split()
    if work is not None:
        size, elapsed, cpu, total_cpu = map(int, result[1:])
        work["editor_cpu_ms"] += total_cpu / 1e6
        work["batch_bytes"] += size
        work["prepare_ms"] += elapsed / 1e6
        work["prepare_cpu_ms"] += cpu / 1e6
    elif editor_cpu is not None:
        _, cpu = result
        editor_cpu.append(int(cpu) / 1e6)
    elif changes is not None:
        if len(result) != 2 or int(result[1]) not in (0, 1, 2, 4, 8):
            raise RuntimeError("bad assembly edit")
        changes.append(int(result[1]))
    elif len(result) != 1:
        raise RuntimeError("unexpected editor hints")
    done = int(result[0])
    if not start <= done <= now_ns():
        raise RuntimeError("invalid editor completion time")
    return done


def send(detector, cmd):
    detector.stdin.write(cmd)
    detector.stdin.flush()
    return detector.stdout.readline().split()


def reconcile(detector, writer, expected, step, changes=None):
    if detector is None:
        if step == 22:
            change(writer, changes)
        return expected, step in (0, 21, 22), dict(cpu_ms=0, rss=0, watches=0, meta=0, hashed=0,
                                                  dirty=0)
    report = send(detector, {21: b"l", 22: b"r"}.get(step, b"s"))
    if step == 22:
        if report != [b"race"]:
            raise RuntimeError("missing mid-scan barrier")
        change(writer)
        report = send(detector, b"a")
    cpu, rss, watches, meta, hashed, dirty, full, streams, *ids = map(int, report)
    required = step in (0, 21, 22)
    recursive = detector.args[-1] == "recursive"
    if recursive and not full and (required or ids != expected):
        # Independent fixture oracle caught incomplete delivery. Rebuild before publishing.
        retry = list(map(int, send(detector, b"l")))
        cpu += retry[0]
        rss, watches, streams = retry[1], retry[2], retry[7]
        meta += retry[3]
        hashed += retry[4]
        dirty += retry[5]
        full, ids = retry[6], retry[8:]
        if not full:
            raise RuntimeError("missing recovery baseline")
    if (required and not full) or (full and not required and not recursive) or (not full and ids != expected):
        raise RuntimeError(f"unexpected detector reply {report}, expected {expected}")
    return ids, bool(full), dict(cpu_ms=cpu / 1e6, rss=rss, streams=streams, watches=watches, meta=meta,
                                hashed=hashed, dirty=dirty, rebuilt=full)


def publish(root, groups, step, ids, full, key):
    values = [0] * 8 if full else ids + [0] * (8 - len(ids))
    raw = struct.pack("<HBB8H32s", groups, step, 255 if full else len(ids), *values, key)
    tmp = root / ".pending"
    tmp.write_bytes(raw)
    tmp.replace(root / ".batch")


def measure(vm, writer, detector, root, groups, references, signal, policy, build, delta, observer, graph, reuse, snapshot):
    pending_marker = None
    published_at = None
    completion_ms = []
    wake_ms = []
    timeouts = cancellations = 0
    waits = []
    lifecycle = None
    stress = snapshot in STRESS_MODES
    selective = snapshot == "selective" or snapshot in BATCH_MODES
    history = deque(maxlen=16)
    rows = []
    cpu = None
    step = 0
    verified = None
    previous = bytes(32)
    released = False
    cancelled = False
    samples = []
    probes = []
    resources = {}
    try:
        for line in vm.stdout:
            history.append(line)
            if "Kernel panic" in line:
                raise RuntimeError("guest panic")
            if "VM resources released" in line:
                released = True
            match = re.search(r"cycle_cpu_ns=(\d+) wall_ns=(\d+) requests=(\d+) read_bytes=(\d+)", line)
            if match:
                cpu, wall, requests, read_bytes = map(int, match.groups())
            window = re.search(r"cancel_window=([A-T])", line)
            if window:
                if ord(window[1]) - 64 != step or "requested" in row:
                    raise RuntimeError("stale cancel window")
                row["requested"] = now_ns()
                vm.stdin.buffer.write(bytes([128 + step]))
                vm.stdin.flush()
            observed = re.search(r"observed (\d+) records=(\d+) further=(\d+)", line)
            if observed and policy in CHECKED:
                edit, records, further = map(int, observed.groups())
                if edit != step or further > row["late_bytes"] or "further" in row:
                    raise RuntimeError("invalid kill observation")
                row.update(records=records, further=further)
            late = re.search(r"late_bytes=(\d+)", line)
            if late:
                row["late_bytes"] = int(late[1])
            end_cancel = re.search(r"cancel_end=(\d+) arrival=(\d+) discarded=(\d+) full_at=(\d+)", line)
            if end_cancel:
                end, arrived, discarded, full_at = map(int, end_cancel.groups())
                requested = row.pop("requested")
                if not requested <= arrived <= end:
                    raise RuntimeError("invalid cancellation timestamps")
                if policy not in FRAMED and (step % 2 == 1) != (full_at == 0):
                    raise RuntimeError("wrong cancellation arm")
                if policy in FRAMED and step % 2 and full_at:
                    raise RuntimeError("paused fragment unexpectedly complete")
                # A live sender can finish after revocation switches to discard mode.
                row["in_flight"] = int(step % 2 == 0 and (not full_at or arrived < full_at))
                row.update(arrival_ms=(end - arrived) / 1e6, request_ms=(end - requested) / 1e6,
                           discarded_bytes=discarded)
            retired = re.search(r"retired=([A-T]) kill_ns=(\d+) package=([0-9a-f]{64})", line)
            if retired:
                if ord(retired[1]) - 64 != step or retired[3] != package or "kill_ms" in row:
                    raise RuntimeError("stale producer or wrong package digest")
                row["kill_ms"] = int(retired[2]) / 1e6
            resident = re.search(r"stream_resident=(\d+)", line)
            if resident:
                resources["resident_mib"] = int(resident[1]) / (1 << 20)
            tx = re.search(r"stream_tx writes=(\d+) bytes=(\d+) peak=(\d+) scratch=(\d+)", line)
            if tx:
                writes, size, peak_write, scratch = map(int, tx.groups())
                if not writes or not 0 < peak_write <= scratch:
                    raise RuntimeError("invalid console write counters")
                resources.update(writes=writes, wire_bytes=size, peak_write=peak_write, scratch=scratch)
            fragment = re.search(r"fragment_bytes=(\d+) stale=(\d+) stalls=(\d+) rx=(\d+) chunks=(\d+)", line)
            if fragment:
                extra, stale, stalls, rx, chunks = map(int, fragment.groups())
                if stale != 19 or stalls != 20:
                    raise RuntimeError("missing stale record or interrupted header")
                resources.update(rx=rx, chunks=chunks, fragment_bytes=extra, stale=stale, stalls=stalls)
            peak = re.search(r"build_peak=(\d+) retained=(\d+)", line)
            if peak:
                resources.update(peak_bytes=int(peak[1]), receiver_bytes=int(peak[2]))
            stream = re.search(r"\] cycle stream (\d+) (\d+) (\d+)", line)
            if stream:
                index, transfer, cancel = map(int, stream.groups())
                if index != step or not 1 <= index <= 20 or not transfer or "cancel_ms" in row:
                    raise RuntimeError("unexpected stream completion")
                row.update(cancel_ms=cancel / 1e6, transfer_ms=transfer / 1e6,
                           total_cpu_ms=(cpu - before_edit) / 1e6,
                           total_ms=(wall - prompt) / 1e6)
            sizes = re.search(r"probe_session_bytes=(\d+) console_bytes=(\d+)", line)
            if sizes:
                resources = dict(session_bytes=int(sizes[1]), console_bytes=int(sizes[2]))
            reply = re.search(r"\] probe (\d+)", line)
            if reply and 1 <= step <= 20:
                probes.append(int(reply[1]) / 1e6)
                row["probes"] = row.get("probes", 0) + 1
            peer = re.search(r"peer_ns=(\d+) at_ns=(\d+)", line)
            if peer:
                latency, at = map(int, peer.groups())
                if done <= at <= reconciled:
                    row["during"] += 1
                if step <= 20:
                    samples.append(latency / 1e6)
            awake = re.search(r"awake_ns=(\d+)", line)
            if awake:
                row["wake_ms"] = (int(awake[1]) - sent) / 1e6
            if "] cycle cancel" in line:
                if "] cycle cancelled" in line:
                    cancelled = True
                else:
                    # Let the guest enter its final wait before closing the writer.
                    time.sleep(.010)
                    vm.stdin.close()
            if "] cycle edit" in line:
                step += 1
                expected, key, package = references[step]
                before_edit, before_requests, prompt = cpu, requests, wall
                changes = [] if build and delta and observer is None else None
                driver_start = time.thread_time_ns()
                editor_cpu = [] if snapshot else None
                done = change(writer, changes, editor_cpu=editor_cpu)
                started = time.thread_time_ns()
                if observer is not None:
                    if step in (12, 18) or (reuse is not None and step == 15):
                        observer.drop()
                    barrier = (lambda: change(writer, editor_cpu=editor_cpu)) if step == 22 else None
                    bits, full, retries = observer.reconcile(barrier)
                    if step == 22 and not retries:
                        raise RuntimeError("mid-pass rename was not detected")
                    full = full or step == 21
                    ids = [0]
                    key = bytes((ord("D"), step - 1, step, bits)) + bytes(28)
                    if graph:
                        key = bytes((ord("G"), step - 1, step, bits)) + observer.changed.to_bytes(12, "little") + bytes(16)
                    row = dict(watches=observer.watch_count, hashed=observer.hashed,
                               dirty=bits, retries=retries, rescan=int(full), opens=observer.opens,
                               metadata=observer.metadata, bytes_hashed=observer.bytes_hashed)
                    if hasattr(observer, "metadata_bytes"):
                        row["metadata_bytes"] = observer.metadata_bytes
                else:
                    ids, full, row = reconcile(detector, writer, expected, step, changes)
                    if delta:
                        key = assembly.notification(step, changes, previous)
                        previous = key
                if build:
                    helper_cpu = observer.cpu_ns if observer is not None else 0
                    row["detection_cpu_ms"] = (time.thread_time_ns() - started + helper_cpu) / 1e6
                if snapshot:
                    observer_cpu = helper_cpu
                    row.update(editor_cpu_ms=sum(editor_cpu), marker_probes=0, marker_requests=0,
                               marker_bytes=0, marker_cpu_ms=0, marker_ms=0, batch_bytes=0,
                               prepare_ms=0, prepare_cpu_ms=0, hits=0, fallbacks=0)
                reconciled = now_ns()
                row["during"] = 0
                row["detect_ms"] = (reconciled - done) / 1e6
                publish(root, groups, step, ids, full, key)
                sent = now_ns()
                if os.pwrite(signal.fileno(), bytes([step]), 0) != 1:
                    raise RuntimeError("short generation write")
                if vm.stdin:
                    # Duplicate the recovery signal to exercise stale delivery.
                    vm.stdin.buffer.write(bytes([step]) * (2 if step == 21 else 1))
                    vm.stdin.flush()
            if build:
                treatment = re.search(r"editor timeout_ns=(\d+) cancel_ns=(\d+)", line)
                if treatment:
                    if step != 20 or snapshot not in PARKED or lifecycle is not None:
                        raise RuntimeError("unexpected wait lifecycle report")
                    lifecycle = [int(treatment[i]) / 1e6 for i in (1, 2)]
                stamp = re.search(r"published_ns=(\d+)", line)
                if stamp:
                    published_at = int(stamp[1])
                if "] publication cancelled" in line:
                    if snapshot != "notifyfault" or step != 16 or discarded != 1 or cancellations:
                        raise RuntimeError("unexpected publication cancellation")
                    cancellations += 1
                if "] publication timeout" in line:
                    if snapshot != "notifyfault" or step != 9 or timeouts:
                        raise RuntimeError("unexpected publication timeout")
                    timeouts += 1
                if "] cycle inject " in line:
                    if pending_marker is not None:
                        raise RuntimeError("overlapping marker probes")
                    pending_marker = requests, read_bytes, cpu, wall
                    if not stress or line.split()[-1] != assembly.HOOKS.get(step) or injected != discarded:
                        raise RuntimeError("unexpected snapshot hook")
                    tag = (step - 1) * 3 + injected
                    if snapshot in NOTIFIED:
                        vm.stdin.buffer.write(bytes([64 + tag]))
                        vm.stdin.flush()
                    cancel_wait = snapshot == "notifyfault" and step == 16 and injected == 1
                    if cancel_wait:
                        vm.stdin.buffer.write(bytes([252]))
                        vm.stdin.flush()
                    completed = change(writer, command=b"inject\n", work=row)
                    sent_wake = None
                    if cancel_wait:
                        # The cancelled attempt's late completion must be ignored.
                        vm.stdin.buffer.write(bytes([160 + tag]))
                        vm.stdin.flush()
                    elif snapshot in NOTIFIED and not (snapshot == "notifyfault" and step == 9):
                        # Replay stale and duplicate completions around the live one.
                        signal_bytes = bytes([160 + tag])
                        if snapshot == "notifyfault":
                            signal_bytes = bytes([159 + tag]) + signal_bytes * 2
                        sent_wake = now_ns()
                        vm.stdin.buffer.write(signal_bytes)
                        vm.stdin.flush()
                    injected += 1
                published = re.search(r"cycle published probes=(\d+)", line)
                if published:
                    limit = 128 if snapshot in PARKED else 1024
                    count = int(published[1])
                    if pending_marker is None or not 1 <= count <= limit:
                        raise RuntimeError("unmatched marker publication")
                    if published_at is None:
                        raise RuntimeError("missing verification timestamp")
                    # An immediate polling read can beat the editor timestamp
                    # taken just after its atomic rename.
                    completion_ms.append((published_at - completed) / 1e6)
                    if sent_wake is not None:
                        if sent_wake > published_at:
                            raise RuntimeError("verification preceded wake")
                        wake_ms.append((published_at - sent_wake) / 1e6)
                    published_at = None
                    req0, bytes0, cpu0, wall0 = pending_marker
                    pending_marker = None
                    elapsed = (wall - wall0) / 1e6
                    waits.append(elapsed)
                    row["marker_probes"] += count
                    row["marker_requests"] += requests - req0
                    row["marker_bytes"] += read_bytes - bytes0
                    row["marker_cpu_ms"] += (cpu - cpu0) / 1e6
                    row["marker_ms"] += elapsed
                if "] retry batch " in line:
                    fallback = snapshot in ("faults", "parkfault", "notifyfault") and step in assembly.BATCH_FAULTS
                    result = "fallback" if fallback else "hit"
                    if snapshot not in BATCH_MODES or not discarded or line.split()[-1] != result:
                        raise RuntimeError("unexpected batch outcome")
                    row[result + "s"] += 1
                discard = re.search(r"cycle discard (\d+) runs=(\d+) units=(\d+) mask=(\d+)", line)
                if discard:
                    if not stress or int(discard[1]) != step or injected != discarded + 1:
                        raise RuntimeError("unmatched snapshot discard")
                    expected_units = assembly.discarded_units(step, discarded, selective)
                    if int(discard[3]) != expected_units or int(discard[2]) != bin(expected_units).count("1"):
                        raise RuntimeError(f"wrong discarded units at {step}/{discarded}: {discard[3]}")
                    if discarded and int(discard[4]) != 15:
                        raise RuntimeError("retry skipped full source hashing")
                    discarded += 1
                    row["discarded"] = discarded
                    row["rejected_runs"] = row.get("rejected_runs", 0) + int(discard[2])
                    row["verify_requests"] = row.get("verify_requests", 0) + requests - phase_start[0]
                    row["verify_cpu_ms"] = row.get("verify_cpu_ms", 0) + (cpu - phase_start[2]) / 1e6
                    phase_start = (requests, read_bytes, cpu)
                    started = time.thread_time_ns()
                    observer.reconcile()
                    observer_cpu += observer.cpu_ns
                    row["detection_cpu_ms"] += (time.thread_time_ns() - started + observer.cpu_ns) / 1e6
                if "] snapshot exhausted" in line:
                    if not stress or step != 16 or discarded != 3 or verified is not None or checked is not None:
                        raise RuntimeError("unexpected snapshot exhaustion")
                    verified = checked = step
                    row.update(assembler_runs=0, object_bytes=0)
                if "] cycle source" in line:
                    source_start = requests
                    phase_start = (requests, read_bytes, cpu)
                if "] cycle assemble" in line or "] cycle verify" in line:
                    phase = "hash" if "] cycle assemble" in line else "asm"
                    if step:
                        row[phase + "_requests"] = row.get(phase + "_requests", 0) + requests - phase_start[0]
                        row[phase + "_bytes"] = row.get(phase + "_bytes", 0) + read_bytes - phase_start[1]
                        row[phase + "_cpu_ms"] = row.get(phase + "_cpu_ms", 0) + (cpu - phase_start[2]) / 1e6
                    phase_start = (requests, read_bytes, cpu)
                mask = re.search(r"source_mask=(\d+) rebuilt=(\d+) object_bytes=(\d+)", line)
                if mask:
                    expected_mask = assembly.expected_mask(step, delta, graph, reuse)
                    if stress and (discarded or step == 17):
                        expected_mask = 15
                    if int(mask[1]) != expected_mask:
                        raise RuntimeError(f"unexpected dependency mask at generation {step}")
                    if graph and int(mask[2]) != assembly.rebuilt(step, reuse is not None, stress, selective):
                        raise RuntimeError(f"wrong rebuilt units at generation {step}: {mask[2]}")
                    if step:
                        row["object_bytes"] = int(mask[3])
                    checked = step
                if "] object " in line:
                    if verified is not None or (stress and step == 16):
                        raise RuntimeError("unexpected object report")
                    expected_report = build[1][step]
                    if selective:
                        status, _, digest = expected_report
                        units = assembly.rebuilt(step, recovery=True, stress=True, selective=True)
                        expected_report = (status, bin(units).count("1"), digest)
                    attempts = assembly.verify(line, step, expected_report)
                    verified = step
                    if step:
                        row["assembler_runs"] = attempts
            if "] cycle begin" in line:
                injected = discarded = 0
                verified = checked = source_start = None
                start_cpu, first = cpu, requests
            match = re.search(r"\] cycle built (\d+) (\d+)", line)
            if match:
                if pending_marker is not None:
                    raise RuntimeError("missing marker publication")
                if step and snapshot in BATCH_MODES:
                    if row["hits"] + row["fallbacks"] != min(discarded, 2):
                        raise RuntimeError("missing retry batch result")
                if stress and (injected != discarded or discarded != assembly.conflicts(step)):
                    raise RuntimeError("missing snapshot conflict")
                if int(match[1]) != step or (build and (verified != step or checked != step or source_start is None)):
                    raise RuntimeError("wrong generation")
                if step == 0:
                    cold = int(match[2]) / 1e6
                    if build:
                        resources.update(cold_cpu_ms=(cpu-start_cpu)/1e6, cold_requests=requests-first)
                else:
                    end = now_ns()
                    ack = re.search(r"ack=(\d+)", line)
                    if ack:
                        row["ack_ms"] = int(ack[1]) / 1e6
                    if build:
                        if snapshot:
                            row["nonmarker_requests"] = requests - source_start - row["marker_requests"]
                        row.update(source_requests=requests - source_start,
                                   verify_requests=row.get("verify_requests", 0) + requests - phase_start[0],
                                   verify_cpu_ms=row.get("verify_cpu_ms", 0) + (cpu - phase_start[2]) / 1e6,
                                   peer_requests=source_start - first)
                    row.update(verified_ms=(end - done) / 1e6,
                               cycle_ms=(wall - prompt) / 1e6,
                               wait_requests=first - before_requests,
                               cycle_requests=requests - before_requests,
                               guest_ms=int(match[2]) / 1e6, requests=requests - first,
                               guest_cpu_ms=(cpu - start_cpu) / 1e6,
                               vm_cycle_ms=(cpu - before_edit) / 1e6)
                    if snapshot:
                        # Detector CPU already includes driver work. Sum each owner once.
                        driver_cpu = time.thread_time_ns() - driver_start
                        row["build_total_cpu_ms"] = ((driver_cpu + observer_cpu) / 1e6 +
                                                     row["editor_cpu_ms"] + row["vm_cycle_ms"])
                    rows.append(row)
        if vm.wait() or not released or len(rows) != 22:
            raise RuntimeError("incomplete trial")
        if cancelled != (vm.stdin is not None):
            raise RuntimeError("missing wake cancellation")
        if snapshot in PARKED:
            if lifecycle is None:
                raise RuntimeError("missing timeout or cancellation")
            resources["abandon_ms"], resources["cancel_wait_ms"] = lifecycle
        if stress:
            if len(waits) != sum(map(assembly.conflicts, assembly.HOOKS)):
                raise RuntimeError("missing editor barrier")
            resources.update(marker_max_ms=max(waits), marker_median_ms=median(waits),
                             completion_ms=median(completion_ms), completion_max_ms=max(completion_ms))
            if snapshot in NOTIFIED:
                if timeouts != int(snapshot == "notifyfault") or cancellations != timeouts:
                    raise RuntimeError("incorrect publication fallback count")
                if len(wake_ms) + timeouts + cancellations != len(waits):
                    raise RuntimeError("incomplete publication sequence")
                resources.update(publication_timeouts=timeouts, publication_cancels=cancellations,
                                 wake_verify_ms=median(wake_ms),
                                 wake_verify_max_ms=max(wake_ms))
        return cold, rows, samples, probes, resources
    except BaseException:
        sys.stderr.write("".join(history))
        raise


def trial(binary, probe, image, groups, mode, policy="poll", traffic=False, build=None, delta=False, native=False, retained=False, directory=False, bulk=False, graph=False, unrelated=0, reuse=None, snapshot=None):
    with tempfile.TemporaryDirectory() as folder, ExitStack() as stack:
        root = Path(folder).resolve()
        state = [data(i, 0) for i in range(groups * 12)]
        for i, source in enumerate(state):
            if i % 12 == 0:
                (root / f"pkg{i // 12}").mkdir()
            name(root, i).write_bytes(source)
        if build:
            assembly.edit(root, 0, graph)
            for i in range(unrelated):
                (root / f"unrelated{i}").touch()
            (root / ".assembler").write_bytes(build[0].read_bytes())
        signal = stack.enter_context((root / ".step").open("w+b"))
        signal.write(bytes([0, WAITS.index(policy) | (64 if build else 0) | (128 if traffic else 0)]))
        signal.flush()
        observer = None
        if native:
            from assembly_observer import Observer, Retained
            helper = Retained(binary, root, extra=assembly.EXTRA if graph else 0, directory=directory, bulk=bulk) if retained else Observer(root)
            observer = stack.enter_context(helper)
            observer.reconcile()
        writer_mode = "--editor"
        if build:
            writer_mode = "--assembly-editor" if delta and not native else "--independent-editor"
        if graph:
            writer_mode = "--recovery-editor" if reuse is not None else "--graph-editor"
        if snapshot:
            assembly.epoch(root, 0)
            editor_kind = "rollback" if snapshot == "selective" else snapshot
            if snapshot in NOTIFIED:
                editor_kind = ("parked", "parkdelay", "parkfault")[NOTIFIED.index(snapshot)]
            writer_mode = "--" + editor_kind + "-editor"
        writer = stack.enter_context(subprocess.Popen(
            [sys.executable, "-B", __file__, writer_mode, root, str(len(state))],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE))
        stack.callback(writer.kill)
        detector = None
        if mode != "explicit":
            args = [binary, root, str(groups), mode]
            if mode == "vnode":
                args = [sys.executable, "-B", __file__, "--vnode", *args]
            detector = stack.enter_context(subprocess.Popen(
                args, stdin=subprocess.PIPE, stdout=subprocess.PIPE))
            stack.callback(detector.kill)
        if build:
            references = [([0], bytes(32), reference(state, 0)[2])] * 23
        else:
            references = [reference(state, step) for step in range(23)]
        expected, key, _ = references[0]
        _, _, baseline = reconcile(detector, writer, expected, 0)
        if graph:
            tags = {"steady": b"S", "stress": b"T", "rollback": b"T", "selective": b"U",
                    "batched": b"B", "faults": b"B", "idle": b"C"}
            tags["delayed"] = b"B"
            tag = b"W" if snapshot in PARKED else tags.get(snapshot, b"R" if reuse else b"G")
            key = (b"N" if snapshot in NOTIFIED else tag) + bytes(31)
        publish(root, groups, 0, [], True, key)
        pipe = policy in ("wake", "notify", "shared", "second", "quiet", "output", "single", "burst") + CANCEL_POLICIES
        spin = policy + "=2048" if pipe else "2048"
        vm = stack.enter_context(subprocess.Popen(
            [probe, root, image, spin, "0"],
            stdin=subprocess.PIPE if pipe else None, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, text=True))
        stack.callback(vm.kill)

        def stop():
            for child in (vm, detector, writer):
                if child:
                    child.kill()

        timer = threading.Timer(40, stop)
        timer.start()
        try:
            cold, rows, samples, probes, resources = measure(vm, writer, detector, root, groups, references, signal, policy, build, delta, observer, graph, reuse, snapshot)
            if detector:
                # End with a pending event, without issuing another generation.
                name(root, 0).write_bytes(data(0, 99))
                detector.stdin.write(b"q")
                detector.stdin.flush()
                if detector.wait(timeout=5):
                    raise RuntimeError("detector shutdown failed")
        finally:
            timer.cancel()
            timer.join()
        warm = rows[:20]
        stats = {k: round(median(r[k] for r in warm), 4) for k in warm[0]}
        if policy in ("quiet", "output", "single", "burst") + CANCEL_POLICIES:
            if any("ack_ms" not in r or "wake_ms" not in r for r in warm):
                raise RuntimeError("missing build acknowledgements")
            for metric in ("ack", "wake"):
                stats[metric + "_p95_ms"] = sorted(r[metric + "_ms"] for r in warm)[math.ceil(.95 * len(warm)) - 1]
        if policy in ("single", "burst") + CANCEL_POLICIES:
            if resources.get("peak_bytes") != (16384 if policy in ("single", "small") else 65536) + 16:
                raise RuntimeError("missing receiver high water mark")
            if "resident_mib" not in resources or any("kill_ms" not in r for r in warm):
                raise RuntimeError("missing stream retirement")
            stats.update(resources)
            stats["kill_p95_ms"] = sorted(r["kill_ms"] for r in warm)[math.ceil(.95 * len(warm)) - 1]
            stats["cancel_p95_ms"] = sorted(r["cancel_ms"] for r in warm)[math.ceil(.95 * len(warm)) - 1]
            stats["stream_mib_s"] = 250 * len(warm) / sum(r["transfer_ms"] for r in warm)
            stats["overall_mib_s"] = 250 * len(warm) / sum(r["total_ms"] for r in warm)
        if policy in CANCEL_POLICIES:
            expected = (16384 if policy == "small" else 65536) + 8192
            if policy in FRAMED:
                if "fragment_bytes" not in resources:
                    raise RuntimeError("missing framing counters")
                if resources.get("wire_bytes") != resources["rx"]:
                    raise RuntimeError("console byte counts disagree: " + str(resources))
                expected = 12288
            if policy in RETIRE + CHECKED:
                for i, r in enumerate(warm):
                    records = 16 if i % 2 else (1, 8, 16)[(i // 2) % 3]
                    if policy in CHECKED:
                        cut = (1, 8, 16)[(i // 2) % 3]
                        if policy == "stop4" and i % 2 and i < 15:
                            records = r["records"]
                            if not cut <= records <= 16 or (records != cut and records % 4):
                                raise RuntimeError("invalid stop boundary")
                        if records != r["records"] or (policy == "stop4" and r["further"]):
                            raise RuntimeError("output continued after stop")
                    if r["discarded_bytes"] != (records + 2) * 4096:
                        raise RuntimeError("wrong retired grant size")
                    if i in (15, 17, 19) and (r["in_flight"] or r["late_bytes"]):
                        raise RuntimeError("missing buffered cancellation")
                    if not 0 <= r["late_bytes"] <= 16 * 8197:
                        raise RuntimeError("unbounded retired suffix")
                if policy in CHECKED:
                    stats["further_total"] = sum(r["further"] for r in warm)
                    stats["early"] = sum(r["records"] < 16 for r in warm[1::2])
                    stats["late_before_observation"] = sum(r["late_bytes"] - r["further"] for r in warm)
                stats["late_max"] = max(r["late_bytes"] for r in warm)
                stats["discard_mean"] = sum(r["discarded_bytes"] for r in warm) / len(warm)
            elif any(r.get("discarded_bytes") != expected for r in warm):
                raise RuntimeError("wrong discard count")
            stats["in_flight"] = sum(r["in_flight"] for r in warm)
            continuing = warm[1::2]
            for kind, subset in (("paused", warm[::2]),
                                 ("flight", [r for r in continuing if r["in_flight"]]),
                                 ("buffered", [r for r in continuing if not r["in_flight"]])):
                if policy in RETIRE + CHECKED and subset:
                    stats[kind + "_discard"] = sum(r["discarded_bytes"] for r in subset) / len(subset)
                times = sorted(r["request_ms"] for r in subset)
                stats[kind + "_count"] = len(times)
                stats[kind + "_request_p95_ms"] = times[-1] if times else None  # at most ten samples
            for metric in ("request", "arrival"):
                stats[metric + "_p95_ms"] = sorted(r[metric + "_ms"] for r in warm)[18]
            for kind, rows_for_kind in (("partial", warm[::2]), ("full", warm[1::2])):
                stats[kind + "_p95_ms"] = max(r["arrival_ms"] for r in rows_for_kind)
        if build:
            stats.update(resources)
            stats["attempts"] = sum(r["assembler_runs"] for r in warm[1:])
            units = 3 + (assembly.EXTRA if graph else 0)
            if graph:
                stats.update(units=units, unrelated=unrelated)
            stats["cache_hits"] = units * (len(warm) - 1) - stats["attempts"]
            metrics = ("verified_ms", "vm_cycle_ms", "source_requests", "peer_requests",
                       "cycle_requests", "detect_ms", "detection_cpu_ms")
            stats["validation"] = "native" if native else ("delta" if delta else "full")
            if native:
                if retained:
                    stats["validation"] = "directory" if directory else "retained"
                    if bulk:
                        stats["validation"] = "bulk"
                    stats["peak_fds"] = observer.peak_fds
                    metrics += ("metadata_bytes",)
                metrics += ("opens", "metadata", "bytes_hashed")
                stats["race_retries"] = rows[-1]["retries"]
                stats["rescans"] = [i for i, r in enumerate(rows, 1) if r["rescan"]]
            metrics += ("hash_requests", "hash_bytes", "hash_cpu_ms", "asm_requests",
                        "asm_bytes", "asm_cpu_ms", "verify_requests", "object_bytes", "verify_cpu_ms")
            if reuse is not None:
                stats["reuse"] = reuse
                stats["after_failure"] = {str(i): {k: warm[i-1][k] for k in metrics}
                                          for i in (4, 5, 10, 14, 15, 20)}
            if snapshot:
                stats["snapshot"] = snapshot
                metrics += ("build_total_cpu_ms", "editor_cpu_ms", "marker_probes", "marker_requests", "marker_bytes",
                            "marker_cpu_ms", "marker_ms", "nonmarker_requests")
                metrics += ("batch_bytes", "prepare_ms", "prepare_cpu_ms", "hits", "fallbacks")
            if snapshot in STRESS_MODES:
                stats["discarded_runs"] = sum(r.get("rejected_runs", 0) for r in warm)
                stats["conflicts"] = {str(i): {key: warm[i-1][key] for key in metrics}
                                      for i in (*assembly.HOOKS, 17)}
                stats["discards"] = sum(r.get("discarded", 0) for r in warm)
                stats["retries_after_conflict"] = stats["discards"] - 1
                stats["cache_hits"] += units * stats["retries_after_conflict"]
                stats["cache_hits"] -= stats["discarded_runs"]
            stats["empty_cache"] = {key: warm[0][key] for key in metrics}
            stats["assembly"] = {}
            for i, case in enumerate(assembly.CASES):
                # Generation A is the empty-cache rebuild, not a no-op.
                samples_case = warm[i::len(assembly.CASES)]
                if i == 0:
                    samples_case = samples_case[1:]
                if reuse is not None and case in ("rename", "delete"):
                    samples_case = samples_case[1::2]
                stats["assembly"][case] = {key: median(r[key] for r in samples_case) for key in metrics}
            stats["faults"] = {str(i): {key: warm[i - 1][key] for key in metrics} for i in (12, 18)}
            if graph and snapshot not in STRESS_MODES:
                # Split the guest's full hashing passes from incremental passes.
                full_rows = [r for i, r in enumerate(warm[1:], 2)
                             if assembly.expected_mask(i, delta, graph, reuse) == 15]
                stats["full_hash"] = {key: sum(r[key] for r in full_rows)
                                      for key in ("hash_requests", "hash_bytes", "hash_cpu_ms")}
                stats["full_hash"]["generations"] = len(full_rows)
            stats["warm_totals"] = {key: sum(r[key] for r in warm[1:]) for key in metrics}
            if snapshot in STRESS_MODES:
                # Exhaustion has a completion time but no verified result.
                exhausted = stats["conflicts"]["16"]
                exhausted["exhausted_ms"] = exhausted.pop("verified_ms")
                stats["warm_totals"]["verified_ms"] -= exhausted["exhausted_ms"]
                stats["verified_max_ms"] = max(r["verified_ms"] for i, r in enumerate(warm, 1)
                                               if i not in (1, 16))
                del stats["assembly"], stats["after_failure"]
        if policy in ("shared", "second"):
            if not resources or any(not r.get("probes") for r in warm):
                raise RuntimeError("missing Wick replies")
            stats.update(resources, control_count=len(probes), control_ms=median(probes),
                         control_p95_ms=sorted(probes)[math.ceil(.95 * len(probes)) - 1])
        if traffic:
            if not samples or any("wake_ms" not in r for r in warm):
                raise RuntimeError("missing traffic measurements")
            stats["peer_p95_ms"] = sorted(samples)[math.ceil(.95 * len(samples)) - 1]
            stats["peer_max_ms"] = max(samples)
            stats["peer_count"] = len(samples)
            stats["wake_p95_ms"] = sorted(r["wake_ms"] for r in warm)[math.ceil(.95 * len(warm)) - 1]
        if mode == "recursive":
            stats["stream_edits"] = sum(r["streams"] for r in warm)
            stats["scan_edits"] = sum(r["dirty"] >= groups for r in warm)
            stats["full_edits"] = sum(r["rebuilt"] for r in warm)
        stats["cycle_p95_ms"] = sorted(r["cycle_ms"] for r in warm)[math.ceil(.95 * len(warm)) - 1]
        stats["p95_ms"] = sorted(r["verified_ms"] for r in warm)[math.ceil(.95 * len(warm)) - 1]
        if not build:
            stats["overwrite_ms"] = median(r["verified_ms"] for r in warm[0::5])
        print(json.dumps(dict(files=units + 1 if build else len(state), mode=mode, wait=policy, cold_ms=cold,
                              baseline_cpu_ms=baseline["cpu_ms"],
                              recovery_ms=[r["verified_ms"] for r in rows[-2:]], **stats)), flush=True)
        return stats


def main(binary, probe, image, experiment=None):
    if experiment in ("--concurrent", "--snapshot", "--selective", "--retry-batch",
                      "--retry-faults", "--retry-idle", "--retry-wait", "--retry-wake"):
        stress = experiment not in ("--snapshot", "--retry-idle")
        modes = {"--concurrent": ("stress",), "--snapshot": (None, "steady"),
                 "--selective": ("rollback", "selective"), "--retry-batch": ("selective", "batched"),
                 "--retry-wake": ("parked", "notified", "parkdelay", "notifydelay", "notifyfault"),
                 "--retry-wait": ("batched", "parked", "delayed", "parkdelay", "parkfault"),
                 "--retry-idle": ("steady", "idle"), "--retry-faults": ("faults",)}[experiment]
        arms = [(policy, mode) for order in (modes, modes[::-1])
                for policy in ("quiet", "stop4") for mode in order]
        assembly.run(lambda arm, build: trial(binary, probe, image, 1, "explicit", arm[0],
                                             build=build, delta=True, native=True, retained=True,
                                             directory=True, graph=True, reuse=True, snapshot=arm[1]),
                     arms, graph=True, recovery=True, stress=stress, revert=stress and experiment != "--concurrent")
        return
    if experiment == "--recovery":
        arms = [(policy, reuse) for order in (False, True)
                for policy in ("quiet", "stop4") for reuse in (order, not order)]
        assembly.run(lambda arm, build: trial(binary, probe, image, 1, "explicit", arm[0],
                                             build=build, delta=True, native=True, retained=True,
                                             directory=True, graph=True, reuse=arm[1]),
                     arms, graph=True, recovery=True)
        return
    if experiment == "--graph":
        arms = [(policy, noise, bulk) for order in (False, True)
                for policy in ("quiet", "stop4") for noise in (0, 512)
                for bulk in (order, not order)]
        assembly.run(lambda arm, build: trial(binary, probe, image, 1, "explicit", arm[0],
                                             build=build, delta=True, native=True, retained=True,
                                             directory=True, bulk=arm[2], graph=True, unrelated=arm[1]),
                     arms, graph=True)
        return
    if experiment in ("--directory", "--directory-reverse", "--enumerate", "--enumerate-reverse"):
        bulk = experiment.startswith("--enumerate")
        reverse = experiment.endswith("-reverse")
        from assembly_observer import directory_pressure
        print(json.dumps(dict(pressure=directory_pressure(binary, assembly.edit, reverse, bulk))), flush=True)
        arms = [(policy, (i + j) % 3) for i in range(3)
                for policy in ("quiet", "stop4") for j in range(3)]
        assembly.run(lambda arm, build: trial(binary, probe, image, 1, "explicit", arm[0],
                                             build=build, delta=arm[1] != 0, native=arm[1] != 0,
                                             retained=arm[1] != 0, directory=bulk or arm[1] == 2,
                                             bulk=bulk and arm[1] == 2),
                     reversed(arms) if reverse else arms)
        return
    if experiment == "--retain":
        from assembly_observer import pressure
        with tempfile.TemporaryDirectory() as folder:
            print(json.dumps(dict(pressure=pressure(binary, Path(folder).resolve(), assembly.edit))), flush=True)
        arms = [(policy, (i + j) % 3) for i in range(3)
                for policy in ("quiet", "stop4") for j in range(3)]
        assembly.run(lambda arm, build: trial(binary, probe, image, 1, "explicit", arm[0],
                                             build=build, delta=arm[1] != 0, native=arm[1] != 0,
                                             retained=arm[1] == 2), arms)
        return
    if experiment == "--observe":
        # Rotate policy position across boots with identical edit schedules.
        arms = []
        for i in range(3):
            for policy in ("quiet", "stop4"):
                for j in range(3):
                    arms.append((policy, (i + j) % 3))
        assembly.run(lambda arm, build: trial(binary, probe, image, 1, "explicit", arm[0],
                                             build=build, delta=arm[1] != 0, native=arm[1] == 2), arms)
        return
    if experiment in ("--delta", "--delta-reverse"):
        arms = [(policy, delta) for policy in ("quiet", "stop4") for delta in (False, True)]
        assembly.run(lambda arm, build: trial(binary, probe, image, 1, "explicit", arm[0],
                                             build=build, delta=arm[1]),
                     reversed(arms) if experiment.endswith("-reverse") else arms)
        return
    if experiment in ("--assemble", "--assemble-reverse"):
        policies = ("quiet", "retire4", "stop4")
        assembly.run(lambda policy, build: trial(binary, probe, image, 1, "explicit", policy, build=build),
                     reversed(policies) if experiment.endswith("-reverse") else policies)
        return
    if experiment in ("--stop", "--stop-reverse"):
        policies = ("retire4", *CHECKED)
        runs = {}
        for policy in reversed(policies) if experiment.endswith("-reverse") else policies:
            runs[policy] = trial(binary, probe, image, 384, "explicit", policy)
        if runs["retire4"]["wire_bytes"] != runs["observe4"]["wire_bytes"]:
            raise RuntimeError("observer changed baseline traffic")
        return
    if experiment in ("--writes", "--writes-reverse", "--retire", "--retire-reverse"):
        policies = RETIRE if experiment.startswith("--retire") else WRITES
        sizes = set()
        for policy in reversed(policies) if experiment.endswith("-reverse") else policies:
            stats = trial(binary, probe, image, 384, "explicit", policy)
            sizes.add(stats["wire_bytes"])
        if len(sizes) != 1:
            raise RuntimeError("wire byte totals differ across write policies")
        return
    if experiment == "--fragment":
        for policy in ("fragmented", *PREEMPT):
            trial(binary, probe, image, 384, "explicit", policy)
        return
    if experiment == "--preempt":
        for policy in PREEMPT:
            trial(binary, probe, image, 384, "explicit", policy)
        return
    if experiment == "--sustain":
        for policy in ("single", "burst"):
            trial(binary, probe, image, 384, "explicit", policy)
        return
    if experiment == "--lifecycle":
        for mode in ("explicit", "directory"):
            for policy in ("quiet", "output"):
                trial(binary, probe, image, 384, mode, policy)
        return
    if experiment == "--coexist":
        for mode in ("directory", "scan"):
            for policy in ("shared", "second"):
                trial(binary, probe, image, 384, mode, policy, True)
        return
    if experiment == "--traffic":
        for mode in ("directory", "scan"):
            for policy in ("notify", "wake", "backoff"):
                trial(binary, probe, image, 384, mode, policy, True)
        return
    if experiment == "--wait":
        for mode in ("explicit", "directory", "scan"):
            for policy in WAITS[:3]:
                trial(binary, probe, image, 384, mode, policy)
        return
    if experiment is not None:
        raise ValueError(experiment)
    for groups in (8, 128, 384):
        for mode in MODES:
            trial(binary, probe, image, groups, mode)


if __name__ == "__main__":
    if sys.argv[1] in ("--stress-editor", "--steady-editor", "--rollback-editor",
                       "--batched-editor", "--faults-editor", "--idle-editor", "--delayed-editor",
                       "--parked-editor", "--parkdelay-editor", "--parkfault-editor"):
        editor(Path(sys.argv[2]), int(sys.argv[3]), True, hints=False, graph=True, recovery=True,
               snapshot=sys.argv[1][2:-7])
    elif sys.argv[1] == "--recovery-editor":
        editor(Path(sys.argv[2]), int(sys.argv[3]), True, hints=False, graph=True, recovery=True)
    elif sys.argv[1] == "--graph-editor":
        editor(Path(sys.argv[2]), int(sys.argv[3]), True, hints=False, graph=True)
    elif sys.argv[1] == "--independent-editor":
        editor(Path(sys.argv[2]), int(sys.argv[3]), True, hints=False)
    elif sys.argv[1] == "--assembly-editor":
        editor(Path(sys.argv[2]), int(sys.argv[3]), True)
    elif sys.argv[1] == "--editor":
        editor(Path(sys.argv[2]), int(sys.argv[3]))
    elif sys.argv[1] == "--vnode":
        # Only the disposable per-file control needs more than 4096 descriptors.
        soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
        target = int(sys.argv[4]) * 13 + 32
        if soft < target:
            resource.setrlimit(resource.RLIMIT_NOFILE, (target, hard))
        os.execv(sys.argv[2], sys.argv[2:])
    else:
        main(*sys.argv[1:])
