"""CLI 29.10.2 cli/config, cli/context/store and OCI Distribution v1.1 manifests."""

import base64
import getpass
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from urllib.parse import urlencode, urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parent))
from resources import Engine, EngineError, option, flag, render

root = Path(os.getenv("DOCKER_CONFIG", Path.home() / ".docker"))
file = root / "config.json"
hub = "https://index.docker.io/v1/"
limit = 4 * 1024**2


def read(path):
    with path.open("rb") as f:
        data = f.read(limit + 1)
    if len(data) > limit:
        raise ValueError("configuration too large")
    return json.loads(data)


def write(path, value):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as tmp:
        try:
            json.dump(value, tmp, indent=2)
            tmp.flush()
            os.replace(tmp.name, path)
        finally:
            Path(tmp.name).unlink(missing_ok=True)


def context(config, action, args):
    base = root / "contexts/meta"
    current = os.getenv("DOCKER_CONTEXT") or config.get("currentContext") or "default"
    if action == "show":
        print(current)
        return
    if action in ("ls", "list"):
        print("default", "*" if current == "default" else "")
        for meta in base.glob("*/meta.json"):
            name = read(meta)["Name"]
            print(name, "*" if current == name else "")
        return
    host = option(args, "--docker", default="host=unix:///var/run/docker.sock")
    description = option(args, "--description", default="")
    name = args.pop(0) if args else current
    if args or not re.fullmatch(r"[\w.-]+", name):
        raise ValueError("invalid context")
    meta = base / hashlib.sha256(name.encode()).hexdigest() / "meta.json"
    if action == "create":
        if not host.startswith("host=") or meta.exists() or name == "default":
            raise ValueError("invalid or existing context")
        write(
            meta,
            {
                "Name": name,
                "Metadata": {"Description": description},
                "Endpoints": {"docker": {"Host": host[5:], "SkipTLSVerify": False}},
            },
        )
    elif action == "use":
        if name != "default" and not meta.exists():
            raise ValueError("unknown context")
        config["currentContext"] = name
        write(file, config)
    elif action == "inspect":
        value = (
            read(meta)
            if name != "default"
            else {"Name": name, "Endpoints": {"docker": {"Host": "unix:///var/run/docker.sock"}}}
        )
        return render([value], None)
    elif action == "rm" and name not in ("default", current):
        meta.unlink()
    else:
        raise ValueError("unsupported context action")
    print(name)


def helper(config, server, action, data):
    program = config.get("credHelpers", {}).get(server) or config.get("credsStore")
    if not program:
        return None
    if not re.fullmatch(r"[\w.-]+", program):
        raise ValueError("invalid credential helper")
    result = subprocess.run(
        ["docker-credential-" + program, action],
        input=data.encode(),
        capture_output=True,
        timeout=30,
    )
    if result.returncode:
        if action == "get" and b"credentials not found" in result.stdout:
            return {}
        raise ValueError("credential helper failed")
    return json.loads(result.stdout) if action == "get" else True


def credentials(config, server):
    answer = helper(config, server, "get", server)
    if answer:
        return answer["Username"], answer["Secret"]
    auths = config.get("auths", {})
    for key in [hub, "docker.io", "registry-1.docker.io"] if server == hub else [server]:
        entry = auths.get(key, {}).get("auth")
        if entry:
            user, secret = base64.b64decode(entry, validate=True).decode().split(":", 1)
            return user, secret
    return "", ""


def encoded(user, password):
    return base64.b64encode((user + ":" + password).encode()).decode()


def request(host, path, auth="", method="GET", body=None, media=""):
    if not re.fullmatch(r"[a-zA-Z0-9.-]+(:[0-9]+)?", host):
        raise ValueError("invalid registry")
    conn = (
        http.client.HTTPConnection
        if host.split(":")[0] in ("127.0.0.1", "localhost")
        else http.client.HTTPSConnection
    )
    client = conn(host, timeout=30)
    headers = {
        "Accept": ", ".join(
            (
                "application/vnd.oci.image.index.v1+json",
                "application/vnd.oci.image.manifest.v1+json",
                "application/vnd.docker.distribution.manifest.list.v2+json",
                "application/vnd.docker.distribution.manifest.v2+json",
            )
        )
    }
    if auth:
        headers["Authorization"] = auth
    if media:
        headers["Content-Type"] = media
    try:
        client.request(method, path, body, headers)
        res = client.getresponse()
        data = res.read(limit + 1)
        if len(data) > limit:
            raise ValueError("registry response too large")
        return res.status, res.headers, data
    finally:
        client.close()


def registry(server, path, creds, method="GET", body=None, media=""):
    host = "registry-1.docker.io" if server == hub else server
    auth = "Basic " + encoded(*creds) if creds[0] else ""
    status, headers, data = request(host, path, auth, method, body, media)
    challenge = headers.get("WWW-Authenticate", "")
    if status == 401 and challenge.lower().startswith("bearer "):
        params = dict(re.findall(r'(\w+)="([^"]*)"', challenge))
        realm = urlsplit(params.pop("realm"))
        allowed = {
            host,
            {"registry-1.docker.io": "auth.docker.io", "registry.gitlab.com": "gitlab.com"}.get(
                host, host
            ),
        }
        if realm.scheme != "https" or realm.netloc not in allowed:
            raise ValueError("untrusted authentication endpoint")
        code, _, payload = request(realm.netloc, realm.path + "?" + urlencode(params), auth)
        if code != 200:
            raise ValueError("registry authentication failed")
        token = json.loads(payload)
        bearer = token.get("token") or token["access_token"]
        status, headers, data = request(host, path, "Bearer " + bearer, method, body, media)
    if not 200 <= status < 300:
        raise ValueError(f"registry returned HTTP {status}")
    return data


def login(config, command, args):
    username = option(args, "-u", "--username")
    password = option(args, "-p", "--password")
    stdin = flag(args, "--password-stdin")
    server = args.pop(0) if args else hub
    if server in ("docker.io", "index.docker.io", "registry-1.docker.io"):
        server = hub
    if args or server.startswith("-"):
        raise ValueError("invalid login arguments")
    auths = config.setdefault("auths", {})
    if command == "logout":
        helper(config, server, "erase", server)
        auths.pop(server, None)
    else:
        if stdin:
            password = sys.stdin.readline(8193).rstrip("\r\n")
        username = username or input("Username: ")
        if password is None:
            password = getpass.getpass()
        if not username or ":" in username or not password or len(password) > 8192:
            raise ValueError("invalid credentials")
        registry(server, "/v2/", (username, password))
        record = {"ServerURL": server, "Username": username, "Secret": password}
        if helper(config, server, "store", json.dumps(record)):
            auths[server] = {}
        else:
            print("Credentials stored unencrypted in", file, file=sys.stderr)
            auths[server] = {"auth": encoded(username, password)}
    write(file, config)
    print("Login Succeeded" if command == "login" else "Credentials removed")


def split(image):
    if "@" in image:
        return image.rsplit("@", 1)
    if ":" in image.split("/")[-1]:
        return image.rsplit(":", 1)
    return image, "latest"


def reference(image):
    repo, tag = split(image)
    first, sep, tail = repo.partition("/")
    if sep and ("." in first or ":" in first or first == "localhost"):
        server, repo = first, tail
    else:
        server = hub
    if server in (hub, "docker.io"):
        server = hub
        if "/" not in repo:
            repo = "library/" + repo
    return server, "/v2/" + repo + "/", tag


def images(config, action, args):
    raw = flag(args, "--raw")
    dry = flag(args, "--dry-run")
    template = option(args, "--format")
    tags = []
    while tag := option(args, "-t", "--tag"):
        tags.append(tag)
    annotations = {}
    while pair := option(args, "--annotation"):
        key, val = pair.removeprefix("index:").split("=", 1)
        annotations[key] = val
    descriptors = []
    for image in args:
        server, base, ref = reference(image)
        creds = credentials(config, server)
        data = registry(server, base + "manifests/" + ref, creds)
        manifest = json.loads(data)
        if action == "inspect":
            if raw:
                sys.stdout.buffer.write(data)
            elif template:
                render({"Manifest": manifest}, template)
            else:
                print(image, "sha256:" + hashlib.sha256(data).hexdigest())
                for entry in manifest.get("manifests", []):
                    platform = entry.get("platform", {})
                    print(
                        platform.get("os", "unknown")
                        + "/"
                        + platform.get("architecture", "unknown")
                    )
            return
        if "manifests" in manifest:
            descriptors.extend(manifest["manifests"])
        else:
            config_data = json.loads(
                registry(server, base + "blobs/" + manifest["config"]["digest"], creds)
            )
            descriptors.append(
                {
                    "digest": "sha256:" + hashlib.sha256(data).hexdigest(),
                    "mediaType": manifest["mediaType"],
                    "size": len(data),
                    "platform": {
                        k: config_data[k]
                        for k in ("os", "architecture", "variant")
                        if k in config_data
                    },
                }
            )
    if not descriptors or action != "create" or not (tags or dry):
        raise ValueError("expected index sources and tags")
    media = "application/vnd.oci.image.index.v1+json"
    payload = json.dumps(
        {
            "schemaVersion": 2,
            "mediaType": media,
            "manifests": descriptors,
            "annotations": annotations,
        }
    ).encode()
    if dry:
        return print(payload.decode())
    for tag in tags:
        server, base, ref = reference(tag)
        registry(
            server, base + "manifests/" + ref, credentials(config, server), "PUT", payload, media
        )


def main(path, command, args):
    config = read(file) if file.exists() else {}
    if command == "context":
        return context(config, args.pop(0) if args else "ls", args)
    if command == "imagetools":
        return images(config, args.pop(0), args)
    if command == "pull":
        name, tag = split(args[0])
        server = "registry.gitlab.com" if name.startswith("registry.gitlab.com/") else hub
        username, password = credentials(config, server)
        header = json.dumps(
            dict(username=username, password=password, serveraddress=server)
        ).encode()
        Engine(path).call(
            "images/create?" + urlencode(dict(fromImage=name, tag=tag)),
            "POST",
            headers={"X-Registry-Auth": base64.urlsafe_b64encode(header).decode()},
        )
        return
    if command not in ("login", "logout"):
        raise ValueError("unknown registry operation")
    login(config, command, args)


if __name__ == "__main__":
    try:
        main(sys.argv[1], sys.argv[2], sys.argv[3:])
    except (EngineError, ValueError, OSError, KeyError, IndexError) as err:
        sys.exit(f"wick: {err}")
