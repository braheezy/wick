"""Probe stock WordPress and MariaDB entrypoints on a disposable managed Wick socket."""
from contextlib import contextmanager
import secrets
import subprocess
import sys
import time


def exercise(socket):
    def docker(*args):
        return subprocess.check_output(["docker", "-H", "unix://" + socket, *args],
                                       text=True, timeout=120).strip()

    @contextmanager
    def running(ready, *args):
        # A restart policy would hide failures during first-run initialization.
        container = docker("run", "-d", *args)
        try:
            for _ in range(120):
                logs = subprocess.check_output(
                    ["docker", "-H", "unix://" + socket, "logs", container],
                    stderr=subprocess.STDOUT, text=True, timeout=10)
                if docker("inspect", "-f", "{{.State.Running}}", container) != "true":
                    raise RuntimeError(logs)
                if ready in logs:
                    break
                time.sleep(0.25)
            else:
                raise RuntimeError(logs)
            yield container
        finally:
            docker("rm", "-f", container)

    def image_owner():
        return docker("run", "--rm", "--user", "33:33", "--entrypoint", "stat",
                      "wordpress:latest", "-c", "%u:%g", "/var/www/html")

    assert image_owner() == "33:33"
    with running("AH00163", "-e", "WORDPRESS_DB_HOST=db", "wordpress:latest") as wp:
        docker("exec", wp, "sh", "-ec", """
            test "$(id -u)" = 65534
            test -f wp-config.php
            test -f index.php
            test "$(stat -c %u /tmp)" = 0
            chmod 0700 wp-content
        """)
        docker("stop", wp)
        docker("start", wp)
        assert docker("exec", wp, "stat", "-c", "%a", "wp-content") == "700"
    assert image_owner() == "33:33"

    volume = "aio-" + secrets.token_hex(6)
    docker("volume", "create", volume)
    try:
        with running("port: 3306", "-v", volume + ":/var/lib/mysql", "-e", "MARIADB_ALLOW_EMPTY_ROOT_PASSWORD=1",
                     "mariadb:11.8") as db:
            result = docker("exec", db, "mariadb", "-uroot", "-N", "-e",
                            "SELECT @@innodb_use_native_aio, @@open_files_limit, @@table_open_cache")
            native, files, cache = map(int, result.split())
            assert native == 1 and files >= 32184 and cache >= 2000, result
            docker("stop", db)
    finally:
        docker("volume", "rm", volume)


if __name__ == "__main__":
    exercise(sys.argv[1])
    print("WordPress first boot, private directory ownership and MariaDB native AIO passed")
