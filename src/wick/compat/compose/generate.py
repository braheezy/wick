"""Compatibility entry point for the original Compose inventory command."""
from pathlib import Path
import runpy
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
sys.argv.append("--compose")
runpy.run_module("generate", run_name="__main__")
