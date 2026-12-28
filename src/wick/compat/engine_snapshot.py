"""Refresh the offline Engine field inventory from Docker's Swagger 2.0 or OpenAPI 3 document."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys

from pins import PINS, version

SOURCE = f"https://docs.docker.com/reference/api/engine/version/v{version('engine')}.yaml"
SHA256 = PINS["engine"]["sha256"]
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
    if "content" in node:
        result["content"] = {mime: schema(body) for mime, body in node["content"].items()}
    for key in ("oneOf", "anyOf"):
        if key in node:
            result[key] = list(map(schema, node[key]))
    return result


def extract(path):
    raw = path.read_bytes()
    if hashlib.sha256(raw).hexdigest() != SHA256:
        raise ValueError("Engine schema digest changed. Review the upstream diff before repinning.")
    # Only refresh needs Ruby. Reports and CI use Python's standard library.
    source = json.loads(subprocess.check_output(
        ["ruby", "-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.safe_load(STDIN.read))"], input=raw))
    return project(source, version("engine"))


def project(source, tag):
    base = "/v" + tag
    if source.get("swagger") == "2.0" and source["basePath"] == base:
        definitions = source["definitions"]
    elif (source.get("openapi", "").startswith("3.") and source["info"]["version"] == tag
          and any(server["url"] == base for server in source["servers"])):
        definitions = source["components"]["schemas"]
    else:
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
            if "requestBody" in op:
                operations[name]["requestBody"] = schema(op["requestBody"])
    return dict(source=SOURCE, sha256=SHA256, operations=operations,
                definitions={k: schema(v) for k, v in definitions.items()})


if __name__ == "__main__":
    data = extract(Path(sys.argv[1]))
    SNAPSHOT.write_text(json.dumps(data, sort_keys=True, indent=2) + "\n")
