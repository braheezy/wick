"""Managed Mac binds must actually validate cached reads on the shipping kernel."""
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

binary = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    home = Path(tmp)
    env = dict(PATH=os.environ["PATH"], HOME=tmp)
    project = home / "project"
    project.mkdir()
    data = project / "data"
    block = 1024 * 1024
    data.write_bytes(b"A" * block)
    log = home / ".wick/wick-engine.log"

    def run(*args):
        return subprocess.check_output([binary, *args], env=env, cwd=tmp, timeout=120, text=True)

    def read(name, expected):
        output = run("exec", name, "sh", "-ec",
                     "dd if=/mnt/data bs=1M count=1 2>/dev/null | head -c 4")
        assert output == expected, (name, output, expected)

    try:
        run("engine", "start")
        run("pull", "alpine")
        for name, mode in (("reader", "ro"), ("writer", "rw")):
            run("run", "-d", "--name", name, "-v", f"{project}:/mnt:{mode}",
                "alpine", "sleep", "120")
            read(name, "AAAA")
            read(name, "AAAA")
        stamp = data.stat()
        with data.open("r+b") as f:
            f.write(b"BBBB")
        os.utime(data, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
        read("reader", "BBBB")
        run("exec", "writer", "sh", "-ec", "printf CCCC | dd of=/mnt/data conv=notrunc 2>/dev/null")
        read("reader", "CCCC")
        run("rm", "-f", "writer")
        read("reader", "CCCC")
        replacement = project / "new"
        replacement.write_bytes(b"D" * block)
        replacement.replace(data)
        read("reader", "DDDD")
        run("rm", "-f", "reader")

        def launch(source, expected):
            output = run("run", "--rm", "-v", f"{source}:/mnt:ro", "alpine", "sh", "-ec",
                         "dd if=/mnt/data bs=1M count=1 2>/dev/null | head -c 4")
            assert output == expected, (source, output, expected)

        launch(project, "DDDD")
        launch(project, "DDDD")
        data.write_bytes(b"E" * block)
        launch(project, "EEEE")
        other = home / "other"
        other.mkdir()
        (other / "data").write_bytes(b"F" * block)
        launch(other, "FFFF")
    finally:
        run("engine", "stop")
    logs = log.read_text()
    requests = re.findall(r"project validation_requests=(\d+)", logs)
    assert requests and int(requests[-1]) >= 12, logs[-1500:]
    resumes = re.findall(r"managed bind resumes=(\d+)", logs)
    assert resumes and int(resumes[-1]) >= 2, logs[-1500:]
    print("Managed bind validation requests", requests[-1], "resumes", resumes[-1])
