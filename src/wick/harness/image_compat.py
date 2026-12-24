"""Run Docker Hub ARM64 image checks in a fresh Wick VM and store."""
import subprocess

# First exercise the supplied entrypoint, including stdout and stderr.
CASES = (
    ("nginx:alpine", ("nginx", "-v"), b"nginx/"),
    ("networkstatic/iperf3", ("--version",), b"iperf 3"),
    ("redis:alpine", ("redis-server", "--version"), b"Redis server"),
    ("postgres:alpine", ("postgres", "--version"), b"PostgreSQL"),
    ("node:alpine", ("node", "-p", "process.arch + ':' + (6 * 7)"), b"arm64:42"),
    ("python:slim", ("python3", "-c", "import platform; print(platform.machine(), 6 * 7)"),
     b"aarch64 42"),
)

# Run unprivileged inside each container's private network namespace.
# Only the shell checks override the image entrypoint.
SERVICES = {
    "nginx:alpine": """
        cd /tmp
        echo 'pid /tmp/nginx.pid;
            error_log /tmp/error.log;
            events {}
            http {
                access_log off;
                client_body_temp_path /tmp/body;
                proxy_temp_path /tmp/proxy;
                fastcgi_temp_path /tmp/fastcgi;
                uwsgi_temp_path /tmp/uwsgi;
                scgi_temp_path /tmp/scgi;
                server { listen 127.0.0.1:8080; location / { return 200 wick; } }
            }' > nginx.conf
        nginx -e /tmp/error.log -c /tmp/nginx.conf -g 'daemon off; master_process off;' &
        pid=$!
        for i in $(seq 100); do
            if test "$(wget -qO- http://127.0.0.1:8080/ 2>/dev/null)" = wick; then
                kill -QUIT "$pid"
                wait "$pid"
                echo passed
                exit 0
            fi
            sleep .02
        done
        cat /tmp/error.log >&2
        exit 1
    """,
    "networkstatic/iperf3": """
        iperf3 -s -1 -B 127.0.0.1 >/tmp/server &
        pid=$!
        for i in $(seq 50); do
            if iperf3 -c 127.0.0.1 -n 1M >/tmp/client; then
                wait "$pid"
                grep -q receiver /tmp/client
                echo passed
                exit 0
            fi
            sleep .02
        done
        exit 1
    """,
    "redis:alpine": """
        redis-server --dir /tmp --bind 127.0.0.1 --save '' >/tmp/server &
        pid=$!
        for i in $(seq 100); do
            if redis-cli ping 2>/dev/null | grep -q PONG; then
                redis-cli set key wick | grep -q OK
                test "$(redis-cli get key)" = wick
                redis-cli shutdown nosave
                wait "$pid"
                echo passed
                exit 0
            fi
            sleep .02
        done
        cat /tmp/server >&2
        exit 1
    """,
}


def run(bench, program):
    import image_fixture
    # Check early entropy before registry activity can mask a missing boot seed.
    image_fixture.seed(bench.root / "store", program)
    if bench.cli("run", "--rm", "--network", "none", "wick-test", "image-boot") != b"ready\n":
        raise RuntimeError("guest boot check failed")
    bench.emit(name="image.boot", status="ok")
    passed = True
    for image, command, expected in CASES:
        phase = "pull"
        try:
            bench.cli("pull", "-q", image, timeout=180)
            phase = "run"
            result = subprocess.run(
                ["docker", "run", "--rm", "--network", "none", image, *command],
                env=bench.env, capture_output=True, timeout=60)
            output = result.stdout + result.stderr
            if result.returncode or expected not in output:
                raise RuntimeError((result.returncode, output[-400:]))
            print(image, output[-100:], flush=True)
            if image in SERVICES:
                phase = "loopback"
                data = bench.cli("run", "--rm", "--network", "none", "--entrypoint", "/bin/sh",
                                 image, "-ec", SERVICES[image], timeout=30)
                if data.strip() != b"passed":
                    raise RuntimeError(data[-400:])
                print(image, "loopback passed", flush=True)
            bench.emit(name=image, status="ok", output=output[-400:].decode(errors="replace"),
                       loopback=image in SERVICES)
        except (RuntimeError, subprocess.TimeoutExpired) as error:
            bench.skip(image, (phase, str(error)), "failed")
            passed = False
    return passed
