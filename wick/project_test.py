"""Live bind checks use only a disposable host project and Alpine."""
from concurrent.futures import ThreadPoolExecutor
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
        writes(cli, execute, expect, work)
    cli("run", "--rm", "alpine", "sh", "-ec", "test ! -e /workspace && test ! -e /image/src/project")
    if secret.read_bytes() != b"private":
        raise RuntimeError("project escape")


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
