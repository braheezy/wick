"""Report repository complexity or check Wick's largest Zig functions."""

import csv
import importlib.metadata
import io
import shutil
import subprocess
import sys


# Each exception applies to one existing function. Lower or remove it when
# simplifying that function. Lines are Lizard NLOC, excluding blank lines.
WICK_DIR = "src/wick"
LIMIT = (50, 120)
EXCEPTIONS = {
    "agent.zig:serve": (83, 120),
    "agent.zig:spawnSlot": (51, 120),
    "command_test.zig:main": (123, 198),
    "compose/build_config.zig:normalize": (57, 120),
    "compose/execute.zig:run": (77, 120),
    "compose/model.zig:normalizeFiles": (71, 120),
    "compose/model.zig:normalizeService": (76, 120),
    "compose/plan.zig:prepare": (65, 120),
    "container/mount.zig:imageMount": (56, 120),
    "engine/Detached.zig:handle": (68, 120),
    "engine/Session.zig:exchange": (60, 120),
    "engine/Session.zig:process": (57, 120),
    "fixture.zig:main": (66, 120),
    "guest/rootfs.zig:run": (67, 120),
    "guest/service.zig:receive": (81, 120),
    "host/Export.zig:request": (111, 190),
    "host/launcher.zig:main": (323, 491),
    "host/launcher.zig:bootGuest": (118, 220),
    "host/launcher.zig:run": (157, 265),
    "replay/Bulk.zig:advance": (59, 120),
    "server.zig:exchange": (76, 124),
    "workspace/disk_guest.zig:reconcile": (52, 120),
}


def check(output):
    remaining = EXCEPTIONS.copy()
    failures = []
    count = 0
    for row in csv.reader(io.StringIO(output)):
        count += 1
        complexity, lines = int(row[1]), int(row[0])
        if complexity <= LIMIT[0] and lines <= LIMIT[1]:
            continue
        key = row[6].removeprefix(WICK_DIR + "/") + ":" + row[7]
        allowed = remaining.pop(key, LIMIT)
        if complexity > allowed[0] or lines > allowed[1]:
            failures.append(f"{row[6]}:{row[9]} {row[7]} has CCN {complexity}, "
                            f"NLOC {lines} (limits {allowed[0]}, {allowed[1]})")
        elif (max(complexity, LIMIT[0]), max(lines, LIMIT[1])) != allowed:
            failures.append(f"Lower the complexity allowance for {key}")
    if not count:
        raise SystemExit("Lizard reported no Wick functions")
    for key in sorted(remaining):
        failures.append(f"Remove stale complexity allowance for {key}")
    if failures:
        raise SystemExit("\n".join(failures))
    print(f"Checked {count} Wick functions with {len(EXCEPTIONS)} existing exceptions")


def pinned_lizard():
    # pip --user can install the module without putting its script on PATH.
    version = "1.26.2"
    try:
        if importlib.metadata.version("lizard") == version:
            return [sys.executable, "-B", "-m", "lizard"]
    except importlib.metadata.PackageNotFoundError:
        pass
    return ["uvx", f"lizard@{version}"]


if __name__ == "__main__":
    if sys.argv[1:] == ["--check"]:
        result = subprocess.run([*pinned_lizard(), "-l", "zig", "--csv", WICK_DIR],
                                stdout=subprocess.PIPE, text=True, check=True)
        check(result.stdout)
    else:
        tool = ["lizard"] if shutil.which("lizard") else pinned_lizard()
        sys.exit(subprocess.call([*tool, "-l", "zig", "-i", "-1", *sys.argv[1:]]))
