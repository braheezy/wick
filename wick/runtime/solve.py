"""Wick's local build adapter for BuildKit v0.26.2 cmd/buildctl/build.go."""

import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

tools = Path(__file__).resolve().parent
sys.path.insert(0, str(tools))
from resources import Engine, EngineError
from bake import evaluate

root = Path.home() / ".wick"
native = "wick-native"
endpoint = os.getenv("BUILDKIT_HOST", "unix://" + str(root / "buildkit.sock"))
ctl = str(tools / "buildctl") if (tools / "buildctl").is_file() else "buildctl"


def profile(command, preferred, args):
    directory = root / "buildx/instances"
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    current = directory.parent / "selected"
    names = {native} | {p.name for p in directory.iterdir() if p.is_file()}
    old = directory.parent / "current"
    if current.exists():
        active = current.read_text().strip()
    elif old.exists():
        active = json.loads(old.read_text()).get("Name", native)
    else:
        active = native
    if active not in names:
        active = native
    if command in ("create", "use", "rm", "inspect", "ls"):
        parser = argparse.ArgumentParser(allow_abbrev=False)
        parser.add_argument("profile", nargs="?")
        parser.add_argument("--name")
        parser.add_argument("--driver")
        parser.add_argument("--use", action="store_true")
        parser.add_argument("--bootstrap", action="store_true")
        opts = parser.parse_args(args)
        name = opts.name or opts.profile or preferred or active
    else:
        name = preferred or active
    if not re.fullmatch(r"[a-zA-Z0-9][\w.-]*", name):
        raise ValueError("invalid builder name")
    if command == "create":
        if name in names:
            raise ValueError("builder already exists")
        (directory / name).touch(mode=0o600, exist_ok=False)
        if opts.use:
            current.write_text(name)
        print(name)
    elif name not in names:
        raise ValueError("unknown builder " + name)
    elif command == "use":
        current.write_text(name)
    elif command == "rm":
        if name == native:
            raise ValueError("protected builder")
        (directory / name).unlink()
        if name == active:
            current.unlink(missing_ok=True)
    elif command == "ls":
        for key in sorted(names):
            print(key, "*" if key == active else "", "remote", endpoint)
    elif command == "inspect":
        print(f"Name: {name}\nDriver: remote\nEndpoint: {endpoint}", flush=True)
        subprocess.run([ctl, "--addr", endpoint, "debug", "workers"], check=True)
    return name


def parse(args):
    parser = argparse.ArgumentParser(allow_abbrev=False)
    for key in ("load", "push", "print", "no-cache", "pull", "quiet"):
        parser.add_argument("--" + key, action="store_true")
    for key in ("platform", "builder", "metadata-file", "target", "progress", "jobs", "network"):
        parser.add_argument("--" + key)
    for key in (
        "set",
        "secret",
        "cache-from",
        "cache-to",
        "build-arg",
        "label",
        "build-context",
        "ssh",
    ):
        parser.add_argument("--" + key, action="append", default=[])
    parser.add_argument("-f", "--file")
    parser.add_argument("-t", "--tag", action="append")
    parser.add_argument("-o", "--output", action="append")
    parser.add_argument("names", nargs="*")
    return parser.parse_intermixed_args(args)


def spec(value):
    if isinstance(value, str):
        return value
    return ",".join(f"{k}={v}" for k, v in value.items())


def solve(engine, builder, opts, target, stage, linked, export_layout):
    context = Path(target.get("context", ".")).resolve()
    recipe = Path(opts.file or target.get("dockerfile", "Dockerfile"))
    if not recipe.is_absolute():
        recipe = (context if not opts.file else Path.cwd()) / recipe
    if "dockerfile-inline" in target or str(opts.file) == "-":
        recipe = stage / "Dockerfile"
        recipe.write_text(
            target["dockerfile-inline"] if "dockerfile-inline" in target else sys.stdin.read()
        )
    job = [
        ctl,
        "--addr",
        endpoint,
        "build",
        "--frontend",
        "dockerfile.v0",
        "--local",
        "context=" + str(context),
        "--local",
        "dockerfile=" + str(recipe.parent),
        "--opt",
        "filename=" + recipe.name,
        "--metadata-file",
        str(stage / "meta"),
        "--ref-file",
        str(stage / "ref"),
    ]
    if opts.progress:
        job += ["--progress", opts.progress]
    if opts.no_cache or target.get("no-cache"):
        job.append("--no-cache")
    if opts.pull or target.get("pull"):
        job += ["--opt", "image-resolve-mode=pull"]
    for key, v in (
        ("platform", opts.platform or ",".join(target.get("platforms", []))),
        ("target", opts.target or target.get("target")),
        ("force-network-mode", opts.network or target.get("network")),
    ):
        if v:
            job += ["--opt", key + "=" + v]
    for flag, key, extra in (
        ("build-arg", "args", opts.build_arg),
        ("label", "labels", opts.label),
    ):
        for pair in [f"{k}={v}" for k, v in target.get(key, {}).items()] + extra:
            if "=" not in pair:
                pair += "=" + os.environ[pair]
            job += ["--opt", flag + ":" + pair]
    contexts = target.get("contexts", {}) | dict(x.split("=", 1) for x in opts.build_context)
    for key, path in contexts.items():
        if path.startswith("target:"):
            layout = linked[path[7:]]
            digest = json.loads((layout / "index.json").read_text())["manifests"][0]["digest"]
            job += ["--oci-layout", key + "=" + str(layout)]
            path = "oci-layout://" + key + "@" + digest
        if not path.startswith(("docker-image://", "oci-layout://")):
            job += ["--local", key + "=" + path]
            path = "local:" + key
        job += ["--opt", "context:" + key + "=" + path]
    for flag, key, extra in (
        ("--secret", "secret", opts.secret),
        ("--import-cache", "cache-from", opts.cache_from),
        ("--export-cache", "cache-to", opts.cache_to),
        ("--ssh", "ssh", opts.ssh),
    ):
        for value in target.get(key, []) + extra:
            job += [flag, spec(value)]
    names = opts.tag or target.get("tags", [])
    outputs = opts.output or target.get("output", [])
    if opts.push:
        outputs = ["type=registry"]
    if not outputs and (opts.load or builder == native and names):
        outputs = ["type=docker"]
    load = False
    for output in outputs:
        value = spec(output)
        if value == "type=cacheonly":
            continue
        if value.startswith("type=registry"):
            value = value.replace("type=registry", "type=image,push=true", 1)
        if value.startswith(("type=docker", "type=image")) and names:
            value += ',"name=' + ",".join(names) + '"'
        if value.startswith("type=docker") and "dest=" not in value:
            value += ",dest=" + str(stage / "image.tar")
            load = True
        job += ["--output", value]
    if export_layout:
        job += ["--output", "type=oci,tar=false,dest=" + str(stage / "layout")]
    subprocess.run(job, check=True)
    if load:
        with (stage / "image.tar").open("rb") as image:
            engine.load(image)
    meta = json.loads((stage / "meta").read_text()) if (stage / "meta").exists() else {}
    if (stage / "ref").exists():
        meta["buildx.build.ref"] = builder + "/" + (stage / "ref").read_text().strip()
    return meta


def main(host, command, preferred, args):
    build = command in ("build", "bake")
    if build:
        opts = parse(args)
        preferred = opts.builder or preferred
        if command == "bake":
            plan = evaluate(opts.file or "docker-bake.hcl", opts.set, opts.names)
            if opts.print:
                print(json.dumps(plan, indent=2))
                return
            targets = plan["target"]
            opts.file = None
        else:
            (context,) = opts.names
            targets = {"build": {"context": context}}
    with (root / "build.lock").open("a") as lock:
        mode = fcntl.LOCK_EX if command in ("create", "rm", "use") else fcntl.LOCK_SH
        fcntl.flock(lock, mode | fcntl.LOCK_NB)
        builder = profile(command, preferred, args)
        if not build:
            return
        engine = Engine(host.removeprefix("unix://"))
        results = {}
        with tempfile.TemporaryDirectory() as tmp:
            # Build linked targets first. Use a solve-local OCI layout so a
            # registry image with the same tag can never replace a dependency.
            dependencies = {
                name: {v[7:] for v in item.get("contexts", {}).values() if v.startswith("target:")}
                for name, item in targets.items()
            }
            required = set().union(*dependencies.values())
            linked = {}
            while targets:
                ready = [name for name in targets if dependencies[name] <= linked.keys()]
                if not ready:
                    raise ValueError("unresolved Bake context")
                for name in ready:
                    stage = Path(tmp) / str(len(results))
                    stage.mkdir()
                    results[name] = solve(
                        engine, builder, opts, targets.pop(name), stage, linked, name in required
                    )
                    linked[name] = stage / "layout"
        if opts.metadata_file:
            Path(opts.metadata_file).write_text(
                json.dumps(results if command == "bake" else results["build"])
            )


if __name__ == "__main__":
    try:
        main(*sys.argv[1:4], sys.argv[4:])
    except subprocess.CalledProcessError as err:
        sys.exit(err.returncode)
    except (EngineError, ValueError, KeyError, IndexError, OSError) as err:
        sys.exit(f"wick build: {err}")
