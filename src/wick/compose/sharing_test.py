"""Test managed Compose directory sharing in an isolated home and guest."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def exercise(wick, root):
    env = dict(HOME=str(root), PATH=os.environ["PATH"], TERM="dumb")
    state = root / ".wick"
    first, second = root / "first project", root / "second"
    for directory in (first, second):
        directory.mkdir()
        (directory / "id").write_text(directory.name)

    def run(*args, cwd=first, failure=None):
        result = subprocess.run([wick, *args], env=env, cwd=cwd, text=True,
                                capture_output=True, timeout=120)
        if failure:
            assert result.returncode and failure in result.stderr, (args, result)
            assert "Mac path " in result.stderr, result.stderr
            service = "worker" if cwd == second else "web"
            assert f"services.{service}.volumes[0]" in result.stderr, result.stderr
        elif result.returncode:
            raise AssertionError((args, result.stderr))
        return result.stdout.strip()

    def project(directory, bind):
        (directory / "compose.yaml").write_text(f"""services:
  {"worker" if directory == second else "web"}:
    image: alpine
    {"network_mode: none" if directory == second else ""}
    command: sleep 300
    volumes: ['{bind}']
""")

    def up(directory, **kwargs):
        run("compose", "up", "-d", cwd=directory, **kwargs)

    def read(directory):
        service = "worker" if directory == second else "web"
        return run("compose", "exec", "-T", service, "cat", "/app/id", cwd=directory)

    def down(directory):
        run("compose", "down", "-t", "0", cwd=directory)

    project(first, ".:/app:ro")
    project(second, ".:/app")
    run("engine", "start")
    try:
        pid = (state / "wick-engine.pid").read_text()
        run("pull", "alpine")
        run("compose", "--dry-run", "up", "-d")
        up(first)
        assert read(first) == first.name
        run("compose", "exec", "-T", "web", "sh", "-c", "! touch /app/no")
        assert not (first / "no").exists()
        (first / "id").write_text("edited")
        up(first)
        assert read(first) == "edited"
        up(second)
        assert read(second) == second.name
        alias = Path("/tmp") / second.relative_to("/private/tmp")
        # Exercise Docker's API directly with several simultaneous sources.
        result = subprocess.check_output([
            "docker", "--host", f"unix://{state}/docker.sock", "run", "--rm",
            "--network", "none", "-v", f"{first}:/one:ro",
            "-v", f"{second}:/two", "-v", f"{alias}/id:/name:ro",
            "alpine", "sh", "-ec", "cat /one/id /two/id /name; touch /two/docker",
        ], env=env, text=True, timeout=45)
        assert result == "editedsecondsecond", result
        assert (second / "docker").is_file()
        run("compose", "exec", "-T", "worker", "touch", "/app/created", cwd=second)
        assert (second / "created").exists()
        assert read(first) == "edited"
        run("compose", "exec", "-T", "web", "sh", "-c", "! touch /app/no")
        run("compose", "stop", "-t", "0")
        assert read(second) == second.name
        up(first)
        assert read(first) == "edited"
        down(first)
        assert read(second) == second.name
        project(first, "../second:/app:ro")
        up(first)
        assert read(first) == second.name
        down(first)
        project(first, "../second/id:/app/id:ro")
        up(first)
        assert read(first) == second.name
        down(first)
        down(second)
        project(first, "/etc:/app")
        up(first, failure="cannot share this Mac path")
        project(first, "./missing:/app")
        up(first, failure="cannot open this Mac path")
        assert not (first / "missing").exists()
        (first / "link").symlink_to(second)
        project(first, "./link:/app")
        up(first, failure="cannot open this Mac path")
        project(root, ".:/app")
        up(root, failure="cannot mount Wick")
        assert (state / "wick-engine.pid").read_text() == pid
        run("engine", "restart", "--project-ro", str(first))
        project(first, ".:/app")
        up(first, failure="read-only Mac directory")
        up(second, failure="cannot access the Mac bind mount")
    except Exception:
        print((state / "wick-engine.log").read_text(errors="replace")[-1200:])
        raise
    finally:
        run("engine", "stop")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp") as directory:
        exercise(Path(sys.argv[1]).resolve(), Path(directory))
    print("Managed directory sharing checks passed")
