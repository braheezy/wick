"""Run via zig build tree-bench. Use the same signed probe for every boot."""

import json
import re
import resource
import statistics
import subprocess
import sys


def cpu_seconds():
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    return usage.ru_utime + usage.ru_stime


def measure(probe, root, image, spin, trace):
    start = cpu_seconds()
    child = subprocess.run(
        [probe, root, image, str(spin), str(int(trace))],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=40,
    )
    cpu_ms = (cpu_seconds() - start) * 1000
    if child.returncode:
        sys.stderr.write(child.stdout)
        child.check_returncode()
    log = child.stdout
    workload, files, warm = re.search(
        r"tree (virtiofs|wick) files=(\d+) first_ns=\d+ warm_median_ns=(\d+)", log
    ).groups()
    signals = int(re.search(r"tree worker_signals=(\d+)", log)[1])
    result = dict(files=int(files), spin=spin, warm_ms=int(warm) / 1e6,
                  boot_cpu_ms=cpu_ms, submissions=signals,
                  exits=int(re.search(r"tree vcpu_exits=(\d+)", log)[1]))
    if workload == "wick":
        if log.count("verified Wick streams and exit code 7") != 2:
            raise ValueError("incomplete Wick lifecycle")
        result["startup_us"] = int(re.search(r"wick startup_ns=(\d+)", log)[1]) / 1000
        result["kernel_ms"] = int(re.search(r"kernel entry to PID 1 ready: (\d+) ms", log)[1])
    if trace:
        rows = re.findall(
            r"tree handoff (\w+) calls=(\d+) queue_ns=(\d+) service_ns=(\d+) delivery_ns=(\d+)",
            log,
        )
        if not signals or sum(int(row[1]) for row in rows) != signals:
            raise ValueError("incomplete handoff trace")
        result["spin_hits"] = int(re.search(r"tree handoff spin_hits=(\d+)", log)[1])
        result["handoff"] = {
            name: dict(calls=int(count), queue_ns=int(queue), service_ns=int(service),
                       delivery_ns=int(delivery))
            for name, count, queue, service, delivery in rows
        }
    elif "tree handoff" in log:
        raise ValueError("unexpected timing instrumentation")
    return result


def main(probe, root, spin_limit, image):
    modes = [0, int(spin_limit)]
    runs = {mode: [] for mode in modes}
    for spin in modes:
        print(json.dumps(measure(probe, root, image, spin, True)), flush=True)
    for pair in range(4):
        for spin in modes if pair % 2 == 0 else reversed(modes):
            row = measure(probe, root, image, spin, False)
            runs[spin].append(row)
            print(json.dumps(dict(pair=pair, **row)), flush=True)
    for spin, samples in runs.items():
        medians = {key: statistics.median(row[key] for row in samples)
                   for key in ("warm_ms", "boot_cpu_ms", "submissions", "exits")}
        if "startup_us" in samples[0]:
            for key in ("startup_us", "kernel_ms"):
                medians[key] = statistics.median(row[key] for row in samples)
        print(json.dumps(dict(spin=spin, medians=medians)), flush=True)


if __name__ == "__main__":
    main(*sys.argv[1:])
