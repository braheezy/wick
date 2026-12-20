"""Local Bake input for BuildKit. Buildx v0.39.1 bake/bake.go target model."""

import itertools
import json
import math
import os
import re
import sys

TOKEN = re.compile(r'\s+|#[^\n]*|//[^\n]*|/\*.*?\*/|"(?:[^"\\]|\\.)*"|[\w.-]+|[{}\[\]=,:]', re.S)


class Parser:
    def __init__(self, text):
        self.tokens = []
        pos = 0
        while pos < len(text):
            match = TOKEN.match(text, pos)
            if not match:
                raise ValueError(f"invalid Bake syntax at byte {pos}")
            pos = match.end()
            token = match[0]
            if token.strip() and not token.startswith(("#", "/", ",")):
                self.tokens.append(token)
        self.tokens.reverse()

    def value(self, depth=0):
        if depth > 32:
            raise ValueError("excessive nesting")
        token = self.tokens.pop()
        if token == "{":
            obj = {}
            while self.tokens[-1] != "}":
                key = self.tokens.pop().strip('"')
                if self.tokens.pop() not in ("=", ":") or key in obj:
                    raise ValueError("invalid attribute " + key)
                obj[key] = self.value(depth + 1)
            self.tokens.pop()
            return obj
        if token == "[":
            items = []
            while self.tokens[-1] != "]":
                items.append(self.value(depth + 1))
            self.tokens.pop()
            return items
        return json.loads(token)

    def parse(self):
        doc = {"target": {}, "group": {}, "variable": {}}
        while self.tokens:
            kind = self.tokens.pop()
            name = json.loads(self.tokens.pop())
            doc[kind][name] = self.value()
        return doc


def expand(value, scope):
    if isinstance(value, list):
        return [expand(v, scope) for v in value]
    if isinstance(value, dict):
        return {key: expand(v, scope) for key, v in value.items()}
    if isinstance(value, str):
        return re.sub(r"\$\{([^}]+)\}", lambda m: str(scope[m[1]]), value)
    return value


def evaluate(file, overrides, selection):
    with sys.stdin if file == "-" else open(file) as src:
        text = src.read(1048577)
    if len(text) > 1048576:
        raise ValueError("Bake file too large")
    doc = json.loads(text) if text.lstrip().startswith("{") else Parser(text).parse()
    scope = {k: os.getenv(k, v.get("default", "")) for k, v in doc.get("variable", {}).items()}
    groups = doc.get("group", {})
    targets = {}
    resolved = {}

    def resolve(name, depth=0):
        if depth > 32:
            raise ValueError("cyclic or excessive inheritance")
        if name in resolved:
            return resolved[name]
        entry = doc["target"][name].copy()
        merged = {}
        for parent in entry.pop("inherits", []):
            merged.update(resolve(parent, depth + 1))
        merged.update(entry)
        resolved[name] = merged
        return merged

    for key in doc["target"]:
        item = resolve(key).copy()
        matrix = item.pop("matrix", {})
        if math.prod(map(len, matrix.values())) + len(targets) > 1024:
            raise ValueError("too many Bake targets")
        for values in itertools.product(*matrix.values()):
            target = expand(item, scope | dict(zip(matrix, values)))
            name = target.pop("name", key)
            if name in targets:
                raise ValueError("duplicate Bake target")
            targets[name] = target
            if matrix:
                groups.setdefault(key, {"targets": []})["targets"].append(name)
    for override in overrides:
        path, value = override.split("=", 1)
        pattern, field = path.split(".", 1)
        for name in targets if pattern == "*" else [pattern]:
            target = targets[name]
            if field.startswith("args."):
                target.setdefault("args", {})[field[5:]] = value
            elif field in ("platform", "tags", "output", "cache-from", "cache-to"):
                target["platforms" if field == "platform" else field] = (
                    value.split(",") if field == "platform" else [value]
                )
            else:
                raise ValueError("unsupported Bake override " + field)
    chosen = {}
    pending = list(selection or ["default"])
    seen = set()
    while pending:
        name = pending.pop()
        if name in seen:
            continue
        seen.add(name)
        if name in groups:
            pending.extend(groups[name]["targets"])
        else:
            target = targets[name]
            chosen[name] = target
            for value in target.get("contexts", {}).values():
                if value.startswith("target:"):
                    pending.append(value[7:])
            if "secret" in target:
                target["secret"] = [
                    dict(field.split("=", 1) for field in s.split(",")) if isinstance(s, str) else s
                    for s in target["secret"]
                ]
    if not chosen:
        raise ValueError("no Bake targets")
    return {"group": groups, "target": chosen}
