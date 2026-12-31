"""Exercise one-off post_start against a disposable managed service pool."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

binary = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(dir="/private/tmp") as home:
    env = dict(HOME=home, PATH=os.environ["PATH"])

    def call(*args, fail=False, data=""):
        result = subprocess.run([binary, *args], cwd=home, env=env, text=True,
                                input=data, capture_output=True, timeout=45)
        assert bool(result.returncode) == fail, (args, result.returncode, result.stdout[-200:], result.stderr)
        return result.stderr if fail else result.stdout.strip()

    project = Path(home) / "compose.yaml"
    image = "busybox:1.37"
    hooks = [
        {"command": ["sh", "-c", 'echo hidden; echo "$$MARK" > first'],
         "working_dir": "/tmp", "environment": {"MARK": "ready"}},
        {"command": ["mv", "/tmp/first", "/tmp/second"]},
    ]
    app = {"image": image, "post_start": hooks, "command": ["sleep", "180"]}
    stack = ("compose", "-p", "trial", "run", "-T")
    try:
        call("engine", "start")
        call("pull", image)
        project.write_text(json.dumps({"services": {"app": app}}))
        cmd = 'read line; until test -f /tmp/second; do sleep .1; done; echo "$line"; cat /tmp/second'
        assert call(*stack, "--rm", "app", "sh", "-c", cmd, data="input\n") == "input\nready"
        # The hook cannot finish until stdin reaches the main process.
        hooks.append({"command": ["sh", "-c", "until test -f /tmp/input; do sleep .1; done; touch /tmp/release"]})
        project.write_text(json.dumps({"services": {"app": app}}))
        cmd = 'read line; echo "$line" > /tmp/input; until test -f /tmp/release; do sleep .1; done; cat /tmp/input'
        assert call(*stack, "--rm", "app", "sh", "-c", cmd, data="connected\n") == "connected"
        hooks.pop()
        project.write_text(json.dumps({"services": {"app": app}}))
        ident = call(*stack, "-d", "--name", "hook-job", "app")
        assert len(ident) == 64 and call("exec", ident, "cat", "/tmp/second") == "ready"
        call("rm", "-f", ident)
        hooks.append({"command": ["sh", "-c", "echo noise; echo diagnostic >&2; exit 23"]})
        project.write_text(json.dumps({"services": {"app": app}}))
        err = call(*stack, "-d", "--name", "failed-hook", "app", fail=True)
        assert "exited with 23" in err and "diagnostic" in err and "noise" not in err, err
        call("rm", "-f", "failed-hook")

        # Reordering a mapping in an override must not rerun a hook.
        once = {"command": ["sh", "-c", "echo once >> runs"], "working_dir": "/tmp"}
        app.update(post_start=[once], group_add=["1234"], security_opt=["no-new-privileges"])
        project.write_text(json.dumps({"services": {"app": app}}))
        overlay = {"post_start": [dict(reversed(list(once.items())))],
                   "group_add": ["1234", "2345"],
                   "security_opt": ["no-new-privileges", "no-new-privileges:true"]}
        (Path(home) / "compose.override.yaml").write_text(json.dumps({"services": {"app": overlay}}))
        ident = call(*stack, "-d", "--name", "merged-hooks", "app")
        assert call("exec", ident, "cat", "/tmp/runs") == "once"
        status = call("exec", ident, "cat", "/proc/1/status")
        fields = dict(line.split(":", 1) for line in status.splitlines() if ":" in line)
        assert fields["NoNewPrivs"].strip() == "1", fields
        assert {"1234", "2345"} <= set(fields["Groups"].split()), fields
        call("rm", "-f", ident)
    finally:
        call("engine", "stop")
