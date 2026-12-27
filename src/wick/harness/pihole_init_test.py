"""Check private bind initialization and FTL in a disposable managed VM."""
import ipaddress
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

    def run(*args):
        result = subprocess.run([binary, *args], cwd=tmp, env=env, timeout=120,
                                capture_output=True, text=True)
        if result.returncode:
            raise RuntimeError((args, result.returncode, result.stderr))
        return result.stdout + result.stderr

    (home / "compose.yaml").write_text("""name: pitrial
services:
  pihole:
    image: pihole/pihole:latest
    container_name: pihole
    volumes: ["/etc/pihole/:/etc/pihole/"]
    cap_add: [NET_ADMIN, SYS_TIME, SYS_NICE]
    environment:
      FTLCONF_webserver_api_password: temporary-test-only
""")
    try:
        run("compose", "up", "-d")
        answer = None
        for _ in range(60):
            logs = run("logs", "pihole")
            if "Unable to set capabilities" in logs:
                break
            try:
                answer = run("exec", "pihole", "dig", "+short", "+time=1", "+tries=1",
                             "@127.0.0.1", "pi.hole")
                ipaddress.IPv4Address(answer.strip())
                break
            except (RuntimeError, ValueError):
                pass
            time.sleep(1)
        else:
            raise RuntimeError("No DNS response from FTL")
        for failure in ("Unable to set capabilities", "crontab: must be suid",
                        "crond: root: Permission denied", "sed: can't create temp file"):
            assert failure not in logs, failure
        print("DNS response", answer.strip())
        status = run("exec", "pihole", "cat", "/proc/1/status")
        fields = dict(line.split(":", 1) for line in status.splitlines() if ":" in line)
        assert fields["NoNewPrivs"].strip() == "1"
        assert fields["Seccomp"].strip() == "2"
        assert "cap_net_admin" in run("exec", "pihole", "getcap", "/usr/bin/pihole-FTL")
    except Exception:
        print(run("logs", "pihole")[-2600:])
        raise
    finally:
        run("engine", "stop")
