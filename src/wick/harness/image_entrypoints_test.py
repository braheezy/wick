"""Probe stock image entrypoints on a disposable managed Wick socket."""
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
            test "$(id -u)" = 0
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

    # Named databases dirty pages during bootstrap, exercising the first
    # shutdown checkpoint as well as SysV IPC and the root-to-postgres switch.
    volume = "pg-" + secrets.token_hex(6)
    docker("volume", "create", volume)
    try:
        with running("PostgreSQL init process complete", "-v", volume + ":/var/lib/postgresql",
                     "-e", "POSTGRES_PASSWORD=" + secrets.token_hex(16), "-e", "POSTGRES_DB=demo",
                     "postgres:alpine") as db:
            def query(sql):
                for _ in range(60):
                    if subprocess.call(["docker", "-H", "unix://" + socket, "exec", db,
                                        "pg_isready", "-U", "postgres", "-d", "demo"],
                                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5) == 0:
                        return docker("exec", db, "psql", "-U", "postgres", "-d", "demo", "-Atc", sql)
                    time.sleep(0.2)
                raise RuntimeError("PostgreSQL did not become ready")

            query("create table probe as select 42 as n; checkpoint")
            docker("stop", db)
            docker("start", db)
            assert query("select n from probe") == "42"
            docker("exec", db, "sh", "-ec", "grep -q '^Uid:[[:space:]]*[1-9]' /proc/1/status")
    finally:
        docker("volume", "rm", volume)

    with running("Listen: http://", "gitea/gitea:latest") as git:
        docker("exec", git, "sh", "-ec", "test -p /etc/s6/.s6-svscan/control")
    # An explicit capability drop must keep the same image unprivileged.
    assert docker("run", "--rm", "--cap-drop=ALL", "postgres:alpine", "id", "-u") == "65534"


if __name__ == "__main__":
    exercise(sys.argv[1])
    print("WordPress, MariaDB, PostgreSQL, Gitea and capability drop passed")
