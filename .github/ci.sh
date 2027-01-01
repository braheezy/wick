#!/usr/bin/env bash
# Shared by GitHub Actions and task ci. Run from the checkout root.
set -euo pipefail
[[ $(uname -sm) == "Darwin arm64" && $(sw_vers -productVersion | cut -d. -f1) -ge 26 ]] || {
  echo "Wick CI requires Apple Silicon and macOS 26 or later" >&2
  exit 1
}
version=$(sed -n 's/.*\.minimum_zig_version = "\([^"]*\)".*/\1/p' build.zig.zon)
[[ -n "$version" && $(zig version) == "$version" ]] || {
  echo "Install Zig $version on PATH" >&2
  exit 1
}
command -v dtc >/dev/null || { echo 'Install dtc with brew install dtc' >&2; exit 1; }
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
unset PYTHONOPTIMIZE
export PYTHONDONTWRITEBYTECODE=1

echo "Checking release tools, formatting, layout, complexity and pure tests"
python3 -B -m unittest discover -s .github/homebrew
zig build wick-quality --summary all

echo "Building ReleaseSafe and checking linked libraries"
zig build install wick-components wick-nat-test -Dmanaged -Doptimize=ReleaseSafe
for exe in zig-out/bin/wick zig-out/libexec/{wick-engine,wick-builder}; do
  otool -L "$exe" | awk 'NR > 1 && $1 !~ /^\/(usr\/lib|System\/Library)\// { print; exit 1 }'
done
HOME="$scratch" zig-out/bin/wick engine status
zig-out/bin/wisp-diagnostic
python3 -B src/wick/harness/offline_cli_test.py zig-out/bin/wick
python3 -B src/wick/harness/copy_archive_cli_test.py zig-out/bin/wick
python3 -B src/wick/harness/compose_ps_dry_run_test.py zig-out/bin/wick
python3 -B src/wick/harness/compose_exec_dry_run_test.py zig-out/bin/wick
python3 -B src/wick/harness/compose_logs_until_test.py zig-out/bin/wick
python3 -B src/wick/harness/compose_run_dry_run_test.py zig-out/bin/wick
python3 -B src/wick/harness/compose_run_detach_wire_test.py zig-out/bin/wick
python3 -B src/wick/harness/compose_run_interactive_test.py zig-out/bin/wick
python3 -B src/wick/harness/log_details_test.py zig-out/bin/wick
python3 -B src/wick/harness/registry_test.py zig-out/bin/wick
python3 -B src/wick/harness/run_cidfile_test.py zig-out/bin/wick
python3 -B src/wick/harness/docker_attach_detach_keys_test.py zig-out/bin/wick
python3 -B src/wick/harness/docker_start_checkpoint_test.py zig-out/bin/wick
python3 -B src/wick/harness/docker_attach_sig_proxy_test.py zig-out/bin/wick
python3 -B src/wick/harness/docker_exec_detach_keys_test.py zig-out/bin/wick
python3 -B src/wick/harness/docker_exec_privileged_test.py zig-out/bin/wick

echo "Comparing configuration with pinned Docker Compose and Buildx"
export WICK_COMPOSE_REFERENCE="$scratch/docker-compose"
mkdir -p "$scratch/docker-config/cli-plugins"
python3 -B src/wick/compat/refresh.py --reference "$WICK_COMPOSE_REFERENCE" \
  --buildx-reference "$scratch/docker-config/cli-plugins/docker-buildx"
DOCKER_CONFIG="$scratch/docker-config" python3 -B src/wick/compat/verify.py zig-out/bin/wick

echo "Building and checking the documentation site"
python3 -B site/build.py
python3 -B site/test.py
