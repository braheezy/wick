"""Generate local Docker and Compose command trees from pinned Cobra snapshots."""

import argparse
import json
from pathlib import Path
import re

from pins import version
from handlers import COMPOSE, DOCKER, REDIRECT, route

HERE = Path(__file__).resolve().parent
REPEATED = {"list", "stringArray", "stringSlice", "filter", "map", "mount",
            "network", "ulimit", "stringToString", "ipSlice", "ipNetSlice",
            "gpu-request", "port", "secret", "config", "external-ca", "pref"}


def ident(name):
    if not re.fullmatch(r"[a-z][a-z0-9 -]*", name):
        raise ValueError(name)
    if "-" in name or " " in name or name in {"export", "error", "test", "inline"}:
        return '@"' + name + '"'
    return name


def spec(name, flag, handled, allow_false):
    fields = [".id = ." + ident(name)]
    kind = flag["type"]
    if kind == "bool":
        if flag["implicit"] != "true":
            raise ValueError(name)
        fields.append(".kind = .boolean")
    elif kind in REPEATED:
        fields.append(".kind = .many")
    elif kind in {"int", "int64"}:
        fields.append(".kind = .signed")
    elif kind.startswith("uint"):
        fields.append(".kind = .unsigned")
    elif kind == "float":
        fields.append(".kind = .real")
    if flag["implicit"] and kind != "bool":
        fields.append(".implicit = " + json.dumps(flag["implicit"]))
    if name in handled:
        fields.append(".handled = true")
    if name in allow_false:
        fields.append(".allow_false = true")
    if flag["short"]:
        if not re.fullmatch("[a-zA-Z]", flag["short"]):
            raise ValueError(name)
        fields.append(f".short = '{flag['short']}'")
    return "        .{ " + ", ".join(fields) + " },"


def tree(compose):
    prefix = "docker compose" if compose else "docker"
    directory = HERE / "compose" if compose else HERE
    data = json.loads((directory / "commands.json").read_text())
    rows = {}
    inherited = {prefix: {}}
    for path, row in sorted(data.items()):
        name = path[len(prefix):].strip() or "global"
        parent, _, leaf = path.rpartition(" ")
        if path != prefix:
            children = rows[parent[len(prefix):].strip() or "global"]["children"]
            for spelling in [leaf, *(row["aliases"] or [])]:
                if children.setdefault(spelling, name) != name:
                    raise ValueError(spelling)
        flags = {**inherited.get(parent, {}), **row["flags"]}
        inherited[path] = {k: v for k, v in flags.items() if v["persistent"]}
        target = name if compose else REDIRECT.get(name, name)
        registration = (COMPOSE if compose else DOCKER).get(target, {})
        handled = set(registration.get("flags", []))
        allow_false = set(registration.get("allow_false", []))
        for key in allow_false:
            if key not in flags or flags[key]["type"] != "bool":
                raise ValueError(f"{path}: --{key} in allow_false must be boolean")
        if handled - flags.keys() or row["disableParsing"]:
            raise ValueError((name, handled - flags.keys()))
        rows[name] = dict(flags=flags, handled=handled, allow_false=allow_false, children={}, target=target,
                          handler=route(name, compose), interspersed=row["interspersed"])
    missing = (COMPOSE.keys() if compose else DOCKER.keys() | REDIRECT.keys()) - rows.keys()
    if missing:
        raise ValueError(missing)
    return directory, rows


def extensions(rows, compose):
    if compose:
        rows["pull"]["flags"]["preview"] = dict(type="bool", short="", implicit="true")
        rows["pull"]["handled"].add("preview")
        rows["pull"]["allow_false"].add("preview")
        for name in ("up", "logs"):
            rows[name]["flags"]["log-filter"] = dict(type="bool", short="", implicit="true")
            rows[name]["handled"].add("log-filter")
            rows[name]["allow_false"].add("log-filter")
        # Wick also accepts the root progress option after these commands.
        for name in ("pull", "up", "start", "stop", "restart", "down", "watch"):
            rows[name]["flags"]["progress"] = rows["global"]["flags"]["progress"]
            rows[name]["handled"].add("progress")
        for key in ("build", "no-build", "force-recreate", "no-deps",
                    "remove-orphans", "scale", "timeout"):
            rows["watch"]["flags"][key] = rows["up"]["flags"][key]
            rows["watch"]["handled"].add(key)
            if key in rows["up"]["allow_false"]:
                rows["watch"]["allow_false"].add(key)
        # Wick-only preview shares startup options without exposing preview flags on up.
        up = rows["up"]
        flags = dict(up["flags"], offline=dict(type="bool", short="", implicit="true"),
                     format=dict(type="string", short="", implicit=""))
        handled = up["handled"] - {"detach", "wait", "watch", "log-filter", "menu",
                                   "abort-on-container-exit", "abort-on-container-failure",
                                   "exit-code-from", "attach", "attach-dependencies", "no-attach",
                                   "no-start", "yes"}
        rows["plan"] = dict(up, target="plan", flags=flags, handled=handled | {"offline", "format"},
                            allow_false=(up["allow_false"] & handled) | {"offline"})
    else:
        rows["run"]["flags"]["secret"] = dict(type="list", short="", implicit="")
        rows["run"]["handled"].add("secret")


def enumeration(label, names):
    return [f"pub const {label} = enum {{", *("    " + ident(k) + "," for k in names), "};"]


def generate(rows, compose):
    source = "docker/compose v" + version("compose") if compose else "docker/cli v" + version("docker")
    names = sorted({key for row in rows.values() for key in row["flags"]})
    lines = [
        f"// Generated by compat/generate.py from {source}. See agents/CLI.md.",
        *([] if compose else enumeration("EngineCommand", sorted({
            row["target"].split()[0] for row in rows.values() if row["handler"] == "engine"
        }))),
        *enumeration("Command", rows),
        *enumeration("Handler", sorted({r["handler"] for r in rows.values()})),
        *enumeration("Flag", names),
        "pub const Kind = enum { boolean, text, many, signed, unsigned, real };",
        "pub const Spec = struct {",
        "    id: Flag,",
        "    kind: Kind = .text,",
        "    handled: bool = false,",
        "    allow_false: bool = false,",
        "    short: u8 = 0,",
        '    implicit: [:0]const u8 = "",',
        "};",
        "pub const Child = struct { name: [:0]const u8, command: Command };",
        "pub const Table = struct {",
        "    handler: Handler,",
        "    target: Command,",
        "    interspersed: bool,",
        "    flags: []const Spec,",
        "    children: []const Child,",
        "};",
        "pub const tables = [_]Table{",
    ]
    for name, row in rows.items():
        lines.extend([
            "    .{",
            f"        .handler = .{ident(row['handler'])},",
            f"        .target = .{ident(row['target'])},",
            f"        .interspersed = {json.dumps(row['interspersed'])},",
        ])
        children = row["children"]
        flags = row["flags"]
        if children:
            lines.append("        .children = &.{")
            for key, child in sorted(children.items()):
                lines.append(f'            .{{ .name = "{key}", .command = .{ident(child)} }},')
            lines.append("        },")
        else:
            lines.append("        .children = &.{},")
        if flags:
            lines.append("        .flags = &.{")
            for key, flag in sorted(flags.items()):
                lines.append("    " + spec(key, flag, row["handled"], row["allow_false"]))
            lines.append("        },")
        else:
            lines.append("        .flags = &.{},")
        lines.append("    },")
    return "\n".join(lines + ["};", ""])


def matrix(rows, compose):
    accepted = total = count = 0
    if not compose:
        print("Help is a frontend concern and excluded from these counts.")
    for name, row in rows.items():
        handled, flags = row["handled"], set(row["flags"])
        status = row["handler"]
        if not compose and "help" in flags:
            # The frontend intercepts help separately, before dispatch.
            flags.remove("help")

        if not compose and status == "build":
            print(f"{name:35} delegated to Buildx")
            continue
        if status != "unsupported":
            accepted += len(handled)
            total += len(flags)
            count += name != "global"
        print(f"{name:35} {status:16} {len(handled):2}/{len(flags):2}")
        if handled:
            print("  handled     ", " ".join(sorted(handled)))
        if flags - handled:
            print("  unsupported ", " ".join(sorted(flags - handled)))
    print(f"Parser handles {accepted}/{total} flag placements in routed scopes "
          f"({count} command paths, excluding globals from the path count).")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--matrix", action="store_true")
    mode.add_argument("--check", action="store_true")
    parser.add_argument("--compose", action="store_true", help="Select Compose matrix")
    args = parser.parse_args()
    for compose in (False, True):
        directory, rows = tree(compose)
        if args.matrix:
            if compose == args.compose:
                matrix(rows, compose)
            continue
        extensions(rows, compose)
        output = directory / "flags.zig"
        result = generate(rows, compose)
        if not args.check:
            output.write_text(result)
        elif output.read_text() != result:
            raise SystemExit(f"{output} drift. Run python3 -B src/wick/compat/generate.py")


if __name__ == "__main__":
    main()
