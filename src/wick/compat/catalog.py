"""Combine pinned inventories, reviewed policy, and recorded comparison evidence."""
import hashlib
import json
from pathlib import Path

import engine_snapshot
from generate import tree
import policy
from verify import BASELINE, COMPARE

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
ENGINE_DIGEST = "4399edc4814298fa2842bcc6b68f068b800a953c1821b929ae0c9d0e15af1aa3"
COMPOSE_REVISION = "2109aa20513b6aa60c40c994b7b1496911734187"


def cli(compose):
    directory, rows = tree(compose)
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
    return dict(version="5.8.1" if compose else "29.10.2", commands=commands,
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


def compose_model(evidence):
    schema = json.loads((HERE.parent / "compose/compose-spec.json").read_text())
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
    for name, fixture in evidence["projects"].items():
        for field in fixture["fields"]:
            if services.get(field) != "partial":
                raise ValueError(f"Review {field} in {name}")
    return dict(revision=COMPOSE_REVISION, project=project,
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
    raw = engine_snapshot.SNAPSHOT.read_bytes()
    if hashlib.sha256(raw).hexdigest() != ENGINE_DIGEST:
        raise ValueError("Review and repin Engine snapshot")
    spec = json.loads(raw)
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
        op.setdefault("status", "unclassified")
    spec["fields"] = dict(fields(spec))
    operations["ContainerCreate"]["request_fields"] = create_fields(spec["definitions"])
    return spec


def buildx():
    source = HERE / "buildx.json"
    snapshot = json.loads(source.read_text())
    if policy.BUILDX.keys() - snapshot["commands"].keys():
        raise ValueError("Unknown Buildx command")
    commands = {}
    for path, flags in snapshot["commands"].items():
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
    if evidence["suite_sha256"] != hashlib.sha256(COMPARE.read_bytes()).hexdigest():
        raise ValueError("Comparison suite changed. Refresh its evidence with verify.py --record.")
    return dict(format_version=1, docker=cli(False), compose=cli(True),
                buildx=buildx(), model=compose_model(evidence), engine=engine(), config_comparison=evidence)
