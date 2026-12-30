"""Explicit Wick routes and accepted flag names. Missing entries fail closed."""
import json
from pathlib import Path


def registrations(directory):
    commands = {}
    for path in sorted(directory.rglob("*.json")):
        parts = path.relative_to(directory).with_suffix("").parts
        name = " ".join(parts)
        row = json.loads(path.read_text())
        if name.split() != list(parts) or name in commands:
            raise ValueError(f"Invalid command path: {path}")
        if not isinstance(row, dict) or set(row) - {"flags", "allow_false"} or "flags" not in row:
            raise ValueError(f"Invalid registration: {path}")
        for flags in row.values():
            if (not isinstance(flags, list) or not all(isinstance(f, str) for f in flags)
                    or len(flags) != len(set(flags))):
                raise ValueError(f"Expected unique flag names: {path}")
        if not set(row.get("allow_false", [])).issubset(row["flags"]):
            raise ValueError(f"Unregistered flag in allow_false: {path}")
        commands[name] = row
    if not commands:
        raise ValueError(f"No registrations in {directory}")
    return commands


HERE = Path(__file__).resolve().parent / "registrations"
COMPOSE = registrations(HERE / "compose")
DOCKER = registrations(HERE / "docker")

# Equivalent entry points use a single handler and flag policy.
REDIRECT = {"container ls": "ps", "image ls": "images", "image rm": "rmi",
            "builder build": "build", "system info": "info", "system events": "events"}
for group, commands in {
    "container": ("attach cp create diff exec export kill logs pause port rename "
                  "restart rm run start stats stop top unpause wait"),
    "image": "build history load pull save tag",
}.items():
    for name in commands.split():
        REDIRECT[group + " " + name] = name


if REDIRECT.keys() & DOCKER.keys() or set(REDIRECT.values()) - DOCKER.keys():
    raise ValueError("Docker redirects must reference one canonical registration")


def route(name, compose):
    if compose:
        return name if name in COMPOSE else "unsupported"
    target = REDIRECT.get(name, name)
    if target not in DOCKER:
        return "unsupported"
    if target.split()[0] in ("context", "login", "logout"):
        return "offline"
    return "build" if target == "build" else "engine"
