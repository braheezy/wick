"""Combine pinned inventories, reviewed policy, and recorded comparison evidence."""
import hashlib
import json
from pathlib import Path

import engine_snapshot
from pins import PINS, version
from generate import tree
import policy
from verify import BASELINE, COMPARE

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]


def checked_snapshot(path, key):
    raw = path.read_bytes()
    if hashlib.sha256(raw).hexdigest() != PINS[key]["snapshot"]:
        raise ValueError(f"{key} snapshot drift")
    return json.loads(raw)


def cli(compose):
    directory, rows = tree(compose)
    checked_snapshot(directory / "commands.json", "compose" if compose else "docker")
    commands = {}
    for path, row in rows.items():
        flags = set(row["flags"])
        if not compose:
            flags.discard("help")
        delegated = row["handler"] == "build" and not compose
        commands[path] = dict(handler=row["handler"], target=row["target"],
                              accepted=sorted(row["handled"]),
                              unsupported=[] if delegated else sorted(flags - row["handled"]),
                              delegated=sorted(flags) if delegated else [])
        item = commands[path]
        if not compose and path.split()[0] in policy.SWARM_GROUPS:
            if item["handler"] != "unsupported":
                raise ValueError(f"Review Swarm command: {path}")
            item["scope"] = "excluded"
        limits = policy.COMPOSE_FLAG_LIMITS.get(path, {}) if compose else {}
        if limits:
            if not limits.keys() <= set(item["accepted"]):
                raise ValueError(f"Review limited flags: {path}")
            item["flag_limits"] = limits
        excluded = flags & (policy.EXCLUDED_COMPOSE_FLAGS if compose else policy.EXCLUDED_FLAGS)
        if excluded:
            if not excluded.issubset(item["unsupported"]):
                raise ValueError(f"Review excluded flags: {path}")
            item["excluded_flags"] = sorted(excluded)
    return dict(version=version("compose" if compose else "docker"), commands=commands,
                snapshot=str(directory.relative_to(ROOT) / "commands.json"))


def classify(keys, groups):
    result = {}
    for status, names in groups.items():
        for name in names.split():
            if name in result or name not in keys:
                raise ValueError(f"Duplicate or obsolete classification: {name}")
            result[name] = status
    missing = set(keys) - result.keys()
    if missing:
        raise ValueError(f"Classify new fields: {sorted(missing)}")
    return result


def fields(node, path=""):
    """Schema-local paths preserve alternatives and references without expanding cycles."""
    if isinstance(node, list):
        for index, child in enumerate(node):
            yield from fields(child, f"{path}/{index}")
    elif isinstance(node, dict):
        for key, child in node.items():
            pointer = path + "/" + key.replace("~", "~0").replace("/", "~1")
            if key in ("properties", "patternProperties"):
                for name, value in child.items():
                    field = pointer + "/" + name.replace("~", "~0").replace("/", "~1")
                    spec = {k: value[k] for k in ("type", "enum", "$ref", "format") if k in value}
                    yield field, dict(status="unclassified", **spec)
            yield from fields(child, pointer)


def nested_fields(inventory):
    reviewed = {prefix + "." + key for prefix, keys in policy.NESTED.items() for key in keys.split()}
    result = {}
    for path, row in inventory.items():
        parts = path.split("/")
        if parts[-2] != "properties" or row["status"] != "unclassified":
            continue
        # Keep definition names and literal property names, skipping schema plumbing.
        name = ".".join(key for kind, key in zip(parts, parts[1:]) if kind in ("$defs", "properties"))
        if name in result:
            raise ValueError(f"Ambiguous Compose field: {path}")
        if name.startswith(policy.EXCLUDED_NESTED):
            row["status"] = "excluded"
        elif name in reviewed:
            row["status"] = "partial"
        result[name] = row["status"]
    if reviewed - result.keys():
        raise ValueError(f"Obsolete nested keys: {sorted(reviewed - result.keys())}")
    return result


def compose_model(evidence):
    raw = (HERE.parent / "compose/compose-spec.json").read_bytes()
    if hashlib.sha256(raw).hexdigest() != PINS["schema"]["sha256"]:
        raise ValueError("Compose schema digest mismatch")
    schema = json.loads(raw)
    service = schema["$defs"]["service"]
    keys = set(service["properties"])
    for part in service["allOf"]:
        keys.update(schema["$defs"][part["$ref"].split("/")[-1]]["properties"])
    services = classify(keys, policy.SERVICE)
    if not policy.LIMITS.keys() <= keys:
        raise ValueError("Unknown service limitation")
    project = classify(schema["properties"], policy.PROJECT)
    inventory = dict(fields(schema))
    for path, row in inventory.items():
        name = path.split("/")[-1]
        if path == "/properties/" + name:
            row["status"] = project[name]
        elif path in (f"/$defs/{base}/properties/{name}" for base in ("service", "container_spec", "workload_spec")):
            row["status"] = services[name]
    nested = nested_fields(inventory)
    for name, fixture in evidence["projects"].items():
        for field in fixture["fields"]:
            if services.get(field) != "partial":
                raise ValueError(f"Review {field} in {name}")
    return dict(revision=version("schema"), nested=nested, project=project,
                service=services, limitations=policy.LIMITS, fields=inventory)


def create_fields(definitions):
    result = {}
    for name, policy_groups in policy.CREATE.items():
        definition = definitions[name]
        keys = set(definition.get("properties", {}))
        for part in definition.get("allOf", []):
            if "$ref" in part:
                part = definitions[part["$ref"].split("/")[-1]]
            keys.update(part["properties"])
        reviewed = set(" ".join(policy_groups.values()).split())
        result[name] = classify(keys, {**policy_groups, "unclassified": " ".join(sorted(keys - reviewed))})
    return result


def engine():
    spec = checked_snapshot(engine_snapshot.SNAPSHOT, "engine")
    if spec["sha256"] != engine_snapshot.SHA256 or spec["source"] != engine_snapshot.SOURCE:
        raise ValueError("Engine provenance mismatch")
    operations = spec["operations"]
    for source, names in policy.HANDLERS.items():
        if not (HERE.parent / source).is_file():
            raise ValueError(source)
        for name in names.split():
            if "status" in operations[name]:
                raise ValueError(name)
            operations[name].update(status="partial", source="src/wick/" + source)
    for name in policy.MISSING.split():
        if "status" in operations[name]:
            raise ValueError(name)
        operations[name]["status"] = "unsupported"
    for op in operations.values():
        if op["path"].strip("/").split("/")[0] in policy.SWARM_PATHS:
            if "status" in op:
                raise ValueError(op["path"])
            op["status"] = "excluded"
        op.setdefault("status", "unclassified")
    spec["fields"] = dict(fields(spec))
    operations["ContainerCreate"]["request_fields"] = create_fields(spec["definitions"])
    return spec


def buildx():
    source = HERE / "buildx.json"
    snapshot = checked_snapshot(source, "buildx")
    if snapshot["version"] != version("buildx"):
        raise ValueError("Buildx version mismatch")
    scopes = {}
    inherited = {}
    for path, row in sorted(snapshot["commands"].items()):
        flags = {**inherited.get(path.rpartition(" ")[0], {}), **row["flags"]}
        inherited[path] = {k: v for k, v in flags.items() if v["persistent"]}
        scopes[path.removeprefix("docker buildx ").strip() if path != "docker buildx" else "global"] = flags
    if policy.BUILDX.keys() - scopes.keys():
        raise ValueError("Unknown Buildx command")
    commands = {}
    for path, flags in scopes.items():
        accepted = set(policy.BUILDX.get(path, "").split())
        if accepted.difference(flags):
            raise ValueError((path, accepted.difference(flags)))
        commands[path] = dict(handler=path if path in policy.BUILDX else "unsupported",
                              target=path, accepted=sorted(accepted),
                              unsupported=sorted(set(flags) - accepted), delegated=[])
    return dict(version=snapshot["version"], commands=commands,
                snapshot=str(source.relative_to(ROOT)),
                targets=classify(snapshot["targets"], policy.BAKE_TARGET))


def inventory():
    evidence = json.loads(BASELINE.read_text())
    if evidence["reference"] != version("compose"):
        raise ValueError("Refresh Compose evidence with verify.py --record")
    if evidence["suite_sha256"] != hashlib.sha256(COMPARE.read_bytes()).hexdigest():
        raise ValueError("Comparison suite changed. Refresh its evidence with verify.py --record.")
    return dict(format_version=1, docker=cli(False), compose=cli(True),
                buildx=buildx(), model=compose_model(evidence), engine=engine(), config_comparison=evidence)
