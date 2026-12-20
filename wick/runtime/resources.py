"""Wick local resource operations over Docker Engine API v1.52."""

import base64
import http.client
import json
import os
from pathlib import Path
import re
import shutil
import socket
import sys
import tarfile
import tempfile
from urllib.parse import quote, urlencode


class EngineError(Exception):
    def __init__(self, response):
        self.status = response.status
        super().__init__(
            f"{response.status} {response.reason}: {response.read(1024).decode(errors='replace')}"
        )


class Engine(http.client.HTTPConnection):
    def __init__(self, path):
        super().__init__("localhost", timeout=300)
        self.path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self.path)

    def call(self, route, method="GET", body=None, *, headers=None, output=None):
        fields = {"Connection": "close", **(headers or {})}
        if isinstance(body, dict):
            body = json.dumps(body, separators=(",", ":")).encode()
            fields["Content-Type"] = "application/json"
        elif hasattr(body, "fileno"):
            fields["Content-Length"] = str(os.fstat(body.fileno()).st_size - body.tell())
            fields["Content-Type"] = "application/x-tar"
        try:
            self.request(method, "/v1.52/" + route, body, fields)
            response = self.getresponse()
            if response.status >= 300:
                raise EngineError(response)
            if method == "HEAD":
                return json.loads(
                    base64.b64decode(response.getheader("X-Docker-Container-Path-Stat"))
                )
            if output is not None:
                shutil.copyfileobj(response, output)
                return
            data = response.read(16 * 1024**2 + 1)
            if len(data) > 16 * 1024**2:
                raise ValueError("response too large")
            if not data:
                return {}
            try:
                return json.loads(data)
            except json.JSONDecodeError:
                return [json.loads(line) for line in data.splitlines() if line]
        finally:
            self.close()

    def load(self, source):
        result = self.call("images/load?quiet=1", "POST", source)
        for record in result if isinstance(result, list) else [result]:
            if "error" in record:
                raise ValueError(record["error"])


def ident(text):
    if not text or text.startswith("-") or any(c in text for c in "?&#\r\n"):
        raise ValueError("invalid identifier")
    return quote(text, safe="/:@")


def option(args, *names, default=None):
    for i, arg in enumerate(args):
        key, sep, val = arg.partition("=")
        if key in names:
            args.pop(i)
            return val if sep else args.pop(i)
    return default


def flag(args, *names):
    for name in names:
        if name in args:
            args.remove(name)
            return True
    return False


def render(value, template):
    if template in (None, "json", "{{json .}}"):
        print(json.dumps(value, indent=2 if template is None else None))
        return

    def field(match):
        result = value
        for key in match[2].strip(".").split("."):
            if key:
                result = result[key]
        return json.dumps(result) if match[1] or not isinstance(result, str) else result

    if template == "{{len .Containers}}":
        return print(len(value["Containers"] or {}))
    if template == "{{(index .IPAM.Config 0).Subnet}}":
        return print(value["IPAM"]["Config"][0]["Subnet"])
    text = re.sub(r"{{\s*(json\s+)?(\.[\w.]*)\s*}}", field, template)
    if "{{" in text:
        raise ValueError("unsupported format")
    print(text)


def copy(engine, src, dest):
    if (":" in src) == (":" in dest):
        raise ValueError("expected one container path")
    receive = ":" in src
    name, path = (src if receive else dest).split(":", 1)
    route = f"containers/{ident(name)}/archive?path="
    with tempfile.TemporaryFile() as tmp:
        if receive:
            engine.call(route + quote(path), output=tmp)
            tmp.seek(0)
            if dest == "-":
                return shutil.copyfileobj(tmp, sys.stdout.buffer)
            with tarfile.open(fileobj=tmp) as archive:
                target = Path(dest)
                if target.is_dir():
                    archive.extractall(target, filter="data")
                else:
                    with tempfile.TemporaryDirectory(dir=target.parent) as stage:
                        archive.extractall(stage, filter="data")
                        (item,) = Path(stage).iterdir()
                        os.replace(item, target)
        else:
            if src == "-":
                shutil.copyfileobj(sys.stdin.buffer, tmp)
            else:
                try:
                    directory = engine.call(route + quote(path), "HEAD")["mode"] & (1 << 31)
                except EngineError as err:
                    if err.status != 404:
                        raise
                    directory = False
                leaf = Path(src).name
                if not directory:
                    leaf, path = Path(path).name, str(Path(path).parent)
                with tarfile.open(fileobj=tmp, mode="w", format=tarfile.USTAR_FORMAT) as archive:
                    archive.add(src, arcname=leaf)
            tmp.seek(0)
            engine.call(route + quote(path), "PUT", tmp)


def main(engine, args):
    cmd = args.pop(0)
    group = ""
    if cmd in ("container", "volume", "network", "image", "system"):
        group, cmd = cmd, args.pop(0)
    base = group + "s"
    template = option(args, "--format")
    if cmd == "tag":
        src, dst = args
        repo, tag = dst.rsplit(":", 1) if ":" in dst.split("/")[-1] else (dst, "latest")
        engine.call(f"images/{ident(src)}/tag?" + urlencode(dict(repo=repo, tag=tag)), "POST")
    elif cmd == "rmi" or cmd == "rm" and group in ("image", "network", "volume"):
        force = flag(args, "-f", "--force")
        for name in args:
            engine.call(
                f"{base if group else 'images'}/{ident(name)}" + ("?force=1" if force else ""),
                "DELETE",
            )
            print(name)
    elif cmd == "prune":
        both = flag(args, "-af", "-fa")
        all_images = both or flag(args, "-a", "--all")
        if not both and not flag(args, "-f", "--force"):
            raise ValueError("prune requires --force")
        filters = {}
        while args:
            value = option(args, "--filter")
            if not value:
                raise ValueError("unknown prune option")
            key, value = value.split("=", 1)
            filters.setdefault(key, {})[value] = True
        for resource in (
            ["containers", "networks", "images", "build"] if group == "system" else [base]
        ):
            query = dict(filters)
            if resource == "images":
                query["dangling"] = {str(not all_images).lower(): True}
            render(
                engine.call(
                    resource
                    + "/prune?"
                    + urlencode({"filters": json.dumps(query, separators=(",", ":"))}),
                    "POST",
                ),
                template,
            )
    elif cmd == "create" and group in ("volume", "network"):
        driver = option(args, "-d", "--driver", default="bridge" if group == "network" else "local")
        labels = {}
        while (label := option(args, "--label")) is not None:
            k, _, v = label.partition("=")
            labels[k] = v
        (name,) = args
        data = engine.call(base + "/create", "POST", dict(Name=name, Driver=driver, Labels=labels))
        print(data.get("Id", name))
    elif cmd == "ls":
        quiet = flag(args, "-q", "--quiet")
        filters = {}
        while (pair := option(args, "--filter", "-f")) is not None:
            key, value = pair.split("=", 1)
            filters.setdefault(key, {})[value] = True
        if args:
            raise ValueError("unsupported list option")
        route = base if group != "image" else "images/json"
        if filters:
            route += "?" + urlencode({"filters": json.dumps(filters, separators=(",", ":"))})
        rows = engine.call(route)
        if group == "volume":
            rows = rows.get("Volumes") or []
        for row in rows:
            print(row.get("Name", row.get("Id"))) if quiet else render(row, template)
    elif cmd == "df":
        render(engine.call("system/df"), template)
    elif cmd in ("top", "stats", "wait", "diff", "port", "rename"):
        flag(args, "--no-stream")
        name = ident(args.pop(0))
        action = {"diff": "changes", "port": "json", "stats": "stats?stream=false"}.get(cmd, cmd)
        if cmd == "rename":
            action += "?name=" + ident(args.pop(0))
        data = engine.call(
            f"containers/{name}/{action}", "POST" if cmd in ("rename", "wait") else "GET"
        )
        if cmd == "wait":
            print(data["StatusCode"])
        elif cmd == "port":
            for port, bindings in data["NetworkSettings"]["Ports"].items():
                if not args or args[0] in (port, port.split("/")[0]):
                    for binding in bindings or []:
                        print(
                            ("" if args else port + " -> ")
                            + binding["HostIp"]
                            + ":"
                            + binding["HostPort"]
                        )
        else:
            render(data, template)
    elif cmd in ("save", "export"):
        output = option(args, "-o", "--output")
        (name,) = args
        route = (
            "images/get?" + urlencode({"names": name})
            if cmd == "save"
            else f"containers/{ident(name)}/export"
        )
        if output:
            with open(output, "xb") as f:
                engine.call(route, output=f)
        else:
            engine.call(route, output=sys.stdout.buffer)
    elif cmd == "load":
        source = option(args, "-i", "--input")
        if source:
            with open(source, "rb") as f:
                engine.load(f)
        else:
            with tempfile.TemporaryFile() as tmp:
                shutil.copyfileobj(sys.stdin.buffer, tmp)
                tmp.seek(0)
                engine.load(tmp)
    elif cmd == "cp":
        copy(engine, *args)
    elif cmd == "events":
        engine.call("events", output=sys.stdout.buffer)
    elif cmd == "history":
        render(engine.call(f"images/{ident(args[0])}/history"), template)
    else:
        raise ValueError(f"unsupported operation: {group} {cmd}")


if __name__ == "__main__":
    try:
        main(Engine(sys.argv[1]), sys.argv[2:])
    except (EngineError, OSError, ValueError, IndexError, KeyError) as err:
        sys.exit(f"wick: {err}")
