"""Local port of libracoder/kiri-bench a4e471cfe584f8aaaf5ba0166d7a00c21835a12a.
kiri_bench.py lines 265-549. See agents/BENCHMARKS.md for controlled differences.
"""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from http.client import HTTPConnection
import hashlib
import json
import math
import os
from pathlib import Path
import re
import secrets
import shutil
import socket
import statistics
import subprocess
import sys
import tempfile
import time

from architecture_bench import request, now, WARMUPS, SAMPLES

MATRIX = {
    "serve": ("cli.run", "cli.build", "cli.pull.warm",
              "storage.bind.write", "storage.bind.read",
              "storage.volume.write", "storage.volume.read"),
    "pair": ("cli.exec", "api.lifecycle", "api.exec", "resources.density", "cli.parallel", "cli.stdout", "cli.stdin"),
    "nat": ("network.iperf.single", "network.iperf.parallel", "network.http.connections"),
}
DENSITY = 20
GAPS = {
    "cli.build": "no BuildKit endpoint",
}


def samples(name):
    return SAMPLES if name in ("cli.run", "cli.exec", "api.lifecycle", "api.exec", "native.run", "api.attached") else 5


def slow_tail(values, unit):
    # Nearest rank on the slow side, including the worst of five for rates.
    return sorted(values, reverse=unit != "ms")[math.ceil(len(values) * .95) - 1]


def summary(path, mode, names):
    groups = {name: [] for name in names}
    with open(path) as stream:
        for line in stream:
            row = json.loads(line)
            name = row["name"]
            if row["mode"] != mode or name not in groups:
                raise ValueError((path, mode, name))
            if row["status"] != "stats":
                groups[name].append(row)
    results = {}
    for name, rows in groups.items():
        if rows and rows[-1]["status"] in ("failed", "unsupported", "blocked"):
            results[name] = (rows[-1]["status"], None, None)
            continue
        if [r["sample"] for r in rows] != list(range(samples(name))):
            raise ValueError(("missing or duplicate samples", path, name))
        unit = rows[0]["unit"]
        if any(r["status"] != "ok" or r["unit"] != unit or
               not math.isfinite(r["value"]) or r["value"] <= 0 for r in rows):
            raise ValueError(("invalid samples", path, name))
        values = [r["value"] for r in rows]
        results[name] = (unit, statistics.median(values), slow_tail(values, unit))
    return results


def comparisons(kiri, serve, pair, nat):
    baseline = summary(kiri, "kiri", sum(MATRIX.values(), ()))
    # Historical serial runs contain unsupported rows now measured by
    # the pool. Accept those files and prefer the current pool results.
    moved = {"cli.parallel", "cli.stdout", "cli.stdin"}
    with open(serve) as stream:
        legacy = moved.intersection(json.loads(line)["name"] for line in stream)
    with open(pair) as stream:
        pooled = moved.intersection(json.loads(line)["name"] for line in stream)
    for mode, path in (("serve", serve), ("pair", pair), ("nat", nat)):
        names = MATRIX[mode]
        if mode == "serve":
            names += tuple(sorted(legacy))
        if mode == "pair":
            names = tuple(name for name in names if name not in legacy - pooled)
        for name, result in summary(path, mode, names).items():
            if mode == "serve" and name in pooled:
                continue
            other, ref, _ = baseline[name]
            unit, value, _ = result
            if ref is not None and value is not None and unit != other:
                raise ValueError(("unit mismatch", name))
            yield name, other if ref is not None else unit, baseline[name], result


def compare(kiri, serve, pair, nat, markdown=False):
    rows = list(comparisons(kiri, serve, pair, nat))
    if markdown:
        print("| Workload | Unit | Kiri median / slow tail | Wick median / slow tail | Wick speed / Kiri |")
        print("| --- | --- | ---: | ---: | ---: |")
    else:
        print("workload unit kiri wick wick_speed/kiri_speed")

    def cell(result):
        status, median, tail = result
        if median is None:
            return status
        return f"{median:.3f} / {tail:.3f}" if markdown else round(median, 3)

    shared = wins = tails = 0
    for name, unit, kiri_result, wick_result in rows:
        _, ref, ref_tail = kiri_result
        _, value, tail = wick_result
        ratio = "—" if markdown else "-"
        if ref is not None and value is not None:
            speed = ref / value if unit == "ms" else value / ref
            ratio = f"{speed:.3f}×" if markdown else round(speed, 3)
            shared += 1
            wins += speed > 1
            tails += tail < ref_tail if unit == "ms" else tail > ref_tail
        if markdown:
            print(f"| {name} | {unit} | {cell(kiri_result)} | {cell(wick_result)} | {ratio} |")
        else:
            print(name, unit, cell(kiri_result), cell(wick_result), ratio)
    if markdown:
        print(f"\nWick led {wins} of {shared} shared medians and {tails} of {shared} slow tails.")


class Bench:
    def __init__(self, mode, path, root, output):
        self.mode, self.path, self.root, self.output = mode, path, root, output
        self.external = mode in ("kiri", "colima", "wick")
        self.publisher = None
        self.snapshot = False
        self.cache_probe = False
        self.prime = False
        self.soak = False
        self.prefix = "wp" + secrets.token_hex(5)
        self.env = dict(PATH=os.environ["PATH"], HOME=str(root),
                        DOCKER_CONFIG=str(root / "config"), DOCKER_HOST="unix://" + path)
        self.project = root / "project"
        self.holder = self.prefix + "hold"
        self.rows = set()
        self.counter = 0

    def publish(self):
        if self.publisher is not None:
            self.publisher.sendall(b"P")
            if self.publisher.recv(1) != b"P":
                raise RuntimeError("missing host publication acknowledgement")

    def emit(self, **fields):
        print(json.dumps(dict(mode=self.mode, **fields)), file=self.output, flush=True)

    def cli(self, *args, data=None, discard=False, timeout=120):
        p = subprocess.run(["docker", *args], input=data, env=self.env, timeout=timeout,
                           stdout=subprocess.DEVNULL if discard else subprocess.PIPE,
                           stderr=subprocess.PIPE)
        if p.returncode:
            raise RuntimeError((args[:3], p.returncode, p.stderr[:400].decode(errors="replace")))
        return p.stdout

    def api(self, method, route, body=None, upgrade=False):
        return request(self.path, method, route, body, upgrade,
                       version="1.47" if self.mode == "kiri" else "1.52")

    def skip(self, name, reason, status="unsupported"):
        self.rows.add(name)
        self.emit(name=name, status=status, reason=str(reason)[:600])
        print(name, status, reason, flush=True)

    def measure(self, name, action, unit="ms", amount=None, check=None):
        if not self.external and name in GAPS:
            self.skip(name, GAPS[name])
            return False
        count = samples(name)
        values = []
        self.rows.add(name)
        for i in range(-WARMUPS, count):
            start = now()
            try:
                result = action()
                ns = now() - start
                if check:
                    check(result)
                value = (ns / 1e6 if unit == "ms" else
                         amount * 1e9 / ns if amount else float(result))
                if not math.isfinite(value) or value <= 0:
                    raise ValueError("invalid measurement")
            except Exception as err:
                self.emit(name=name, status="failed", sample=i, error=str(err)[:600])
                print(name, "failed", i, err, flush=True)
                return False
            if i >= 0:
                values.append(value)
                self.emit(name=name, status="ok", sample=i, ns=ns, unit=unit, value=value,
                          phases=result if isinstance(result, dict) else None)
        # Throughput uses the slow tail.
        tail = slow_tail(values, unit)
        print(name, unit, count, round(statistics.median(values), 3), round(tail, 3), flush=True)
        return True

    @contextmanager
    def service(self, name, *args):
        self.cli("run", "-d", "--name", name, *args)
        try:
            yield
        finally:
            try:
                try:
                    self.cli("kill", name)
                except RuntimeError:
                    # A service can exit before cleanup. Preserve the workload
                    # failure and continue only after confirming that exit.
                    state = self.api("GET", f"/containers/{name}/json")["State"]
                    if state["Status"] != "exited":
                        raise
            finally:
                self.cli("rm", name)

    def lifecycle(self):
        self.counter += 1
        start = now()
        obj = self.api("POST", f"/containers/create?name={self.prefix}l{self.counter}",
                       dict(Image="alpine", Cmd=["true"], HostConfig=dict(NetworkMode="none")))
        created = now()
        base = "/containers/" + obj["Id"]
        try:
            self.api("POST", base + "/start")
            started = now()
            status = self.api("POST", base + "/wait")["StatusCode"]
            waited = now()
            if status != 0:
                raise RuntimeError(status)
        finally:
            self.api("DELETE", base + "?force=true")
        return dict(create=created-start, start=started-created, wait=waited-started,
                    remove=now()-waited)

    def execute(self):
        start = now()
        obj = self.api("POST", f"/containers/{self.holder}/exec",
                       dict(Cmd=["true"], AttachStdout=True, AttachStderr=True))
        created = now()
        self.last = "/exec/" + obj["Id"]
        self.api("POST", self.last + "/start", dict(Detach=False, Tty=False), True)
        return dict(create=created-start, start=now()-created)

    def inspect(self, _):
        for _ in range(100):
            result = self.api("GET", self.last + "/json")
            if not result["Running"]:
                if result["ExitCode"] != 0:
                    raise RuntimeError(result)
                return
            time.sleep(.001)
        raise TimeoutError("exec did not exit")

    def pair(self):
        with self.service(self.holder, "--network", "none", "alpine", "sleep", "3600"):
            self.measure("cli.exec", lambda: self.cli("exec", self.holder, "true", discard=True))
            self.measure("api.lifecycle", self.lifecycle)
            self.measure("api.exec", self.execute, check=self.inspect)
        self.measure("resources.density", self.density, "containers/s", DENSITY)
        if not self.external:
            self.measure("cli.parallel", self.parallel, "containers/s", 4)
            self.streams()

    def density(self):
        names = []
        start = now()
        try:
            for i in range(DENSITY):
                name = self.prefix + "d" + str(i)
                self.cli("run", "-d", "--name", name, "alpine", "sleep", "3600")
                names.append(name)
            started = now()
            stats = self.cli("stats", "--no-stream", "--format", "{{json .}}", *names)
            sampled = now()
            rows = [json.loads(line) for line in stats.splitlines()]
            if (len(rows) != len(names) or {row["Name"] for row in rows} != set(names)
                    or any(int(row["PIDs"]) < 1 or row["MemUsage"].startswith("0B ")
                           for row in rows)):
                raise RuntimeError("incomplete stats")
            self.emit(name="resources.density", status="stats", stats=rows)
            checked = now()
        finally:
            if names:
                self.cli("rm", "-f", *names)
        return dict(start=started-start, stats=sampled-started,
                    check=checked-sampled, remove=now()-checked)

    def storage(self, kind, source):
        mount = ("-v", source + ":/d")
        def run(cmd):
            return self.cli("run", "--rm", "--network", "none", *mount,
                            "alpine", "sh", "-ec", cmd, timeout=300)
        def write():
            run("dd if=/dev/zero of=/d/f bs=1M count=1024 conv=fsync 2>/dev/null")
        def read():
            run("test \"$(stat -c %s /d/f)\" = 1073741824; dd if=/d/f of=/dev/null bs=1M 2>/dev/null")
        label = "storage." + kind
        if not self.measure(label+".write", write, "MiB/s", 1024):
            self.skip(label+".read", "write failed", "blocked")
            return
        if kind == "bind" and self.external and (Path(source) / "f").stat().st_size != 1024**3:
            raise RuntimeError("bind write did not reach the host")
        self.measure(label+".read", read, "MiB/s", 1024)

    def attached(self):
        self.cli("run", "--rm", "--network", "none", "alpine", "true", discard=True)

    def parallel(self):
        with ThreadPoolExecutor(4) as pool:
            tasks = [pool.submit(self.attached) for _ in range(4)]
            for task in tasks:
                task.result()

    def streams(self):
        if not self.external and b"Wick streaming capacity=" not in os.pread(self.log_fd, 65536, 0):
            for name in ("cli.stdout", "cli.stdin"):
                self.skip(name, "requires the kernel-stream UIO build")
            return
        size = 200 * 1024 * 1024
        self.measure("cli.stdout", lambda: self.cli("run", "--rm", "alpine", "head",
                     "-c", str(size), "/dev/zero", discard=True, timeout=300), "MiB/s", 200)
        def stdin():
            result = self.cli("run", "--rm", "-i", "alpine", "wc", "-c", data=bytes(size), timeout=300)
            if int(result.strip()) != size:
                raise RuntimeError("short stdin")
        self.measure("cli.stdin", stdin, "MiB/s", 200)

    def serve(self):
        self.measure("cli.run", self.attached)
        if self.external:
            self.streams()
            self.measure("cli.parallel", self.parallel, "containers/s", 4)
        self.storage("bind", str(self.project))
        vol = self.prefix + "v"
        try:
            self.cli("volume", "create", vol)
        except Exception as e:
            for op in ("write", "read"):
                self.skip("storage.volume."+op, e, "failed")
        else:
            try:
                self.storage("volume", vol)
            finally:
                self.cli("volume", "rm", vol)
        self.measure("cli.pull.warm", lambda: self.cli("pull", "-q", "alpine", timeout=300))
        context = self.root / "build"
        context.mkdir()
        (context / "Dockerfile").write_text("FROM alpine\n" + "".join(
            f"RUN echo {word} > /{word}\n" for word in ("one", "two", "three")))
        tag = self.prefix + ":latest"
        def build():
            self.cli("buildx", "build", "--builder", "default", "--load",
                     "--no-cache", "-q", "-t", tag, str(context), timeout=300)
        try:
            self.measure("cli.build", build)
        finally:
            if self.external and self.cli("images", "-q", tag).strip():
                self.cli("rmi", tag)

    def network(self, http):
        names = MATRIX["nat"][2:] if http else MATRIX["nat"][:2]
        if not http and not shutil.which("iperf3"):
            for name in names:
                self.skip(name, "missing iperf3")
            return
        try:
            image = "nginx:alpine" if http else "networkstatic/iperf3"
            self.cli("pull", "-q", image, timeout=300)
            with socket.socket() as s:
                s.bind(("127.0.0.1", 0))
                port = s.getsockname()[1]
            args = ["-p", f"127.0.0.1:{port}:{80 if http else 5201}", image]
            if not http:
                args.append("-s")
            service = self.prefix + ("web" if http else "iperf")
            with self.service(service, *args):
                if http:
                    def get():
                        conn = HTTPConnection("127.0.0.1", port, timeout=10)
                        try:
                            conn.request("GET", "/")
                            response = conn.getresponse()
                            if response.status != 200 or not response.read():
                                raise RuntimeError(response.status)
                        finally:
                            conn.close()
                    for attempt in range(150):
                        try:
                            get()
                            break
                        except OSError:
                            if attempt % 10 == 0:
                                state = self.api("GET", f"/containers/{service}/json")["State"]
                                if state["Status"] == "exited":
                                    logs = subprocess.run(["docker", "logs", service], env=self.env,
                                                          capture_output=True, timeout=10, check=True)
                                    detail = (logs.stdout + logs.stderr)[-350:].decode(errors="replace")
                                    raise RuntimeError(("nginx exited", state["ExitCode"], detail))
                            time.sleep(.1)
                    else:
                        raise TimeoutError("nginx did not become ready")
                    def batch():
                        for _ in range(200):
                            get()
                    self.measure(names[0], batch, "requests/s", 200)
                else:
                    time.sleep(2)
                    for name, n in zip(names, (1, 4)):
                        def iperf():
                            args = ["iperf3", "-c", "127.0.0.1", "-p", str(port),
                                    "-t", "5", "-J", "-P", str(n)]
                            result = json.loads(subprocess.check_output(args, timeout=35))
                            return result["end"]["sum_received"]["bits_per_second"] / 1e9
                        self.measure(name, iperf, "Gbit/s")
        except Exception as e:
            if all(name in self.rows for name in names):
                raise
            for name in names:
                if name not in self.rows:
                    self.skip(name, e, "failed")

    def run(self):
        print(self.mode, self.cli("--version").decode().strip(), flush=True)
        if self.mode != "nat":
            self.cli("pull", "-q", "alpine", timeout=300)
        if self.external:
            print("alpine", self.cli("image", "inspect", "alpine", "--format",
                                     "{{json .RepoDigests}}").decode().strip(), flush=True)
        if self.external or self.mode == "pair":
            self.pair()
        if self.external or self.mode == "serve":
            self.serve()
        if self.external or self.mode == "nat":
            self.network(True)
            self.network(False)
        expected = set(sum(MATRIX.values(), ()) if self.external else MATRIX[self.mode])
        if self.rows != expected:
            raise RuntimeError(("incomplete matrix", self.rows ^ expected))


def populate_bind(path, prefix=b"", block=None):
    if block is None:
        block = bytes(1024 * 1024)
    with path.open("xb") as stream:
        stream.write(prefix + block[len(prefix):])
        for _ in range(1023):
            stream.write(block)
        stream.flush()
        os.fsync(stream.fileno())
    path.chmod(0o644)


def race(probe, staging, program, image, policy, output, seed):
    import image_fixture
    import mmap
    from contextlib import ExitStack
    host_mapped = policy.endswith("-mapped")
    policy = policy.removesuffix("-mapped")
    if policy not in ("direct", "strict", "stock", "auto", "generation", "delayed", "loss", "fence",
                      "stalled", "demand", "demand-loss", "managed", "balanced"):
        raise ValueError("unknown race policy")

    def run(bench):
        image_fixture.seed(bench.root / "store", program)
        mount = f"{bench.project}:/d:ro"

        def guest(op):
            return bench.cli("run", "--rm", "--network", "none", "-v", mount, "wick-test", op)

        guest("bind-prime")
        with (bench.project / "data").open("w+b", buffering=0) as data, \
                (bench.project / "splice").open("w+b", buffering=0) as splice, \
                (bench.project / "mapped").open("w+b", buffering=0) as mapped, \
                (bench.project / "marker").open("wb", buffering=0) as marker, \
                ExitStack() as stack, ThreadPoolExecutor(max_workers=1) as pool:
            streams = (data, splice, mapped)
            views = []
            for stream in streams:
                stream.truncate(4096)
                if host_mapped:
                    views.append(stack.enter_context(
                        mmap.mmap(stream.fileno(), 4096, access=mmap.ACCESS_WRITE)))
            reader = pool.submit(guest, "bind-race-mapped" if host_mapped else "bind-race")
            # The guest rejects a late start and checks its own sample count.
            time.sleep(.15)
            publications = []
            for version in range(1, 201):
                value = bytes([version])
                if host_mapped:
                    for view in views:
                        view[0] = version
                    if any(os.pread(f.fileno(), 1, 0) != value for f in streams):
                        raise RuntimeError("mapped write invisible to host")
                else:
                    for stream in streams:
                        if os.pwrite(stream.fileno(), value, 0) != 1:
                            raise RuntimeError("short host write")
                if bench.publisher is not None:
                    start = now()
                    bench.publish()
                    publications.append(now() - start)
                marker.truncate(version)
                time.sleep(.0007)
            raw = bytes.fromhex(reader.result().decode("ascii"))
        if publications:
            median_us = statistics.median(publications) / 1000
            p95_us = sorted(publications)[math.ceil(.95 * len(publications)) - 1] / 1000
            bench.emit(name="storage.bind.publish", policy=policy, status="ok",
                       samples=len(publications), median_us=median_us, p95_us=p95_us)
            print("publication us median", median_us, "p95", p95_us, flush=True)
        if len(raw) != 11:
            raise RuntimeError("invalid race report")
        seen, stale, old_splice, old_map, final, final_map, err = raw[:7]
        wait = int.from_bytes(raw[7:], "big")
        if err:
            final_map = None
        if not 150 <= seen <= 200:
            raise RuntimeError(("insufficient marker observations", seen))
        if err not in (0, 19):  # Linux ARM64 ENODEV
            raise RuntimeError(("unexpected mmap error", err))
        valid = stale == 0 and old_splice == 0 and final == 200 and err == 19
        bench.emit(name="storage.bind.race", policy=policy, samples=seen,
                   status="ok" if valid else "stale", stale=stale,
                   writer="mmap" if host_mapped else "pwrite",
                   max_retry_us=None if host_mapped else wait,
                   final=final, splice_stale=old_splice, mapped_stale=old_map,
                   mapped_final=final_map, mmap_errno=err)
        print("race", policy, seen, stale, wait, old_splice, old_map, final, final_map, err, flush=True)
        return valid

    direct = {"strict": "project-direct", "stock": "project-ro"}.get(policy)
    return wick(probe, staging, image, "serve", output, seed, runner=run,
                cache_probe=not direct and policy != "direct", auto_invalidate=policy == "auto",
                direct_export=direct,
                generation=None if direct or policy in ("direct", "auto") else policy,
                race_probe=True)


def pipeline(probe, staging, kernel, program, mode, output, seed):
    import image_fixture
    if mode not in ("stock", "paired"):
        raise ValueError(mode)
    mib = 1024**2

    def run(bench):
        image_fixture.seed(bench.root / "store", program)
        block = hashlib.shake_256(b"pair").digest(4 * mib)
        with (bench.project / "f").open("xb") as stream:
            for _ in range(256):
                stream.write(block)
            stream.flush()
            os.fsync(stream.fileno())

        def command(arg):
            return bench.cli("run", "--rm", "--network", "none", "-v",
                             f"{bench.project}:/d:ro", "wick-test", "bind-pipeline", arg)

        command("check")
        for size in (1, 2, 4):
            times = list(map(int, command(str(size)).split()))
            if len(times) != 3 or min(times) <= 0:
                raise RuntimeError("invalid pipeline timing")
            print(mode, size, times, flush=True)
            for index, us in enumerate(times):
                bench.emit(name=f"bind.pipeline.{size}", status="ok", method=mode,
                           sample=index, ns=us * 1000, unit="MiB/s", value=1024e6 / us)

    def record(bench, log, result):
        log.seek(0)
        markers, totals, chunks = [], [], []
        for line in log:
            if match := re.search(rb"wisp: paired direct read (\d+)", line):
                markers.append(int(match[1]))
            if match := re.fullmatch(rb"info: project live_bytes=(\d+)\s*", line):
                totals.append(int(match[1]))
            if match := re.fullmatch(rb"info: placement calls=\d+ spans=\d+ chunk=(\d+)\s*", line):
                chunks.append(int(match[1]))
        # Three timed passes and a verified pass per size, plus boundary tests.
        expected = 12 * 1024 * mib + 9 * mib + 2 * 633
        if totals != [expected] or len(chunks) != 1 or markers != (chunks if mode == "paired" else []):
            raise RuntimeError(("pipeline verification", totals, expected, chunks, markers))
        bench.emit(name="bind.pipeline.check", status="ok", method=mode,
                   chunk=chunks[0], live_bytes=expected, paired=bool(markers))

    return wick(probe, staging, kernel, "serve", output, seed, runner=run, after_shutdown=record)


def sizes(probe, staging, kernel, program, method, output, seed):
    import image_fixture
    if method not in ("normal", "staged", "pages"):
        raise ValueError(method)
    sizes_kib = (4, 16, 64, 128, 256, 512, 1024)
    batch = 32 * 1024**2
    passes = 6

    def run(bench):
        image_fixture.seed(bench.root / "store", program)
        data = os.urandom(batch)
        (bench.project / "f").write_bytes(data)
        digest = hashlib.sha256(data).hexdigest()
        for kib in sizes_kib:
            for lanes in (1, 2):
                rates = []
                for sample in range(passes):
                    result = bench.cli("run", "--rm", "--network", "none", "-v",
                                       f"{bench.project}:/d:ro", "wick-test", "bind-sizes",
                                       str(kib), str(lanes), digest)
                    ns = int(result)
                    if ns <= 0:
                        raise RuntimeError("invalid size benchmark sample")
                    if sample:
                        rates.append(batch * 1e9 / (1024**2 * ns))
                        bench.emit(name=f"bind.sizes.{kib}.{lanes}", method=method, status="ok",
                                   sample=sample-1, ns=ns, value=rates[-1], unit="MiB/s")
                print(kib, lanes, round(statistics.median(rates)), round(min(rates)), flush=True)

    def record(bench, log, result):
        log.seek(0)
        totals = {}
        for line in log:
            if match := re.fullmatch(rb"info: project (placed_bytes|live_bytes)=(\d+)\s*", line):
                totals[match[1]] = int(match[2])
            if match := re.fullmatch(rb"info: placement queued=(\d+)\s*", line):
                totals[b"queued"] = int(match[1])
            if match := re.fullmatch(rb"info: placement calls=(\d+) spans=\d+ chunk=(\d+)\s*", line):
                totals[b"calls"], totals[b"chunk"] = map(int, match.groups())
        per_size = 2 * passes * batch
        full = tuple(kib for kib in sizes_kib if kib * 1024 >= totals.get(b"chunk", batch))
        eligible = {"normal": full, "pages": sizes_kib, "staged": ()}[method]
        if method == "normal" and not full:
            raise RuntimeError("missing full-size placement")
        if totals.get(b"live_bytes") != per_size * len(sizes_kib):
            raise RuntimeError(("incorrect live bytes", totals))
        if totals.get(b"placed_bytes") != per_size * len(eligible):
            raise RuntimeError(("incorrect placement bytes", totals))
        if eligible:
            chunk = totals[b"chunk"]
            calls = sum(per_size // min(kib * 1024, chunk) for kib in eligible)
            if totals[b"calls"] != calls:
                raise RuntimeError(("unexpected direct reads", calls, totals))
        bench.emit(name="bind.sizes.placement", status="ok", method=method,
                   placed=totals[b"placed_bytes"], calls=totals.get(b"calls", 0),
                   queued=totals[b"queued"])

    return wick(probe, staging, kernel, "serve", output, seed, runner=run,
                staged=method == "staged", small_reads=method == "pages", after_shutdown=record)


def pull_warm(bench):
    """Prime the image outside the warm pull timing, as in the full matrix."""
    def pull():
        return bench.cli("pull", "-q", "alpine", timeout=300)

    expected = pull()
    def check(output):
        if output != expected:
            raise RuntimeError("pull output changed during measurement")

    return bench.measure("cli.pull.warm", pull, check=check)


def check_warm_pull(bench, log, result):
    log.seek(0)
    pulls = [line for line in log if line.startswith(b"info: pull auth_ms=")]
    repeats = WARMUPS + samples("cli.pull.warm")
    if len(pulls) != repeats + 1 or not all(
            line.startswith(b"info: pull auth_ms=0 ") and line.rstrip().endswith(b"unchanged=true")
            for line in pulls[1:]):
        raise RuntimeError("expected conditional registry hits on all repeat pulls")


def bind_refill(bench, program):
    """Separate first-read invalidation from the remaining sequential transfer."""
    import image_fixture
    image_fixture.seed(bench.root / "store", program)
    populate_bind(bench.project / "f", block=hashlib.shake_256(b"wick").digest(1024 * 1024))
    samples = []
    for index in range(8):
        if index:
            time.sleep(1.1)  # Age the guest inode without touching host metadata.
        raw = bench.cli("run", "--rm", "--network", "none", "-v",
                        f"{bench.project}:/d", "wick-test", "bind-refill")
        prefix, total, warm = map(int, raw.split())
        if not 0 < prefix < total or warm <= 0:
            raise RuntimeError(("invalid refill sample", raw))
        samples.append((prefix, total, warm))
        print("cold" if not index else "expired", "first MiB / total / warm us",
              prefix, total, warm, flush=True)
    return samples


def record_refill(bench, log, samples):
    # Require exactly one host pass per launch including the cold control.
    log.seek(0)
    traffic = []
    validations = []
    for line in log:
        if match := re.fullmatch(
                rb"info: project cache fills=1 kept=(\d+) changes=0 read_bytes=(\d+)\s*", line):
            traffic.append(tuple(map(int, match.groups())))
        if match := re.fullmatch(rb"info: project validation_requests=(\d+)\s*", line):
            validations.append(int(match[1]))
    # Four passes of 1024 one-MiB reads per process, including byte verification.
    if traffic != [(len(samples) - 1, len(samples) * 1024**3)] or validations != [len(samples) * 4096]:
        raise RuntimeError(("unexpected refill traffic", traffic, validations))
    for index, (prefix, total, warm) in enumerate(samples):
        bench.emit(name="storage.bind.refill" if index else "storage.bind.cold",
                   status="ok", sample=index, prefix_us=prefix, remaining_us=total - prefix,
                   warm_us=warm, ns=total * 1000, value=total / 1000, unit="ms")


def bind_copy(bench, program, method):
    import image_fixture
    image_fixture.seed(bench.root / "store", program)
    # Repeat a fixed nonzero block to avoid a zero-page-only measurement.
    populate_bind(bench.project / "f", block=hashlib.shake_256(b"wick").digest(1024 * 1024))

    def run(operation):
        return bench.cli("run", "--rm", "--network", "none", "-v",
                         f"{bench.project}:/d:ro", "wick-test", "bind-" + operation)

    run("prime")
    run("prime")
    operation = "read" if method == "vector" else method.rsplit("-", 1)[-1]
    times = [int(value) * 1000 for value in run(operation).split()]
    if len(times) != 3 or min(times) <= 0:
        raise RuntimeError("invalid guest timings")
    return method, times


def record_copy(bench, log, result):
    log.seek(0)
    method, times = result
    live = method.startswith("live-")
    counts = []
    placed = []
    reads = []
    pattern = (rb"info: project live_bytes=(\d+)\s*" if live
               else rb"info: project cache .* read_bytes=(\d+)\s*")
    for line in log:
        if match := re.fullmatch(rb"info: project placed_bytes=(\d+)\s*", line):
            placed.append(int(match[1]))
        if match := re.fullmatch(rb"info: visibility .* read=(\d+) list=\d+\s*", line):
            reads.append(int(match[1]))
        if match := re.fullmatch(pattern, line):
            counts.append(int(match[1]))
    # Live reads include two readbacks and a full untimed verification pass.
    gib = 1024 ** 3
    if counts != [(4 if live else 1) * gib] or len(reads) != 1 or not reads[0]:
        raise RuntimeError(("unexpected project reads", counts, reads))
    required = {"vector": gib, "live-read": 4 * gib, "live-sendfile": 3 * gib,
                "live-pages-sendfile": 4 * gib}
    if placed != [required.get(method, 0)]:
        raise RuntimeError(("unexpected direct placement", placed))
    for phase, ns in zip(("first", "readback", "warm"), times):
        op = "sendfile" if phase == "first" and method.endswith("sendfile") else "read"
        bench.emit(name="storage.bind.copy." + phase, method=method, operation=op,
                   status="ok", ns=ns, value=1024e9 / ns, unit="MiB/s", total_fuse_bytes=counts[0],
                   placed_bytes=placed[0], total_fuse_reads=reads[0])
        print(method, phase, "ms", round(ns / 1e6, 3), flush=True)


def bind_delay(bench):
    """Hold the first eligible live read and require a sibling exec before release."""
    bench.cli("pull", "-q", "alpine", timeout=300)
    data = hashlib.shake_256(b"slow read").digest(2 * 1024 * 1024)
    (bench.project / "f").write_bytes(data)

    def markers():
        return os.pread(bench.log_fd, 65536, 0)

    name = bench.prefix + "reader"
    with bench.service(name, "--network", "none", "-v", f"{bench.project}:/d",
                       "alpine", "sh", "-ec",
                       "sleep 1; dd if=/d/f of=/d/out bs=1M 2>/dev/null; sleep 60"), \
            bench.service(bench.holder, "--network", "none", "alpine", "sleep", "60"):
        for _ in range(2500):
            if b"placement delay begin" in markers():
                break
            time.sleep(.002)
        else:
            raise TimeoutError("no delayed read")
        start = now()
        result = bench.cli("exec", bench.holder, "echo", "progress")
        elapsed = now() - start
        if result != b"progress\n" or b"placement delay end" in markers():
            raise RuntimeError(("sibling stalled or returned bad output", elapsed, result))
        for _ in range(2500):
            out = bench.project / "out"
            if out.exists() and out.stat().st_size == len(data):
                break
            time.sleep(.002)
        # A command too long for inline delivery still uses the staged path.
        if bench.cli("exec", bench.holder, "echo", "after delayed placement") != b"after delayed placement\n":
            raise RuntimeError("staged exec failed after placement")
    if b"placement delay end" not in markers() or (bench.project / "out").read_bytes() != data:
        raise RuntimeError("delayed read or guest write failed")
    bench.emit(name="storage.bind.concurrent_exec", status="ok", ns=elapsed,
               value=elapsed / 1e6, unit="ms")
    print("exec during 750 ms read delay, ms", elapsed / 1e6, flush=True)


def snapshot_files():
    for directory in range(40):
        for index in range(100):
            path = f"pkg{directory}/file{index}"
            yield path, path.encode().ljust(4096, b"!")


def publications(probe, staging, kernel, output, seed, discover=False):
    """Act as the sole writer and serialize complete batches with VM exits."""
    import mmap
    with tempfile.TemporaryDirectory(dir="/private/tmp") as name, \
            tempfile.TemporaryDirectory(dir=staging) as stage, open(output, "x") as stream:
        root = Path(name)
        project, store = root / "project", root / "store"
        project.mkdir()
        store.mkdir(mode=0o700)
        shutil.copyfile(seed, root / "disk")
        populate_bind(project / "f", prefix=b"first")
        (project / "sub").mkdir()
        (project / "sub/input").write_bytes(b"original")
        expected = dict(snapshot_files())
        for path, contents in expected.items():
            target = project / path
            target.parent.mkdir(exist_ok=True)
            target.write_bytes(contents)
        paths = list(expected)[:100]
        scenarios = (("initial", 0), ("complete", 0), ("complete", 1), ("complete", 100),
                     ("incomplete", 2), ("rename", 1), ("lost", 1), ("complete", 0))
        if discover:
            scenarios = (("initial", 0), ("unchanged", 0), ("mapped", 1), ("atomic", 100),
                         ("rename", 1), ("large", 0), ("unchanged", 0))
        prefix = "first"
        for base, (scenario, count) in enumerate(scenarios):
            reason = "complete" if scenario == "rename" else scenario
            changes = paths[:count]
            for path in changes:
                target = project / path
                expected[path] = bytes([65 + base]) * 4096
                if count == 1:
                    stamp = target.stat()
                    with target.open("r+b") as file, mmap.mmap(file.fileno(), 4096) as view:
                        view[:] = expected[path]
                    if discover:
                        os.utime(target, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
                        if target.stat().st_mtime_ns != stamp.st_mtime_ns:
                            raise RuntimeError("failed to restore mapped file mtime")
                else:
                    temp = project / "replacement"
                    temp.write_bytes(expected[path])
                    temp.replace(target)
            seal = [f"snapshot-count={count}"]
            if reason == "lost":
                seal, changes = [], []
            if reason == "incomplete":
                changes = changes[1:]
            if scenario == "rename":
                # A rename following a valid replacement forces a complete rebuild.
                old, new = "pkg1/file0", "pkg1/renamed"
                (project / old).rename(project / new)
                expected[new] = expected.pop(old)
                changes += [old, new]
                seal = [f"snapshot-count={len(changes)}"]
            if scenario == "large":
                prefix = "later"
                with (project / "f").open("r+b") as file:
                    file.write(prefix.encode())
            options = [*seal, *("replace=" + path for path in changes), f"project-publish={project}"]
            if discover:
                options = [f"project-discover={project}"]
                reason = "discover"
            args = [probe, stage, kernel, "serve", f"volumes={root}/disk",
                    f"snapshot-base={base}", *options, f"store={store}"]
            with tempfile.TemporaryFile() as log, subprocess.Popen(
                    args, stdout=log, stderr=subprocess.STDOUT) as vm:
                try:
                    for _ in range(400):
                        text = os.pread(log.fileno(), 65536, 0).decode(errors="replace")
                        if "DOCKER_HOST=unix://" in text:
                            socket_path = text.split("DOCKER_HOST=unix://")[1].splitlines()[0]
                            break
                        if vm.poll() is not None:
                            raise RuntimeError(text[-1200:])
                        time.sleep(.05)
                    else:
                        raise TimeoutError("no publication socket")
                    bench = Bench("serve", socket_path, root, stream)
                    if not base:
                        bench.cli("pull", "-q", "alpine", timeout=300)
                    match = re.search(
                        r"publication generation=(\d+) edits=(\d+) ns=(\d+) rebuilt=(true|false)", text)
                    rebuild = scenario in ("initial", "rename") if discover else scenario != "complete"
                    cloned = None
                    if discover and not rebuild:
                        scan = re.search(r"discovery reused=(\d+) cloned=(\d+)", text)
                        if not scan or tuple(map(int, scan.groups())) != (4001-count, count+1):
                            raise RuntimeError("incorrect discovery totals: " + text[:500])
                        cloned = int(scan[2])
                    accepted = len(changes) if reason == "complete" else 0
                    if (not match or tuple(map(int, match.groups()[:2])) != (base + 1, accepted)
                            or (match[4] == "true") != rebuild or f"workspace batch={reason}" not in text):
                        raise RuntimeError("wrong publication")
                    active = store / ".wick-publication" / ".wick-input"
                    for path, contents in expected.items():
                        if (active / path).read_bytes() != contents:
                            raise RuntimeError("incorrect clone " + path)
                    # Compare the full digest in Linux to fit the short output protocol.
                    digest = hashlib.sha256()
                    for path in sorted(expected):
                        digest.update(expected[path])
                    cmd = (f'cd /d; test "$(head -c5 f)" = {prefix}; '
                           f'test "$(cat pkg*/* | sha256sum)" = "{digest.hexdigest()}  -"; echo ok')
                    upcoming, edits = scenarios[base + 1] if base + 1 < len(scenarios) else ("", 0)
                    for attempt in range(2):
                        if attempt and edits and upcoming != "mapped":
                            (project / paths[0]).write_bytes(b"?" * 4096)
                        result = bench.cli("run", "--rm", "--network", "none", "-v",
                                           f"{project}:/d:ro", "alpine", "sh", "-ec", cmd)
                        if result != b"ok\n":
                            raise RuntimeError("guest read wrong generation")
                    vm.terminate()
                    if vm.wait(timeout=20) or active.exists():
                        raise RuntimeError("generation handoff failed")
                    ns = int(match[3])
                    metric = "storage.bind.discovery" if discover else "storage.bind.publication"
                    bench.emit(name=metric, status="ok", generation=base+1, cloned=cloned,
                               edits=count if discover else accepted, reason=reason,
                               scenario=scenario, rebuilt=rebuild,
                               ns=ns, value=ns / 1e6, unit="ms")
                    print("generation", base+1, reason, "rebuilt", rebuild, "ms", ns / 1e6, flush=True)
                except Exception:
                    print(os.pread(log.fileno(), 65536, 0).decode(errors="replace")[-2500:])
                    raise
                finally:
                    if vm.poll() is None:
                        vm.kill()
                    vm.wait()


def snapshot_host_reads(bench, source):
    # macOS UBC control. Match the 512 KiB guest transfer size and
    # reuse the destination buffer. Only the first pass primes the clone.
    clone = bench.root / "store" / ".wick-input" / "f"
    block = bytearray(512 * 1024)
    for label, path in (("clone", clone), ("repeat", clone), ("source", source)):
        with path.open("rb", buffering=0) as stream:
            start = now()
            for _ in range(2048):
                if stream.readinto(block) != len(block):
                    raise RuntimeError("short snapshot host read")
            ns = now() - start
        bench.emit(name="storage.bind.host." + label, status="ok", ns=ns,
                   value=ns / 1e6, unit="ms")
        print("host read", label, "ms", round(ns / 1e6, 3), flush=True)


def host_flow(output):
    """Warm macOS file into reusable shared memory, without guest or virtqueues."""
    import mmap
    with tempfile.TemporaryDirectory(dir="/private/tmp") as name, open(output, "x") as stream:
        bench = Bench("host", "", Path(name), stream)
        source = bench.root / "source"
        populate_bind(source)
        with source.open("rb", buffering=0) as file:
            for size in (512 * 1024, 1024 * 1024):
                with mmap.mmap(-1, size) as target:
                    for span in (4096, size):
                        vectors = [memoryview(target)[i:i+span] for i in range(0, size, span)]
                        def copy():
                            for offset in range(0, 1024**3, size):
                                if os.preadv(file.fileno(), vectors, offset) != size:
                                    raise RuntimeError("short host read")
                        try:
                            label = f"flow.host.{size}.{span}"
                            if not bench.measure(label, copy, "MiB/s", 1024):
                                raise RuntimeError("host copy failed")
                        finally:
                            for vector in vectors:
                                vector.release()


def flow(probe, staging, kernel, method, output, seed):
    if method not in ("pages", "merge", "staged", "small", "parallel"):
        raise ValueError(method)
    reader_counts = (2, 4)
    pattern_bytes = 8 * 1024**2 + 317
    pattern_chunk = 65536 if method == "small" else 1048576

    def run(bench):
        if not bind_read(bench):
            return False

        def command(cmd):
            return bench.cli("run", "--rm", "--network", "none", "-v",
                             f"{bench.project}:/d", "alpine", "sh", "-ec", cmd)

        for readers in reader_counts:
            count = 1024 // readers
            parts = [f"dd if=/d/f of=/dev/null bs=1M count={count} skip={n*count} 2>/dev/null & p{n}=$!"
                     for n in range(readers)]
            cmd = "; ".join(parts + [f"wait $p{n}" for n in range(readers)])
            if not bench.measure(f"flow.readers.{readers}", lambda: command(cmd), "MiB/s", 1024):
                raise RuntimeError("parallel read failed")
        # Verify page order, partial EOF and a mapped mutation across both chunk sizes.
        import mmap
        probe = bench.project / "pattern"
        probe.write_bytes(os.urandom(pattern_bytes))
        stamp = probe.stat()
        with probe.open("r+b") as stream, mmap.mmap(stream.fileno(), 0) as view:
            for turn in range(2):
                if turn:
                    for i in (pattern_chunk - 1, pattern_chunk):
                        view[i] ^= 0xff
                    os.utime(probe, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
                command(f"dd if=/d/pattern of=/d/copy bs={pattern_chunk} 2>/dev/null")
                if (bench.project / "copy").read_bytes() != view[:]:
                    raise RuntimeError("incorrect live transfer")
        return True

    def record(bench, log, result):
        log.seek(0)
        placed = queued = counters = parallel = None
        for line in log:
            if match := re.fullmatch(rb"info: project placed_bytes=(\d+)\s*", line):
                placed = int(match[1])
            if match := re.fullmatch(rb"info: placement queued=(\d+)\s*", line):
                queued = int(match[1])
            if match := re.fullmatch(rb"info: parallel calls=(\d+) tail_bytes=(\d+)\s*", line):
                parallel = tuple(map(int, match.groups()))
            if match := re.fullmatch(rb"info: placement calls=(\d+) spans=(\d+) chunk=(\d+)\s*", line):
                counters = tuple(map(int, match.groups()))
        # First pass, warm single reads, four passes in one invocation and
        # one GiB split between the children of each parallel invocation.
        passes = 1 + WARMUPS + samples("storage.bind.read") + 4
        passes += sum(WARMUPS + samples(f"flow.readers.{n}") for n in reader_counts)
        expected = 0 if method == "staged" else passes * 1024**3 + 2 * pattern_bytes
        if method == "small":
            # Both Alpine cat invocations in check_bind_visibility issue
            # page-sized requests that end at the five-byte probe's EOF.
            expected += len(b"aXcd\n") + len(b"swap\n")
        if placed != expected:
            raise RuntimeError(("unexpected direct bytes", placed, expected))
        if queued is None or (counters is None) != (method == "staged"):
            raise RuntimeError(("unexpected placement counters", queued, counters))
        calls, spans, chunk = counters or (0, 0, 0)
        copied = 0
        if method == "parallel":
            # The partial EOFs stop within the prefix.
            copied = (expected - 2 * 317) * 3 // 8
            if parallel != (calls, copied):
                raise RuntimeError(("unexpected parallel reads", parallel, calls, copied))
        if calls:
            print("calls", calls, "queued", queued, "spans/read", spans/calls, "chunk", chunk, flush=True)
        bench.emit(name="flow.placement", status="ok", calls=calls, spans=spans, queued=queued,
                   placed=placed, chunk=chunk, method=method, copied_tail_bytes=copied)

    return wick(probe, staging, kernel, "serve", output, seed, runner=run,
                staged=method == "staged", merge=method == "merge",
                small_reads=method == "small", parallel_reads=method == "parallel",
                after_shutdown=record)


def bind_read(bench):
    """Isolate the matrix's warm bind read from guest writes and registry timing."""
    bench.cli("pull", "-q", "alpine", timeout=300)
    source = bench.project / "f"

    if bench.snapshot:
        import mmap
        # Dirty the live file before even the first guest page fault.
        with source.open("r+b") as stream, mmap.mmap(stream.fileno(), 4096) as view:
            view[:5] = b"other"
            if os.pread(stream.fileno(), 5, 0) != b"other":
                raise RuntimeError("missing host edit")
        (bench.project / "sub" / "input").unlink()
        (bench.project / "added").touch()
        if bench.snapshot == "snapshot-many":
            for path, contents in snapshot_files():
                if (bench.root / "store" / ".wick-input" / path).read_bytes() != contents:
                    raise RuntimeError("incorrect cloned file: " + path)
    else:
        populate_bind(source)

    def run(cmd):
        suffix = ":ro" if bench.cache_probe else ""
        return bench.cli("run", "--rm", "--network", "none", "-v",
                         f"{bench.project}:/d{suffix}", "alpine", "sh", "-ec", cmd)

    def read(path="/d/f"):
        run(f'test "$(stat -c %s {path})" = 1073741824; dd if={path} of=/dev/null bs=1M 2>/dev/null')

    def vm_usage():
        raw = subprocess.check_output(["ps", "-p", str(bench.vm_pid), "-o", "time=,rss="])
        cpu, rss = raw.split()
        minutes, seconds = cpu.split(b":")
        return int(minutes) * 60 + float(seconds), int(rss)

    if bench.prime:
        # Initialize the same image and mount without opening the target.
        for phase in ("initial", "repeat"):
            start = now()
            run("true")
            ns = now() - start
            bench.emit(name=f"storage.bind.launch.{phase}", status="ok", ns=ns,
                       value=ns / 1e6, unit="ms")
            print(phase, "empty bind launch ms", round(ns / 1e6, 3), flush=True)
    if bench.snapshot == "snapshot-warm":
        snapshot_host_reads(bench, source)
    if not bench.external:
        cpu_start, rss_before = vm_usage()
    start = now()
    read()
    first_ns = now() - start
    if not bench.external and bench.cache_probe:
        cpu_first, rss_first = vm_usage()
        bench.emit(name="storage.bind.first_usage", status="ok", cpu_s=cpu_first - cpu_start,
                   rss_before_kib=rss_before, rss_after_kib=rss_first)
        print("first read VM RSS MiB", rss_before // 1024, rss_first // 1024, flush=True)
    bench.emit(name="storage.bind.first", status="ok", ns=first_ns,
               value=1024e9 / first_ns, unit="MiB/s")
    print("first guest read MiB/s", round(1024e9 / first_ns, 3), flush=True)
    if not bench.measure("storage.bind.read", read, "MiB/s", 1024):
        raise RuntimeError("bind read failed")
    start = now()
    run("for i in 1 2 3 4; do dd if=/d/f of=/dev/null bs=1M 2>/dev/null; done")
    batch_ns = now() - start
    if not bench.external:
        cpu_seconds = vm_usage()[0] - cpu_start
        bench.emit(name="storage.bind.cpu", status="ok", value=cpu_seconds, unit="s")
        print("Wick CPU seconds for 13 GiB", round(cpu_seconds, 2), flush=True)
    bench.emit(name="storage.bind.batch", status="ok", ns=batch_ns,
               value=4096e9 / batch_ns, unit="MiB/s")
    print("four reads in one container MiB/s", round(4096e9 / batch_ns, 3), flush=True)
    if bench.soak:
        start = now()
        run("for i in $(seq 80); do dd if=/d/f of=/dev/null bs=1M 2>/dev/null; done")
        ns = now() - start
        bench.emit(name="storage.bind.sustained", status="ok", ns=ns,
                   value=81920e9 / ns, unit="MiB/s")
        print("80 GiB sustained MiB/s", round(81920e9 / ns, 3), flush=True)
        measure_neighbor(bench, run, read)
        measure_refills(bench, read)
    if bench.snapshot:
        if run("test ! -e /d/added; head -c5 /d/f; echo") != b"first\n":
            raise RuntimeError("mapped edit leaked into snapshot")
        source.write_bytes(b"short")
        if run("tail -c1 /d/f | od -An -tx1").split() != [b"00"]:
            raise RuntimeError("truncation leaked into snapshot")
        (bench.project / "added").replace(source)
        result = run("test $(stat -c %s /d/f) = 1073741824; "
                     "if (echo x >>/d/f) 2>/dev/null; then exit 1; fi; "
                     "head -c5 /d/f; cat /d/sub/input; echo")
        if result != b"firstoriginal\n":
            raise RuntimeError("snapshot contents changed")
        bench.emit(name="storage.bind.snapshot_isolation", status="ok")
        print("snapshot isolation verified", flush=True)
        return True
    stamp = source.stat()
    with source.open("r+b") as stream:
        stream.seek(524287)
        stream.write(b"XY")
    os.utime(source, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
    bench.publish()
    observed = run("dd if=/d/f bs=1 skip=524287 count=2 2>/dev/null | od -An -tx1")
    fresh = observed.split() == [b"58", b"59"]
    bench.emit(name="storage.bind.edit", status="ok" if fresh else "stale")
    print("same-mtime edit visible", fresh, flush=True)
    if bench.cache_probe:
        # Refill after a second edit with the VM and host mapping already
        # exercised. Keep this separate from the 13 GiB CPU interval.
        with source.open("r+b") as stream:
            stream.seek(524287)
            stream.write(b"AB")
        os.utime(source, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
        bench.publish()
        start = now()
        read()
        refill_ns = now() - start
        observed = run("dd if=/d/f bs=1 skip=524287 count=2 2>/dev/null | od -An -tx1")
        refill_ok = observed.split() == [b"41", b"42"]
        bench.emit(name="storage.bind.refill", status="ok" if refill_ok else "stale",
                   ns=refill_ns, value=1024e9 / refill_ns, unit="MiB/s")
        print("post-edit read MiB/s", round(1024e9 / refill_ns, 3), "visible", refill_ok, flush=True)
        # A second inode while the original remains cached distinguishes
        # a fresh allocation from a refill in the same running VM.
        second = bench.project / "new"
        populate_bind(second, b"next\n")
        os.utime(second, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
        start = now()
        read("/d/new")
        second_ns = now() - start
        bench.emit(name="storage.bind.second", status="ok", ns=second_ns,
                   value=1024e9 / second_ns, unit="MiB/s")
        print("second file MiB/s", round(1024e9 / second_ns, 3), flush=True)
        second.replace(source)
        bench.publish()
        replaced = run("head -c5 /d/f") == b"next\n"
        denied = run("if (echo x >>/d/f) 2>/dev/null; then echo wrote; else echo denied; fi")
        read_only = denied == b"denied\n" and source.stat().st_size == stamp.st_size
        bench.emit(name="storage.bind.replace", status="ok" if replaced else "stale")
        bench.emit(name="storage.bind.readonly", status="ok" if read_only else "writable")
        print("cache replacement visible", replaced, flush=True)
        print("read-only append denied", read_only, flush=True)
        return fresh and refill_ok and replaced and read_only
    return check_bind_visibility(bench, run) and fresh


def measure_neighbor(bench, run, read):
    """Rewrite a watched neighbor before each read of the unchanged GiB."""
    neighbor = bench.project / "neighbor"
    times = []
    with neighbor.open("w+b", buffering=0) as writer:
        for version in range(9):
            value = f"{version}\n".encode()
            if os.pwrite(writer.fileno(), value, 0) != len(value):
                raise RuntimeError("short neighbor write")
            observed = run("cat /d/neighbor")
            if observed != value:
                raise RuntimeError(("stale neighbor", observed, value))
            start = now()
            read()
            if version:
                times.append((now() - start) / 1e6)
    rate = 1024 * 1000 / statistics.mean(times)
    bench.emit(name="storage.bind.neighbor", status="ok", unit="MiB/s", value=rate,
               samples_ms=times)
    print("neighbor edits MiB/s", round(rate), "ms", [round(t) for t in times], flush=True)


def measure_refills(bench, read):
    """Include launch and teardown. Keep this separate from the single-container soak."""
    times = []
    for _ in range(60):
        start = now()
        read()
        times.append((now() - start) / 1e6)
    median = statistics.median(times)
    p95 = sorted(times)[math.ceil(.95 * len(times)) - 1]
    rate = 1024 * 1000 / statistics.mean(times)
    bench.emit(name="storage.bind.passes", status="ok", unit="ms", samples=times,
               median=median, p95=p95, maximum=max(times), mib_per_s=rate)
    print("pass median/p95/max ms", round(median, 2), round(p95, 2), round(max(times), 2),
          "aggregate MiB/s", round(rate), flush=True)


def receive_probe(bench, path):
    return bench.cli("exec", bench.holder, "sh", "-ec",
                     f"for i in $(seq 200); do if test -e {path}; then cat {path}; "
                     "exit 0; fi; sleep .02; done; exit 1")


def check_region_expiry(bench):
    """Read across the 512 MiB boundary and beyond the last region boundary."""
    import mmap
    source = bench.project / "regions"
    mib = 1024 * 1024
    offsets = (510 * mib, 513 * mib - 1, 1074 * mib)
    script = """
        cd /d
        sample() {
            dd if=regions bs=3M skip=170 count=1 of=/tmp/blob 2>/dev/null
            test "$(wc -c </tmp/blob)" = 3145728
            head -c1 /tmp/blob
            tail -c1 /tmp/blob
            dd if=regions bs=3M skip=358 count=1 of=/tmp/blob 2>/dev/null
            test "$(wc -c </tmp/blob)" = 3145728
            head -c1 /tmp/blob
        }
        sample >/tmp/first
        mv /tmp/first /tmp/ready
        for i in $(seq 150); do
            if test -e regions-go; then
                sleep 1.1
                sample >/tmp/next
                mv /tmp/next /tmp/result
                sleep 60
                exit 0
            fi
            sleep .02
        done
        exit 1
    """
    with source.open("w+b") as stream:
        stream.truncate(1077 * mib)
        with mmap.mmap(stream.fileno(), 0) as view:
            for offset in offsets:
                view[offset] = ord("A")
            with bench.service(bench.holder, "--network", "none", "-v", f"{bench.project}:/d:ro",
                               "alpine", "sh", "-ec", script):
                if receive_probe(bench, "/tmp/ready") != b"AAA":
                    raise RuntimeError("region priming failed")
                for offset in offsets:
                    view[offset] = ord("B")
                (bench.project / "regions-go").touch()
                result = receive_probe(bench, "/tmp/result")
    bench.emit(name="storage.bind.regions", status="ok" if result == b"BBB" else "stale")
    print("region expiry", result, flush=True)
    return result == b"BBB"


def check_bulk(bench, mapped, allow_delay=False):
    """Prime a full MiB, then read offset zero through two pre-existing opens."""
    import mmap
    writer = "mapped" if mapped else "pwrite"
    source = bench.project / ("bulk-" + writer)
    marker = source.name + "-go"
    source.write_bytes(b"A" * 1048576)
    script = """
        cd /d
        exec 3<"$1" 4<"$1"
        sample() {
            dd bs=1M count=1 of=/tmp/blob 2>/dev/null
            test "$(wc -c </tmp/blob)" = 1048576
            head -c1 /tmp/blob
        }
        sample <"$1" > /tmp/first
        mv /tmp/first /tmp/ready
        for i in $(seq 150); do
            if test -e "$2"; then
                sample <&3 >/tmp/next
                sleep 1.1
                sample <&4 >>/tmp/next
                mv /tmp/next /tmp/result
                sleep 60
                exit 0
            fi
            sleep .02
        done
        exit 1
    """

    with source.open("r+b") as stream, mmap.mmap(stream.fileno(), 4096) as view:
        view[0] = ord("A")  # Dirty before priming, keep the mapping live.
        with bench.service(bench.holder, "--network", "none", "-v", f"{bench.project}:/d:ro",
                           "alpine", "sh", "-ec", script, "sh", source.name, marker):
            if receive_probe(bench, "/tmp/ready") != b"A":
                raise RuntimeError("bulk read priming failed")
            if mapped:
                view[0] = ord("B")
            else:
                stamp = source.stat()
                os.pwrite(stream.fileno(), b"B", 0)
                os.utime(source, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
            if os.pread(stream.fileno(), 1, 0) != b"B":
                raise RuntimeError("missing bulk host edit")
            (bench.project / marker).touch()
            observed = receive_probe(bench, "/tmp/result")
    if observed not in (b"AA", b"AB", b"BA", b"BB"):
        raise RuntimeError(("unexpected bulk read", observed))
    for phase, value in zip(("immediate", "late"), observed):
        bench.emit(name=f"storage.bind.bulk.{writer}.{phase}",
                   status="ok" if value == ord("B") else "stale")
    print("bulk", writer, observed, flush=True)
    return observed == b"BB" or (mapped and allow_delay and observed == b"AB")


def check_cached_handles(bench):
    """Order host changes after reads on four open, read-only descriptors."""
    names = ("modified", "restored", "truncated", "renamed")
    for name in names:
        (bench.project / name).write_bytes(b"abcd")
    loss_check = """
            for j in $(seq 150); do
                if test -e lost; then
                    if byte <&3 > /tmp/old; then exit 1; fi
                    test ! -s /tmp/old
                    if cat modified > /tmp/new 2>/dev/null; then exit 1; fi
                    test ! -s /tmp/new
                    touch /tmp/denied
                    sleep 60
                    exit 0
                fi
                sleep .02
            done
            exit 1
        """ if bench.publisher is not None else ""
    script = """
        cd /d
        exec 3<modified 4<restored 5<truncated 6<renamed
        byte() { dd bs=1 count=1 2>/dev/null; }
        { byte <&3; byte <&4; byte <&5; byte <&6; } > /tmp/first
        mv /tmp/first /tmp/ready
        for i in $(seq 150); do
            if test -e go; then
                {
                    byte <&3; echo .
                    byte <&4; echo .
                    byte <&5; echo .
                    byte <&6; echo .
                } > /tmp/next
                cat modified restored truncated renamed >> /tmp/next
                mv /tmp/next /tmp/result
                """ + loss_check + """
                sleep 60
                exit 0
            fi
            sleep .02
        done
        exit 1
    """

    with bench.service(bench.holder, "--network", "none", "-v", f"{bench.project}:/d:ro",
                       "alpine", "sh", "-ec", script):
        if receive_probe(bench, "/tmp/ready") != b"aaaa":
            raise RuntimeError("held descriptor priming failed")
        for name in names[:2]:
            path = bench.project / name
            stamp = path.stat()
            with path.open("r+b") as stream:
                stream.write(b"aXcd")
            delta = 0 if name == "restored" else 2_000_000_000
            os.utime(path, ns=(stamp.st_atime_ns, stamp.st_mtime_ns + delta))
        (bench.project / "truncated").write_bytes(b"a")
        swap = bench.project / "swap"
        swap.write_bytes(b"next")
        swap.replace(bench.project / "renamed")
        bench.publish()
        (bench.project / "go").touch()
        data = receive_probe(bench, "/tmp/result")
        if bench.publisher is not None:
            bench.publisher.shutdown(socket.SHUT_WR)
            if bench.publisher.recv(1):
                raise RuntimeError("unexpected publication in flight")
            (bench.project / "lost").touch()
            receive_probe(bench, "/tmp/denied")
            bench.emit(name="storage.bind.publisher_loss", status="ok")
            print("publisher loss denied held and new reads", flush=True)
    parts = data.split(b".\n")
    if len(parts) != 5:
        raise RuntimeError(("unexpected probe output", data))
    passed = True
    expected_bytes = (b"X", b"X", b"", b"b", b"aXcdaXcdanext")
    for name, actual, expected in zip((*names, "reopened"), parts, expected_bytes):
        ok = actual == expected
        bench.emit(name="storage.bind.held." + name, status="ok" if ok else "stale")
        print("held", name, actual, ok, flush=True)
        passed &= ok
    return passed


def bind_writable(bench):
    """Exercise project-rw without selecting a cache policy on the command line."""
    bench.soak = True
    ok = bind_read(bench)
    source = bench.project / "shared"
    source.write_bytes(b"A" * 1048576)

    def run(script, suffix=""):
        # Serial control frames require one newline-terminated result.
        return bench.cli("run", "--rm", "--network", "none", "-v",
                         f"{bench.project}:/d{suffix}", "alpine", "sh", "-ec", script + "\necho")

    sample = """
        cd /d
        sample() {
            dd bs=1M count=1 of=/tmp/blob 2>/dev/null
            test "$(wc -c </tmp/blob)" = 1048576
            head -c1 /tmp/blob
        }
    """
    # Keep readers open across descriptor upgrades, writes and truncation.
    held = run(sample + """
        exec 3<shared 4<shared
        sample <shared
        printf B | dd of=shared conv=notrunc 2>/dev/null
        sample <&3
        : >shared
        dd bs=1M count=1 of=/tmp/empty <&4 2>/dev/null
        test ! -s /tmp/empty
    """)
    if held != b"AB\n" or source.stat().st_size:
        raise RuntimeError(("guest write or truncation stale", held))
    source.write_bytes(b"C" * 1048576)
    before = run(sample + "sample <shared", ":ro")
    written = run(sample + "printf D | dd of=shared conv=notrunc 2>/dev/null; sample <shared")
    after = run(sample + "sample <shared; if (echo x >>shared) 2>/dev/null; then exit 1; fi", ":ro")
    if before + written + after != b"C\nD\nD\n" or source.read_bytes() != b"D" + b"C" * 1048575:
        raise RuntimeError(("cross-container edit stale", before, after))
    print("guest write, truncate and sequential container grants verified", flush=True)
    ok = check_cached_handles(bench) and ok
    ok = check_bulk(bench, False) and ok
    ok = check_bulk(bench, True, allow_delay=True) and ok
    return check_region_expiry(bench) and ok


def check_writable_cache(bench, log, result):
    check_generation(log, "balanced", False)


def check_bind_visibility(bench, run):
    # Keep a descriptor open across a host edit. The first byte primes the
    # same guest page as the next byte, even with readahead disabled.
    probe = bench.project / "probe"
    probe.write_bytes(b"abcd\n")
    stamp = probe.stat()
    (bench.project / "check.sh").write_text("""
        cd /d
        exec 3<probe
        dd bs=1 count=1 <&3 2>/dev/null
        echo ready > ready
        for i in $(seq 150); do
            if test -e probe-go; then
                dd bs=1 count=1 <&3 2>/dev/null
                cat probe
                exit 0
            fi
            sleep .02
        done
        exit 1
    """)
    with ThreadPoolExecutor(max_workers=1) as pool:
        result = pool.submit(run, "sh -e /d/check.sh")
        for _ in range(500):
            if result.done() or (bench.project / "ready").exists():
                break
            time.sleep(.02)
        else:
            raise TimeoutError("guest did not open probe")
        with probe.open("r+b") as stream:
            stream.write(b"aXcd\n")
        os.utime(probe, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
        (bench.project / "probe-go").touch()
        data = result.result()
    replacement = bench.project / "swap"
    replacement.write_bytes(b"swap\n")
    os.utime(replacement, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
    replacement.replace(probe)
    checks = dict(held=data[:2] == b"aX", reopened=data[2:] == b"aXcd\n",
                  replaced=run("cat /d/probe") == b"swap\n")
    print("bind visibility", checks, flush=True)
    bench.emit(name="storage.bind.visibility", status="ok" if all(checks.values()) else "stale",
               **checks)
    return all(checks.values())


def record_fill(bench, log):
    """Collect diagnostics only after the VM has exited and flushed its log."""
    log.seek(0)
    resident = ready = None
    for line in log:
        if match := re.fullmatch(rb"info: fill ready_resident_mib=(\d+)\s*", line):
            resident = int(match[1])
        if match := re.fullmatch(rb"info: fill ready_ms=(\d+) host=(true|false) guest=(true|false)\s*", line):
            ready = match
    if ready is None and resident is None:
        return
    if ready is None or resident is None:
        raise RuntimeError("incomplete first-touch measurements")
    bench.emit(name="storage.bind.boot", status="ok", ready_ms=int(ready[1]),
               resident_mib=resident, host=ready[2] == b"true", guest=ready[3] == b"true")


def check_generation(log, mode, race_probe):
    # Fail a nominally fast test if a mismatched kernel silently ran
    # normal automatic invalidation, or the watcher stopped reporting.
    log.seek(0, 2)
    report = os.pread(log.fileno(), 4096, max(0, log.tell() - 4096))
    match = re.search(rb"project generation=(\d+) lease=(\d+)", report)
    if match is None:
        raise RuntimeError("missing generation counters")
    epoch, lease = map(int, match.groups())
    lost = mode in ("loss", "demand-loss", "balanced-loss") or (mode == "managed" and not race_probe)
    if mode == "managed" and race_probe and epoch != 201:
        raise RuntimeError(("unexpected publication count", epoch))
    bypass = mode == "balanced" and race_probe
    if lease == 0 or lease % 2 or (epoch == 1 and not bypass) or (epoch == 0) != lost:
        raise RuntimeError(("unexpected watcher or grant state", epoch, lease))
    if bypass and not re.search(rb"validation_requests=0\b", report):
        raise RuntimeError("small reads did not bypass the cache")
    if mode in ("fence", "stalled"):
        polls = re.search(rb"polls=(\d+)", report)
        if polls is None or int(polls[1]) <= 1:
            raise RuntimeError("host poll fence inactive")
    if mode in ("demand", "demand-loss", "balanced", "balanced-loss") and not bypass:
        count = re.search(rb"validation_requests=(\d+)", report)
        if count is None or int(count[1]) < 8:
            raise RuntimeError("missing guest validation requests")
        if mode in ("demand-loss", "balanced-loss") and int(count[1]) != 8:
            raise RuntimeError("watch failure did not disable the fast path")
    if mode == "balanced" and not race_probe:
        # Each of eight distinct edits precedes its own validation drain.
        if epoch < 9:
            raise RuntimeError("missing neighbor change notifications")
        data = re.search(rb"project cache .*read_bytes=(\d+)", report)
        if data is None or int(data[1]) >= 48 * 1024**3:
            raise RuntimeError("expected cache hits across the sustained and repeated reads")
    if mode in ("generation", "fence", "demand", "managed") and not race_probe:
        attrs = re.search(rb"visibility lookup=\d+ getattr=(\d+)", report)
        if attrs is None or int(attrs[1]) >= 4096:
            raise RuntimeError("generation fast path inactive")


@contextmanager
def publisher_pair(enabled):
    if not enabled:
        yield None, None
        return
    writer, host = socket.socketpair()
    with writer, host:
        writer.settimeout(3)
        yield writer, host


def wick(probe, staging, kernel, mode, output, seed=None, runner=Bench.run,
         cache_probe=False, prime=False, after_shutdown=None, place_reads=False, staged=False,
         auto_invalidate=False, generation=None, race_probe=False, snapshot=False, merge=False, small_reads=False,
         parallel_reads=False, direct_export=None, slots=None):
    delay = runner is bind_delay
    if mode not in MATRIX or (mode == "serve" or delay) != bool(seed):
        raise ValueError("expected pair, nat or serve with a disposable ext4 seed")
    with tempfile.TemporaryDirectory(dir="/private/tmp") as name, \
            tempfile.TemporaryDirectory(dir=staging) as stage, \
            tempfile.TemporaryFile() as log, open(output, "x") as stream:
        root = Path(name)
        project, store = root / "project", root / "store"
        project.mkdir(mode=0o700)
        store.mkdir(mode=0o700)
        policy = "pair" if mode == "pair" else "serve"
        if mode == "pair" and runner is Bench.run:
            policy = f"slots={DENSITY}"
        if slots is not None:
            policy = f"slots={slots}"
        args = [probe, stage, kernel, policy]
        if seed:
            project.chmod(0o777)
            shutil.copyfile(seed, root / "disk")
            export = "project-cache-probe" if cache_probe else "project-rw"
            if direct_export:
                export = direct_export
            elif snapshot:
                hints = snapshot in ("snapshot", "snapshot-many")
                export = "project-snapshot" if hints else "project-snapshot-plain"
                populate_bind(project / "f", prefix=b"first")
                (project / "sub").mkdir()
                (project / "sub" / "input").write_bytes(b"original")
                if snapshot == "snapshot-many":
                    for path, contents in snapshot_files():
                        target = project / path
                        target.parent.mkdir(exist_ok=True)
                        target.write_bytes(contents)
            elif delay:
                export = "project-rw-delay"
            elif parallel_reads:
                export = "project-rw-parallel"
            elif small_reads:
                export = "project-rw-pages"
            elif merge:
                export = "project-rw-merge"
            elif staged:
                export = "project-rw-staged"
            elif generation == "balanced":
                export = "project-ro"
            elif generation:
                export = "project-cache-" + generation
            elif auto_invalidate:
                export = "project-cache-auto"
            elif place_reads:
                export = "project-cache-vector"
            args.extend([f"volumes={root}/disk", f"{export}={project}"])
        args.append(f"store={store}")
        with publisher_pair(generation == "managed") as (writer, host), \
                subprocess.Popen(args, stdin=host, stdout=log, stderr=subprocess.STDOUT) as vm:
            if host is not None:
                host.close()
            try:
                for _ in range(300):
                    text = os.pread(log.fileno(), 65536, 0).decode(errors="replace")
                    if "DOCKER_HOST=unix://" in text:
                        path = text.split("DOCKER_HOST=unix://")[1].splitlines()[0]
                        break
                    if vm.poll() is not None:
                        raise RuntimeError("Wick startup failed")
                    time.sleep(.05)
                else:
                    raise TimeoutError("no socket")
                bench = Bench(mode, path, root, stream)
                bench.vm_pid = vm.pid
                bench.log_fd = log.fileno()
                bench.publisher = writer
                bench.snapshot = snapshot
                bench.cache_probe = cache_probe
                bench.soak = generation == "balanced"
                bench.prime = prime
                if not race_probe and generation in ("loss", "delayed", "unbounded", "stalled"):
                    bench.cli("pull", "-q", "alpine", timeout=300)
                    result = True
                else:
                    result = runner(bench)
                if auto_invalidate and not race_probe:
                    result = check_cached_handles(bench) and result
                    if generation in ("balanced", "balanced-loss"):
                        result = check_bulk(bench, False) and result
                        result = check_bulk(bench, True, allow_delay=bench.soak) and result
                        if bench.soak:
                            result = check_region_expiry(bench) and result
                for ref in store.glob("ref-*"):
                    print(ref.name, ref.read_text().strip(), flush=True)
                vm.terminate()
                if vm.wait(timeout=20):
                    raise RuntimeError("Wick shutdown failed")
                if snapshot:
                    if (store / ".wick-input").exists():
                        raise RuntimeError("snapshot leaked after shutdown")
                    log.seek(0)
                    match = next((m for line in log if (m := re.fullmatch(
                        rb"info: snapshot entries=(\d+) bytes=(\d+) ns=(\d+)\s*", line))), None)
                    expected = (4043, 1073741832 + 4000 * 4096) if snapshot == "snapshot-many" else (3, 1073741832)
                    if match is None or tuple(map(int, match.groups()[:2])) != expected:
                        raise RuntimeError("missing or incomplete snapshot capture")
                    advised = 0
                    if hints:
                        advice = next((m for line in log if (m := re.fullmatch(
                            rb"info: snapshot advised=(\d+)\s*", line))), None)
                        if advice is None or not 1 <= int(advice[1]) <= 2048:
                            raise RuntimeError("invalid snapshot read-ahead count")
                        advised = int(advice[1])
                    if not any(re.fullmatch(
                            rb"info: project cache fills=0 kept=[1-9]\d* changes=0 read_bytes=1073741832\s*",
                            line) for line in log):
                        raise RuntimeError("snapshot cache did not serve repeat reads")
                    ns = int(match[3])
                    bench.emit(name="storage.bind.capture", status="ok", ns=ns,
                               entries=expected[0], size_bytes=expected[1], policy=snapshot, hints=advised,
                               value=ns / 1e6, unit="ms")
                    print("snapshot capture ms", ns / 1e6, flush=True)
                if direct_export:
                    log.seek(0)
                    if any(b"project generation=" in line for line in log):
                        raise RuntimeError("expected direct project")
                if generation:
                    check_generation(log, generation, race_probe)
                if result is False:
                    raise RuntimeError(f"{runner.__module__}.{runner.__name__} failed")
                if after_shutdown:
                    after_shutdown(bench, log, result)
                if cache_probe:
                    record_fill(bench, log)
            finally:
                if vm.poll() is None:
                    vm.kill()
                vm.wait()
                log.seek(0)
                summaries = (b"info: attach bytes=", b"info: prepared base ", b"info: pull ", b"info: tree handoff read ", b"info: fill ", b"info: tree read_run=")
                for line in log:
                    if line.startswith(summaries):
                        print(line.decode().strip())
                log.seek(0, 2)
                tail = os.pread(log.fileno(), 1400, max(0, log.tell()-1400))
                print("\n".join(line.decode(errors="replace") for line in tail.splitlines()
                                if not line.startswith(summaries)))


if __name__ == "__main__":
    if sys.argv[1:2] == ["host-flow"]:
        sys.exit(host_flow(*sys.argv[2:]))
    if sys.argv[1:2] in (["compare"], ["compare-md"]):
        sys.exit(compare(*sys.argv[2:], markdown=sys.argv[1] == "compare-md"))
    _, engine, socket_path, output = sys.argv
    engines = ("kiri", "kiri-pull", "kiri-read", "kiri-cache", "kiri-primed", "kiri-held", "kiri-balanced")
    if engine not in engines or not Path(socket_path).is_socket():
        raise ValueError("expected kiri and explicit Unix socket")
    with tempfile.TemporaryDirectory(dir="/private/tmp") as name, open(output, "x") as stream:
        root = Path(name)
        project = root / "project"
        project.mkdir()
        project.chmod(0o777)
        plugin = shutil.which("docker-buildx")
        if plugin:
            plugins = root / "config" / "cli-plugins"
            plugins.mkdir(parents=True)
            (plugins / "docker-buildx").symlink_to(plugin)
        bench = Bench("kiri", socket_path, root, stream)
        if engine == "kiri-pull":
            if not pull_warm(bench):
                raise RuntimeError("warm pull failed")
        elif engine != "kiri":
            bench.cache_probe = engine != "kiri-read"
            bench.prime = engine in ("kiri-primed", "kiri-held", "kiri-balanced")
            bench.soak = engine == "kiri-balanced"
            result = bind_read(bench)
            if engine in ("kiri-held", "kiri-balanced"):
                result = check_cached_handles(bench) and result
            if bench.soak:
                result = check_bulk(bench, False) and result
                result = check_bulk(bench, True, allow_delay=True) and result
            if not result:
                raise RuntimeError("bind visibility or access check failed")
        else:
            bench.run()

