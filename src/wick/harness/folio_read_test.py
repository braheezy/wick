"""Check Linux 7.4 buffered reads on a disposable managed Wick guest."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def main(binary):
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
        home = Path(tmp)
        project = home / "project"
        project.mkdir()
        probe = project / "read-test"
        subprocess.run(["zig", "build-exe", Path(__file__).with_name("folio_read.zig"),
                        "-target", "aarch64-linux", "-OReleaseSafe", "-fstrip",
                        f"-femit-bin={probe}"], check=True, timeout=180)
        # A different pattern on each successive 4 KiB page catches offset errors.
        with (project / "data").open("xb") as f:
            for page in range(512):
                f.write(bytes((i * 73 + page + 31) & 255 for i in range(256)) * 16)

        def run(*args):
            return subprocess.check_output([binary, *args], cwd=home, text=True, timeout=120,
                                           env=dict(PATH=os.environ["PATH"], HOME=tmp))

        try:
            run("engine", "start")
            run("pull", "alpine")
            run("volume", "create", "test-data")
            result = run("run", "--rm", "--network", "none", "-v", f"{project}:/project:ro",
                         "-v", "test-data:/volume", "alpine", "sh", "-ec",
                         "cp /project/read-test /tmp/test; chmod 700 /tmp/test; exec /tmp/test")
            if result.strip() != "folio reads passed":
                raise RuntimeError(result)
            print(result.strip())
        finally:
            run("engine", "stop")
        log = (home / ".wick/wick-engine.log").read_text()
        if "guest powered off" not in log or any(
                msg in log for msg in ("BUG:", "Oops:", "WARNING:", "Kernel panic")):
            raise RuntimeError(log[-2000:])


if __name__ == "__main__":
    main(Path(sys.argv[1]).resolve())
