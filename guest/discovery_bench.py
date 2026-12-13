"""One process per trial isolates peak driver RSS and watch ownership."""

from collections import defaultdict, deque
import json
import math
import os
from pathlib import Path
import re
import resource
from statistics import median
import subprocess
import sys
import tempfile
import threading
import time

from discovery import Detector, RootChanged
from incremental_bench import Journal, populate

MODES = ("explicit", "scan", "kqueue")
CASES = ("restored", "atomic", "coalesced", "large")


def now_ns():
    # macOS Python 3.9 monotonic_ns has a process-relative origin.
    return time.clock_gettime_ns(time.CLOCK_UPTIME_RAW)


class Publisher(Journal):
    def __init__(self, detector):
        self.detector = detector
        super().__init__(detector.root)

    def publish(self, state, records):
        self.detector.check_root()
        root = self.detector.fd
        data = self.encode(state, records)
        fd = os.open(".pending", os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600, dir_fd=root)
        try:
            if os.write(fd, data) != len(data):
                raise RuntimeError("short journal")
        finally:
            os.close(fd)
        os.rename(".pending", ".journal", src_dir_fd=root, dst_dir_fd=root)

    def commit(self, changed, full):
        self.detector.check_root()
        if full or not changed or len(changed) > 4:
            self.head += 1
            self.publish(2 if full else 3, [])
            return
        records = []
        for index in changed:
            self.head += 1
            records.append((self.head, index))
        self.publish(0, records)


def control(step):
    if step <= 16:
        return [(78, 0, 52, 102)[(step - 1) % 4]], False, 0
    if step == 17:
        return [0], False, 0
    if step == 20:
        return [1, 14, 27, 40, 53], False, 0
    return [], True, 0


def advance(editor, detector, publisher, marker, step):
    if step == 19:
        # Lose the whole subscription before a write to the new directory.
        detector.drop()
    sent = now_ns()
    editor.stdin.write("edit\n")
    editor.stdin.flush()
    done = int(editor.stdout.readline())
    if not sent <= done <= now_ns():
        raise RuntimeError("editor timestamp outside the request interval")
    start_cpu = time.process_time_ns()
    if step == 21:
        try:
            if detector.mode == "explicit":
                detector.check_root()
            else:
                detector.reconcile()
        except RootChanged:
            if list(detector.root.iterdir()) != [detector.root / "sentinel"]:
                raise RuntimeError("unexpected replacement root contents")
        else:
            raise RuntimeError("root replacement accepted")
        # There is deliberately no new generation for the replacement.
    else:
        if detector.mode == "explicit":
            changed, full, events = control(step)
        else:
            changed, full, events = detector.reconcile()
        detected = now_ns()
        publisher.commit(changed, full)
    if os.pwrite(marker.fileno(), bytes([step]), 0) != 1:
        raise RuntimeError("short marker")
    if step <= 16:
        return done, dict(detect_us=(detected - done) / 1000,
                          publish_us=(now_ns() - done) / 1000,
                          detector_cpu_us=(time.process_time_ns() - start_cpu) / 1000,
                          events=events)


def collect(proc, editor, detector, publisher, marker):
    step = 0
    rows = []
    resident = []
    history = deque(maxlen=20)
    verified = released = False
    cpu = None
    state = "stage"
    try:
        for line in proc.stdout:
            history.append(line)
            if "Kernel panic" in line:
                raise RuntimeError("guest panic")
            if "VM resources released" in line:
                released = True
            if "mirror_resident=" in line:
                resident.append(int(line.split("mirror_resident=")[1]))
            match = re.search(r"cycle_cpu_ns=(\d+) wall_ns=(\d+) requests=(\d+)", line)
            if match:
                cpu = tuple(map(int, match.groups()))
            match = re.search(r"\] cycle (.+)", line)
            if not match:
                continue
            event = match[1].strip()
            if cpu is None:
                raise RuntimeError("missing CPU counters")
            if event == "staging" and state == "stage":
                staging = cpu
                state = "copy"
            elif event.startswith("staged ") and state == "copy":
                stage = dict(stage_ms=int(event.split()[1]) / 1e6,
                             stage_cpu_ms=(cpu[0] - staging[0]) / 1e6,
                             guest_delta=resident[1] - resident[0])
                state = "ready"
            elif event == "edit" and state == "ready" and step < 21:
                step += 1
                requested = cpu
                result = advance(editor, detector, publisher, marker, step)
                if step <= 16:
                    done, row = result
                    state = "begin"
            elif event == state == "begin":
                start = cpu
                state = "idle"
            elif event == state == "idle":
                row["verified_ms"] = (now_ns() - done) / 1e6
                # Also charge the VM for polling the marker while the editor
                # and detector run. This clock includes the editor interval.
                row["cycle_cpu_ms"] = (cpu[0] - requested[0]) / 1e6
                row["build_cpu_ms"] = (cpu[0] - start[0]) / 1e6
                row["requests"] = cpu[2] - start[2]
                idle = cpu
                driver_idle = time.process_time_ns()
                state = "end"
            elif event == state == "end":
                row["idle_cpu_ms"] = (cpu[0] - idle[0]) / 1e6
                row["driver_idle_us"] = (time.process_time_ns() - driver_idle) / 1000
                if cpu[1] - idle[1] < 49_000_000:
                    raise RuntimeError("short guest idle")
                state = "measured"
            elif event.startswith("measured ") and state == "measured":
                index, elapsed, copied = map(int, event.split()[1:])
                if index != step or copied != 1 or row["detect_us"] < 0:
                    raise RuntimeError("bad delta or clock")
                row["build_ms"] = elapsed / 1e6
                rows.append(row)
                state = "ready"
            elif event == "verified" and step == 21 and state == "ready":
                verified = True
                state = "closed"
            else:
                raise RuntimeError(f"unexpected event {event} during {state}")
            cpu = None
        if proc.wait() or editor.wait() or not verified or not released or len(rows) != 16:
            raise RuntimeError("incomplete run")
        if detector.mode == "kqueue" and not all(r["events"] for r in rows):
            raise RuntimeError("missed notification in measured cycle")
        return stage, rows
    except BaseException:
        sys.stderr.write("".join(history))
        raise


def trial(probe, image, mode):
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder).resolve() / "source"
        root.mkdir()
        populate(root)
        with Detector(root, mode) as detector, (root / ".step").open("r+b") as marker:
            publisher = Publisher(detector)
            started = now_ns()
            if mode != "explicit":
                detector.reconcile()
            setup_ms = (now_ns() - started) / 1e6
            editor_cmd = [sys.executable, "-B", Path(__file__).with_name("editor.py"), root]
            with subprocess.Popen(editor_cmd, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, text=True) as editor:
                try:
                    with subprocess.Popen([probe, root, image, "2048", "0"], stdout=subprocess.PIPE,
                                          stderr=subprocess.STDOUT, text=True) as proc:
                        def stop():
                            editor.kill()
                            proc.kill()

                        timer = threading.Timer(30, stop)
                        timer.start()
                        try:
                            stage, rows = collect(proc, editor, detector, publisher, marker)
                        finally:
                            timer.cancel()
                            timer.join()
                            stop()
                finally:
                    editor.kill()
            stage.update(setup_ms=setup_ms, peak_rss=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss)
            return dict(stage=stage, rows=rows)


def main(probe, rounds, image):
    rounds = int(rounds)
    if not 1 <= rounds <= 64:
        raise ValueError("invalid rounds")
    samples = defaultdict(list)
    for n in range(rounds):
        offset = n % len(MODES)
        for mode in MODES[offset:] + MODES[:offset]:
            command = [sys.executable, "-B", __file__, "--trial", probe, image, mode]
            result = json.loads(subprocess.check_output(command, text=True))
            print(json.dumps(dict(mode=mode, round=n, **result["stage"])), flush=True)
            for i, row in enumerate(result["rows"]):
                samples[mode, CASES[i % 4]].append(row)
    for (mode, case), rows in sorted(samples.items()):
        stats = {k: round(median(row[k] for row in rows), 4) for k in rows[0]}
        for key in ("detect_us", "build_ms", "verified_ms"):
            stats["p95_" + key] = sorted(row[key] for row in rows)[math.ceil(len(rows) * .95) - 1]
        print(json.dumps(dict(mode=mode, case=case, samples=len(rows), **stats)))


if __name__ == "__main__":
    if sys.argv[1] == "--trial":
        print(json.dumps(trial(*sys.argv[2:])))
    else:
        main(*sys.argv[1:])
