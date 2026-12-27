"""Exercise managed bind storage in a disposable HOME on Apple Silicon."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

binary = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
    home = Path(tmp)
    env = dict(PATH=os.environ["PATH"], HOME=tmp)
    disk = home / ".wick/volumes.ext4"
    image = "busybox:1.37"

    def run(*args, fail=False):
        result = subprocess.run([binary, *args], cwd=tmp, env=env, timeout=120,
                                capture_output=True, text=True)
        if (result.returncode == 0) == fail:
            raise RuntimeError((args, result.returncode, result.stdout, result.stderr))
        return result.stdout

    def usage():
        stats = json.loads(run("system", "df", "--format", "json"))["VolumeDisk"]
        assert 0 < stats["HostAllocated"] < stats["Capacity"]
        print(stats, flush=True)
        return stats["Capacity"]

    def guest(cmd, fail=False):
        return run("run", "--rm", "-v", "/etc/pihole:/data", image, "sh", "-ec", cmd, fail=fail)

    try:
        run("engine", "config", "--volume-disk", "1G", "--memory", "2G")
        run("engine", "start")
        assert usage() < 2**30
        guest("echo persistent > /data/proof")
        run("run", "--rm", "-v", "saved:/data", image, "sh", "-ec", "echo named > /data/proof")
        guest("dd if=/dev/zero of=/data/blob bs=1M count=32 conv=fsync")
        before = disk.stat().st_blocks
        guest("rm /data/blob")
        for _ in range(120):
            after = disk.stat().st_blocks
            if before - after > 16 * 2048:
                break
            time.sleep(.1)
        print("allocated before and after deletion", before * 512, after * 512)
        assert before - after > 16 * 2048
        run("run", "-d", "--name", "witness", "-v", "/etc/pihole:/data", image, "sleep", "120")
        run("engine", "config", "--volume-disk", "32G")
        assert "persistent" in run("exec", "witness", "cat", "/data/proof")
        run("rm", "-f", "witness")
        assert usage() > 30 * 2**30
        run("engine", "config", "--volume-disk", "1G", fail=True)
        run("engine", "restart")
        assert "named" in run("run", "--rm", "-v", "saved:/data", image, "cat", "/data/proof")
        run("volume", "prune", "-a", "-f")
        assert "persistent" in guest("cat /data/proof")
        assert "saved" not in run("volume", "ls")
        run("run", "--rm", "-v", "/etc/pihole:/data:ro", image, "touch", "/data/bad", fail=True)
        guest("ln -s / /data/link")
        run("run", "--rm", "-v", "/etc/pihole/link:/data", image, "true", fail=True)
        strict = "type=bind,src=/opt/missing,dst=/data"
        run("run", "--rm", "--mount", strict, image, "true", fail=True)
        run("run", "--rm", "--mount", strict + ",bind-create-src", image, "true")
        assert "persistent" in run("run", "--rm", "--mount",
                                   "type=bind,src=/etc/pihole/proof,dst=/proof,ro",
                                   image, "cat", "/proof")
        project = home / "compose.yaml"
        project.write_text(f"""name: bindtest
services:
  probe:
    image: {image}
    volumes:
      - /etc/pihole/:/etc/pihole/
      - ./missing/child:/shared
    command: ['sh', '-ec', 'cat /etc/pihole/proof > /shared/copied; sleep 120']
""")
        run("compose", "up", "-d")
        copied = home / "missing/child/copied"
        for _ in range(50):
            if copied.exists() and copied.read_text().strip() == "persistent":
                break
            time.sleep(.1)
        else:
            raise RuntimeError(run("compose", "logs"))
        run("compose", "down", "-v")
        project.write_text(f"""name: bindtest
services:
  probe:
    image: {image}
    volumes:
      - type: bind
        source: ./strict
        target: /data
        bind:
          create_host_path: false
""")
        run("compose", "up", "-d", fail=True)
        assert not (home / "strict").exists()
        assert "persistent" in guest("cat /data/proof")
    except Exception:
        print(run("engine", "logs")[-1800:])
        raise
    finally:
        run("engine", "stop")
