"""Exercise checkpoints with disposable host state, an ext4 copy and stock Docker."""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time

from architecture_bench import request


def run(probe, staging, image, seed):
    with tempfile.TemporaryDirectory(dir="/private/tmp") as name:
        root = Path(name)
        work, store, state = root / "project", root / "store", root / "state"
        disk = root / "disk.ext4"
        for directory in (work, store, state):
            directory.mkdir(mode=0o700)
        shutil.copyfile(seed, disk)
        (work / "file").write_text("original")
        (work / "obsolete").write_text("remove")
        env = dict(PATH=os.environ["PATH"], HOME=name, DOCKER_CONFIG=str(root / "config"))
        for boot in range(4):
            with tempfile.TemporaryDirectory(dir=staging) as stage:
                args = [probe, stage, image, "pair", f"volumes={disk}",
                        f"workspace-state={state}", f"workspace-rw={work}", f"store={store}"]
                with ThreadPoolExecutor(1) as pool, subprocess.Popen(
                    args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True
                ) as vm:
                    line = ""
                    for line in vm.stdout:
                        if "DOCKER_HOST=" in line:
                            env["DOCKER_HOST"] = line.split("DOCKER_HOST=")[1].strip()
                            break
                    else:
                        raise RuntimeError(("no socket", line))
                    output = pool.submit(vm.stdout.read, 4 * 1024 * 1024)
                    try:
                        exercise(env, work, state, boot, vm)
                        if boot == 1:
                            vm.kill()
                        elif boot != 2:
                            vm.terminate()
                        vm.wait(timeout=30)
                        log = output.result(timeout=10)
                        if boot not in (1, 2) and (vm.returncode or "VM resources released" not in log):
                            raise RuntimeError(log[-2000:])
                    except Exception:
                        vm.kill()
                        print(output.result(timeout=10)[-3000:])
                        raise


def exercise(env, work, state, boot, vm):
    def cli(*args):
        return subprocess.check_output(["docker", *args], env=env, timeout=60)

    def sync(expected=None):
        try:
            result = request(env["DOCKER_HOST"].removeprefix("unix://"),
                             "POST", "/wick/workspace/sync")
        except RuntimeError as exc:
            if not expected or expected not in str(exc) or "409" not in str(exc):
                raise
            print("rejected", expected, flush=True)
            return
        if result.get("archive") and not (state / result["archive"] / "before").is_file():
            raise RuntimeError("missing undo archive")
        if expected or not result.get("synced"):
            raise RuntimeError((result, expected))

    def guest(script):
        cli("run", "-d", "--name", "dev", "-v", f"{work}:/src", "-w", "/src",
            "alpine", "sleep", "120")
        sync("stop services")
        cli("exec", "dev", "sh", "-ec", script)
        cli("stop", "-t", "0", "dev")
        cli("rm", "dev")

    file = work / "file"
    sync()
    print("boot", boot, "checkpointed", flush=True)
    if boot == 0:
        cli("pull", "alpine")
        guest('test "$(cat file)" = original; printf guest >file; rm obsolete; '
              'mkdir nested; printf created >nested/new')
        (work / "outside").write_text("host")
        sync()
        assert file.read_text() == "guest" and not (work / "obsolete").exists()
        assert (work / "nested/new").read_text() == "created"
        assert list(state.glob("undo-*/before"))
        guest('test "$(cat outside)" = host; printf branch >file')
        file.write_text("editor")
        sync("WorkspaceConflict")
        assert file.read_text() == "editor"
        file.unlink()
        sync("WorkspaceConflict")
        file.write_text("guest")
        file.rename(work / "renamed")
        sync("WorkspaceConflict")
        (work / "renamed").rename(file)
        guest('test "$(cat file)" = branch; printf agreed >file')
        file.write_text("agreed")
        sync()
        guest("printf collision >FILE")
        sync("CaseCollision")
        guest('rm FILE; printf different >Case')
        (work / "case").write_text("host")
        sync("CaseCollision")
        (work / "case").unlink()
        sync()
        assert (work / "Case").read_text() == "different"
        print("verified independent merges, edit/edit, delete/edit, rename/edit and case", flush=True)
    elif boot == 1:
        guest('test "$(cat file)" = agreed; printf durable >file')
        print("forcing loss after durable unexported guest edit", flush=True)
    elif boot == 2:
        assert file.read_text() == "durable"
        guest('printf midway >file')
        # Ensure the host has actually published a guest change. Interrupt
        # before the separate large guest tree can be committed and acked.
        for i in range(1024):
            (work / f"entry-{i}").write_bytes(b"x" * 1024)
        with ThreadPoolExecutor(1) as pool:
            job = pool.submit(sync)
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline and not job.done():
                if (state / "pending").is_file() and file.read_text() == "midway":
                    vm.kill()
                    break
                time.sleep(.0005)
            else:
                raise RuntimeError("missed interruption window")
            try:
                job.result(timeout=15)
            except (ConnectionError, OSError):
                pass
            else:
                raise RuntimeError("unexpected acknowledgement")
        assert (state / "pending").is_file()
        print("interrupted after host publication", flush=True)
    else:
        assert file.read_text() == "midway"
        guest('test "$(cat entry-1023 | wc -c)" -eq 1024')
        guest('test "$(cat file)" = midway; rm -r nested')
        sync()
        assert not (work / "nested").exists()
        print("verified recovery and nested removal", flush=True)
