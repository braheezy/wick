"""Live saturation test. Every ID belongs to this disposable VM."""
import ctypes as c
import json
import statistics
import time


# macOS 27.2 SDK libproc.h, sys/resource.h rusage_info_v0, mach/mach_time.h.
# PID belongs to our live child. Its process totals include the VM threads.
class Usage(c.Structure):
    _fields_ = [("uuid", c.c_uint8 * 16)] + [(name, c.c_uint64) for name in (
        "user", "system", "package_wakes", "interrupt_wakes", "pageins", "wired",
        "resident", "footprint", "start", "exit")]


lib = c.CDLL(None, use_errno=True)
timebase = (c.c_uint32 * 2)()
if lib.mach_timebase_info(timebase) or not timebase[1] or c.sizeof(Usage) != 96:
    raise RuntimeError("unsupported Mach counters")


def usage(pid):
    counters = Usage()
    if lib.proc_pid_rusage(pid, 0, c.byref(counters)):
        raise OSError(c.get_errno(), "proc_pid_rusage")
    ticks = counters.user + counters.system
    return ticks * timebase[0] / timebase[1], counters


def observe(bench, ids, launch_ms):
    count = len(ids)
    if count:
        bench.holder = ids[-1]
        # Wait for the last actual exec, not just its Docker start response.
        bench.inspect(bench.execute())
        inventory = set(bench.cli("ps", "--no-trunc", "-q").decode().split())
        if inventory != set(ids):
            raise RuntimeError(("wrong inventory", count, len(inventory)))
    start_cpu, memory = usage(bench.vm_pid)
    start = time.monotonic_ns()
    time.sleep(2)
    end_cpu, _ = usage(bench.vm_pid)
    idle = 100 * (end_cpu - start_cpu) / (time.monotonic_ns() - start)
    latency = []
    if count:
        for _ in range(21):
            start = time.monotonic_ns()
            result = bench.execute()
            latency.append((time.monotonic_ns() - start) / 1e6)
            bench.inspect(result)
    median = statistics.median(latency) if latency else None
    bench.emit(name="capacity", status="ok", containers=count, rss_kib=memory.resident // 1024,
               footprint_kib=memory.footprint // 1024,
               idle_cpu_percent=idle, exec_ms=latency, launch_ms=launch_ms)
    print("containers", count, "RSS MiB", round(memory.resident / 2**20, 1),
          "footprint MiB", round(memory.footprint / 2**20, 1), "idle CPU %",
          round(idle, 4), "API exec ms", median, flush=True)


def run(bench, count, burst=False):
    bench.cli("pull", "-q", "alpine", timeout=300)
    ids = []

    def launch():
        name = bench.prefix + str(len(ids))
        service = bench.api("POST", "/containers/create?name=" + name,
                            dict(Image="alpine", Cmd=["sleep", "3600"],
                                 HostConfig=dict(NetworkMode="none")))
        key = service["Id"]
        ids.append(key)
        bench.api("POST", "/containers/" + key + "/start")

    try:
        observe(bench, ids, 0)
        for step in sorted({1, 10, 32, 64, 100, 128, 256, 500, 750, count}):
            if step > count:
                continue
            start = time.monotonic_ns()
            while len(ids) < step:
                launch()
            observe(bench, ids, (time.monotonic_ns() - start) / 1e6)
        # Slots in different banks share a local ID. Exercise staged exec
        # through the Docker CLI and verify that their private roots differ.
        if count > 128:
            marker = "/tmp/wick-bank-test"
            bench.cli("exec", ids[-1], "sh", "-ec", "echo last >" + marker)
            bench.cli("exec", ids[-129], "sh", "-ec", "test ! -e " + marker)
            if bench.cli("exec", ids[-1], "cat", marker) != b"last\n":
                raise RuntimeError("cross-bank exec mismatch")
        # Measure population independently of the CLI's connection fan-out.
        width = count if burst else min(count, 128)
        rows = []
        for offset in range(0, count, width):
            batch = ids[offset:offset + width]
            stats = bench.cli("stats", "--no-stream", "--format", "{{json .}}", *batch)
            rows.extend(json.loads(row) for row in stats.splitlines())
        if (len(rows) != count or {r["ID"] for r in rows} != {key[:12] for key in ids}
                or any(int(r["PIDs"]) < 1 for r in rows)):
            raise RuntimeError(("incomplete service counters", len(rows)))
        bench.emit(name="capacity.stats", status="ok", containers=count, batch_size=width)
        try:
            launch()
        except RuntimeError as exc:
            if exc.args[0][1] != 409 or b"all service slots occupied" not in exc.args[0][2]:
                raise
        else:
            raise RuntimeError("overcommitted pool")
        old = ids[-1]
        bench.api("DELETE", "/containers/" + old + "?force=true")
        ids.pop()
        launch()
        if ids[-1] == old:
            raise RuntimeError("reused container identity")
        bench.holder = ids[-1]
        bench.inspect(bench.execute())
        try:
            bench.api("GET", "/containers/" + old + "/json")
        except RuntimeError as exc:
            if exc.args[0][1] != 404:
                raise
        else:
            raise RuntimeError("retired identity still visible")
        print("verified stats, overflow and replacement", flush=True)
    finally:
        if ids:
            bench.cli("rm", "-f", *ids)
    if bench.cli("ps", "-aq"):
        raise RuntimeError("incomplete teardown")
    return True
