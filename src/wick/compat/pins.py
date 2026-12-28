"""Compatibility source lock. Normal builds never access the network."""
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent
PINS = json.loads((HERE / "pins.json").read_text())


def version(key):
    return PINS[key]["version"]
