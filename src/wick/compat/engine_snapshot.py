"""Refresh the offline Engine v1.52 field inventory from Docker's Swagger 2.0 document."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys

SOURCE = "https://docs.docker.com/reference/api/engine/version/v1.52.yaml"
SHA256 = "9f5ec065ffe2578f4919801ee3160a2d16061ebde121510c0d1c3ac1d0499e42"
SNAPSHOT = Path(__file__).with_name("engine.json")


def schema(node):
    """Keep references intact. Recursive types cannot be expanded into a finite tree."""
    if not isinstance(node, dict):
        return node
    result = {}
    for key in ("$ref", "type", "format", "enum", "required", "readOnly", "in", "name"):
        if key in node:
            result[key] = node[key]
    if "properties" in node:
        result["properties"] = {k: schema(v) for k, v in node["properties"].items()}
    for key in ("items", "additionalProperties", "schema"):
        if key in node:
            result[key] = schema(node[key])
    if "allOf" in node:
        result["allOf"] = list(map(schema, node["allOf"]))
    return result


def extract(path):
    raw = path.read_bytes()
    if hashlib.sha256(raw).hexdigest() != SHA256:
        raise ValueError("Engine schema digest changed. Review the upstream diff before repinning.")
    # Only refresh needs Ruby. Reports and CI use Python's standard library.
    source = json.loads(subprocess.check_output(
        ["ruby", "-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.safe_load(STDIN.read))"], input=raw))
    if source["basePath"] != "/v1.52" or source["swagger"] != "2.0":
        raise ValueError("Unexpected API version")
    operations = {}
    for route, methods in source["paths"].items():
        for method, op in methods.items():
            name = op["operationId"]
            if name in operations:
                raise ValueError(name)
            operations[name] = dict(method=method.upper(), path=route,
                                    parameters=list(map(schema, op.get("parameters", []))),
                                    responses={str(k): schema(v) for k, v in op["responses"].items()})
    return dict(source=SOURCE, sha256=SHA256, operations=operations,
                definitions={k: schema(v) for k, v in source["definitions"].items()})


if __name__ == "__main__":
    data = extract(Path(sys.argv[1]))
    SNAPSHOT.write_text(json.dumps(data, sort_keys=True, indent=2) + "\n")
