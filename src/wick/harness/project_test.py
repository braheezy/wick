"""Live bind checks use only a disposable host project and Alpine."""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import os
import statistics
import time
import subprocess


def run(docker, env, work, writable, tools=None, mirror=None):
    def cli(*args, ok=True):
        result = subprocess.run([docker, *args], env=env, capture_output=True, timeout=30)
        if (result.returncode == 0) != ok:
            raise RuntimeError(result)
        return result.stdout

    def execute(*args, ok=True):
        return cli("exec", "dev", *args, ok=ok)

    def expect(args, data):
        output = execute(*args)
        if output != data:
            raise RuntimeError((args, output, data))

    if tools:
        import project_dev
        if mirror:
            import workspace_test
            return workspace_test.run(cli, execute, env["DOCKER_HOST"], work, tools, mirror)
        return project_dev.run(cli, execute, work, tools)

    secret = work.parent / "outside"
    secret.write_bytes(b"private")
    source = work / "source"
    source.write_bytes(b"before")
    cli("run", "--rm", "-v", f"{work.parent}:/workspace:ro", "alpine", "true", ok=False)
    if not writable:
        cli("run", "--rm", "-v", f"{work}:/workspace", "alpine", "true", ok=False)
    suffix = "" if writable else ":ro"
    listing = cli("run", "--rm", "-v", f"{work}:/workspace{suffix}", "-w", "/workspace",
                  "alpine", "ls")
    if listing != b"source\n":
        raise RuntimeError(("incorrect listing", listing))
    binding = f"type=bind,source={work},target=/workspace,readonly"
    cli("run", "-d", "--name", "dev", "--mount", binding, "-w", "/workspace",
        "alpine", "sleep", "90")
    fmt = "{{with index .Mounts 0}}{{.Type}} {{.Source}} {{.Destination}} {{.RW}}{{end}}"
    if cli("inspect", "-f", fmt, "dev") != f"bind {work} /workspace false\n".encode():
        raise RuntimeError("wrong inspected mount")
    expect(["pwd"], b"/workspace\n")
    expect(["cat", "source"], b"before")
    stamp = source.stat()
    source.write_bytes(b"edited")
    os.utime(source, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
    expect(["cat", "source"], b"edited")
    # Read across 512 KiB request boundaries and an unaligned EOF. Keep
    # size and mtime identical while changing bytes on both sides of a split.
    large = work / "large"
    data = bytearray(bytes(range(251)) * 5000)
    for change in (False, True):
        if change:
            data[524287:524289] = b"XY"
        large.write_bytes(data)
        os.utime(large, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
        digest = hashlib.sha256(data).hexdigest()
        expect(["sh", "-ec", "dd if=large bs=1M 2>/dev/null | sha256sum"],
               f"{digest}  -\n".encode())
    large.unlink()
    tmp = work / "swap"
    tmp.write_bytes(b"atomic")
    tmp.replace(source)
    expect(["cat", "source"], b"atomic")
    source.rename(tmp)
    execute("cat", "source", ok=False)
    expect(["cat", "swap"], b"atomic")
    tmp.unlink()
    execute("cat", "swap", ok=False)
    source.write_bytes(b"host")
    (work / "link").symlink_to("../outside")
    (work / "parent").symlink_to("..")
    os.link(secret, work / "hard")
    for path in ("link", "parent/outside", "hard", "../launch"):
        execute("cat", path, ok=False)
    execute("sh", "-c", "echo bad >source", ok=False)
    execute("touch", "new", ok=False)
    expect(["cat", "source"], b"host")
    cli("stop", "-t", "0", "dev")
    cli("rm", "dev")
    print("verified live read-only project", flush=True)
    if writable:
        # Remounting the image must leave the separately granted project writable.
        cli("run", "--rm", "--read-only", "-v", f"{work}:/workspace", "alpine",
            "sh", "-ec", "if touch /tmp/probe 2>/dev/null; then exit 1; fi; "
            "printf allowed >/workspace/readonly-check")
        if (work / "readonly-check").read_bytes() != b"allowed":
            raise RuntimeError("read-only root altered project access")
        scratch(cli, execute, expect, work)
        writes(cli, execute, expect, work)
    cli("run", "--rm", "alpine", "sh", "-ec", "test ! -e /workspace && test ! -e /image/src/project")
    # Regrant the same name after an unbound launch. The new read-only
    # namespace must see the replacement and cannot inherit a writer.
    tmp.write_bytes(b"fresh\n")
    tmp.replace(source)
    for _ in range(2):
        data = cli("run", "--rm", "-v", f"{work}:/workspace:ro", "alpine", "sh", "-ec",
                   "test ! -e /image/src && test ! -w /workspace/source && cat /workspace/source")
        if data != b"fresh\n":
            raise RuntimeError("stale read-only grant")
    if secret.read_bytes() != b"private":
        raise RuntimeError("project escape")


def scratch(cli, execute, expect, work):
    options = ("--read-only", "--tmpfs", "/tmp")
    cli("run", "--rm", *options, "-v", f"{work}:/tmp/nested", "alpine", "true", ok=False)
    cli("run", "--rm", "--tmpfs", "/tmp:exec", "alpine", "true", ok=False)
    cli("run", "-d", "--name", "dev", *options, "-v", f"{work}:/workspace:ro",
        "alpine", "sleep", "60")
    fmt = '{{.HostConfig.ReadonlyRootfs}} {{json .HostConfig.Tmpfs}}'
    if cli("inspect", "-f", fmt, "dev") != b'true {"/tmp":""}\n':
        raise RuntimeError("missing private tmpfs")
    execute("sh", "-ec", "echo scratch >/tmp/test")
    expect(["cat", "/tmp/test"], b"scratch\n")
    execute("touch", "/workspace/denied", ok=False)
    cli("stop", "-t", "0", "dev")
    cli("rm", "dev")
    cli("run", "--rm", *options, "alpine", "sh", "-ec", "test ! -e /tmp/test && touch /tmp/test")
    print("verified read-only root and private tmpfs", flush=True)


def writes(cli, execute, expect, work):
    cli("run", "-d", "--name", "dev", "-v", f"{work}:/workspace",
        "-w", "/workspace", "alpine", "sleep", "120")
    for path in ("link", "hard", "parent/outside"):
        execute("sh", "-c", f"printf bad >{path}", ok=False)
    source = work / "source"
    execute("sh", "-c", "printf go >source")
    if source.read_bytes() != b"go":
        raise RuntimeError("truncate")
    execute("sh", "-c", "printf ok >source")
    if source.read_bytes() != b"ok":
        raise RuntimeError("same-size edit")
    nested = work / "nested"
    nested.mkdir()
    execute("sh", "-c", "printf hello >nested/new")
    if (nested / "new").read_bytes() != b"hello":
        raise RuntimeError("create")
    with source.open("rb") as old:
        execute("mv", "nested/new", "source")
        if old.read() != b"ok" or source.read_bytes() != b"hello":
            raise RuntimeError("atomic replacement")
    execute("mv", "source", "nested/moved")
    if source.exists() or (nested / "moved").read_bytes() != b"hello":
        raise RuntimeError("rename")
    execute("rm", "nested/moved")
    if (nested / "moved").exists():
        raise RuntimeError("unlink")
    execute("sh", "-c", "dd if=/bin/busybox of=page bs=4096 count=3 conv=fsync && "
            "head -c 12288 /bin/busybox | cmp - page")
    if (work / "page").stat().st_size != 12288:
        raise RuntimeError("short write")
    concurrent_replace(execute, work)
    incremental(execute, work)
    cli("stop", "-t", "0", "dev")
    cli("rm", "dev")
    print("verified live writable project", flush=True)


def concurrent_replace(execute, work):
    path = work / "live"
    path.write_bytes(b"old")
    script = """
        exec 3<live
        echo ready >ready
        for i in $(seq 1 500); do
            if test -f done; then
                cat <&3
                cat live
                exit
            fi
            sleep 0.01
        done
        exit 1
    """
    with ThreadPoolExecutor(max_workers=1) as pool:
        guest = pool.submit(execute, "sh", "-ec", script)
        for _ in range(500):
            if (work / "ready").exists():
                break
            time.sleep(0.01)
        else:
            raise RuntimeError("guest did not open live")
        swap = work / "swap"
        swap.write_bytes(b"new")
        swap.replace(path)
        (work / "done").touch()
        if guest.result() != b"oldnew":
            raise RuntimeError("open descriptor changed across host replacement")


def incremental(execute, work):
    # Compare identical exec calls in one warm VM. Keep outputs guest-local.
    inputs = work / "inputs"
    inputs.mkdir()
    files = {f"s{i:02}": f"v{i:03}" for i in range(64)}
    for name, data in files.items():
        (inputs / name).write_text(data + "\n")
    execute("sh", "-ec", "cp -R inputs /tmp/local; mkdir /tmp/a /tmp/b")
    script = """
        cd "$1"
        n=0
        for file in s*; do
            read -r data <"$file"
            if test -f "$2/$file" && read -r cached <"$2/$file" && test "$cached" = "$data"; then
                continue
            fi
            echo "$data" >"$2/$file"
            echo "$data" | tr a-z A-Z >"$2/$file.out"
            n=$((n+1))
        done
        echo "$n"
        cat "$2"/*.out
    """
    targets = [("inputs", "/tmp/a"), ("/tmp/local", "/tmp/b")]
    samples = {name: [] for name, _ in targets}
    for turn in range(21):
        if turn:
            files["s05"] = value = f"x{turn:03}"
            (inputs / "s05").write_text(value + "\n")
            execute("sh", "-ec", f"echo {value} >/tmp/local/s05")
        clean = "".join(v.upper() + "\n" for v in files.values())
        expected = (("1\n" if turn else "64\n") + clean).encode()
        for name, output in targets:
            start = time.monotonic_ns()
            result = execute("sh", "-ec", script, "build", name, output)
            elapsed = (time.monotonic_ns() - start) / 1e6
            if result != expected:
                raise RuntimeError(("incremental mismatch", name, turn, result))
            if turn:
                samples[name].append(round(elapsed, 2))
        targets.reverse()
    for name, values in samples.items():
        print("incremental exec ms", name, "median", round(statistics.median(values), 2),
              "p95", sorted(values)[18], "samples", values, flush=True)


def native(docker, env, work, pair):
    """Stock CLI only. The runtime owns both discovery and publication."""
    def cli(*args, ok=True):
        result = subprocess.run([docker, *args], env=env, capture_output=True, timeout=30)
        if (result.returncode == 0) != ok:
            raise RuntimeError(result)
        return result.stdout

    def check(script, expected=b""):
        result = cli("exec", "dev", "sh", "-ec", script)
        if result != expected:
            raise RuntimeError((script, result, expected))

    if pair:
        cli("run", "-d", "--name", "peer", "alpine", "sleep", "120")
    cli("run", "-d", "-v", f"{work}:/work", "alpine", "true", ok=False)
    path = work / "src"
    path.mkdir()
    leaf = path / "input"
    leaf.write_bytes(b"hello")
    cli("run", "-d", "--name", "dev", "-v", f"{work}:/work:ro",
        "-w", "/work", "alpine", "sleep", "120")
    check("cat src/input", b"hello")
    check("stat -f -c %T .", b"tmpfs\n")
    cli("exec", "dev", "touch", "denied", ok=False)
    stamp = leaf.stat()
    leaf.write_bytes(b"other")
    os.utime(leaf, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
    check("cat src/input", b"other")
    temp = work / "temp"
    temp.write_bytes(b"third")
    temp.replace(leaf)
    check("cat src/input", b"third")
    path.rename(work / "new")
    check("test ! -e src; cat new/input", b"third")
    (work / "new/input").unlink()
    (work / "new").rmdir()
    check("test ! -e new")
    (work / "new").write_bytes(b"file")
    check("cat new", b"file")
    (work / "new").unlink()
    (work / "new").mkdir()
    check("test -d new")
    (work / "new").rmdir()
    (work / "new").write_bytes(b"again")
    check("cat new", b"again")
    link = work / "link"
    link.symlink_to("../private")
    cli("exec", "dev", "true", ok=False)
    link.unlink()
    check("test ! -e link")
    external = work.parent / "another-name"
    os.link(work / "new", external)
    cli("exec", "dev", "true", ok=False)
    external.unlink()
    check("cat new", b"again")
    if pair:
        concurrent_refresh(env["DOCKER_HOST"], work)
        cli("stop", "-t", "0", "peer")
        cli("rm", "peer")
    cli("stop", "-t", "0", "dev")
    cli("rm", "dev")
    print("verified native replica, edits, rename, deletion, rejection and recovery", flush=True)


def concurrent_refresh(host, work):
    """Verify a sibling exec completes while a large replica update is outstanding."""
    import threading
    from architecture_bench import request
    socket = host.removeprefix("unix://")

    def prepare(name, command):
        result = request(socket, "POST", f"/containers/{name}/exec",
                         dict(Cmd=command, AttachStdout=True, AttachStderr=True))
        return "/exec/" + result["Id"]

    def start(key, sent=None):
        request(socket, "POST", key + "/start", dict(Detach=False, Tty=False), True, sent)
        return time.monotonic_ns()

    block = bytes(4 * 1024 * 1024)
    for i in range(3):
        (work / f"block{i}").write_bytes(block)
    refresh = prepare("dev", ["sh", "-ec", 'test "$(wc -c <block2)" -eq 4194304'])
    sibling = prepare("peer", ["true"])
    sent = threading.Event()
    with ThreadPoolExecutor(1) as pool:
        pending = pool.submit(start, refresh, sent)
        if not sent.wait(5):
            raise TimeoutError("missing workspace exec request")
        time.sleep(0.002)
        begin = time.monotonic_ns()
        end = start(sibling)
        done = pending.result(timeout=15)
    for key in (refresh, sibling):
        status = request(socket, "GET", key + "/json")
        if status["Running"] or status["ExitCode"]:
            raise RuntimeError(status)
    if end >= done:
        raise RuntimeError("no sibling progress during replica refresh")
    print("sibling exec ms", (end-begin)/1e6, "remaining refresh ms", (done-end)/1e6, flush=True)
