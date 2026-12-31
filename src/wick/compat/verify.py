"""Run config parity without a daemon. Publish evidence only after the full suite passes."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from pins import PINS
from policy import PROJECT, SERVICE

HERE = Path(__file__).resolve().parent
COMPARE = HERE.parent / "compose/compare.py"
BASELINE = HERE / "compose/evidence.json"


def summarize(result):
    version = result["reference"].split()[-1].lstrip("v")
    expected = PINS["compose"]["version"]
    if version != expected:
        raise ValueError(f"Expected Docker Compose {expected}, got {version}")
    projects = result["projects"]
    return {
        "reference": version,
        "suite_sha256": hashlib.sha256(COMPARE.read_bytes()).hexdigest(),
        "projects": {name: {"modes": [" ".join(args) for args in row["modes"]],
                            "fields": row["service_fields"]} for name, row in projects.items()},
        "rejected": sorted(result["rejected"]),
    }


def rejection_checks(client, directory):
    # Probe Wick only. This checks dispatch to the unsupported-field error,
    # not whether a particular field value would be valid under Compose.
    for scope, policy in (("project", PROJECT), ("service", SERVICE)):
        for key in (policy["unsupported"] + " " + policy.get("excluded", "")).split():
            service = {"image": "alpine"}
            project = {"name": "probe", "services": {"app": service}}
            (project if scope == "project" else service)[key] = {"runtime": "runc", "gpus": "all"}.get(key, True)
            (directory / "compose.yaml").write_text(json.dumps(project))
            result = subprocess.run([client, "compose", "-f", "compose.yaml", "config"],
                                    cwd=directory, timeout=10, capture_output=True, text=True)
            if result.returncode != 1 or key not in result.stderr or "does not yet support" not in result.stderr:
                raise ValueError(f"Review {scope}.{key} classification: {result.stderr}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("client", type=Path)
    parser.add_argument("--record", action="store_true")
    args = parser.parse_args()
    client = args.client.resolve()
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        output = directory / "evidence.json"
        env = dict(os.environ, WICK_COMPAT_RESULTS=str(output))
        subprocess.run([sys.executable, "-B", COMPARE, client], env=env, check=True)
        evidence = summarize(json.loads(output.read_text()))
        rejection_checks(client, directory)
        subprocess.run([sys.executable, "-B", COMPARE.with_name("vip_test.py"), "--wick", client], check=True)
    subprocess.run([sys.executable, "-B", HERE.parent / "harness/compose_no_parallel_test.py",
                    client, "--build-only"], check=True)
    for workflow in ("build_ssh", "build_check"):
        subprocess.run([sys.executable, "-B", HERE.parent / f"harness/compose_{workflow}_test.py",
                        client, "--offline"], check=True)
    for workflow in ("build_linked", "control", "external_volume", "inspection", "no_start", "push", "publish", "image_mount", "init", "bridge", "run_detach_wire"):
        subprocess.run([sys.executable, "-B", HERE.parent / f"harness/compose_{workflow}_test.py",
                        client], check=True)
    if args.record:
        BASELINE.write_text(json.dumps(evidence, indent=2, sort_keys=True) + "\n")
    elif evidence != json.loads(BASELINE.read_text()):
        raise SystemExit("Fixture coverage changed. Review before rerunning verify.py with --record.")
    print("Compose fixture coverage and unsupported-field diagnostics checked")


if __name__ == "__main__":
    main()
