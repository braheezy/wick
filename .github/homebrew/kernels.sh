#!/usr/bin/env bash
# Produce the two pinned kernels from the same inputs as build.zig.
set -euo pipefail
inputs=$(mktemp -d)
for kind in stream builder; do
  zig build "kernel-$kind" -Dkernel-builder="$BUILDKIT_HOST"
  cp "zig-out/kernel-$kind/Image" "$inputs/wick-linux-$kind"
  cp "zig-out/kernel-$kind/config" "$inputs/$kind.config"
done
# Ship the exact corresponding upstream source alongside the configs.
curl -fsSL --retry 3 -o "$inputs/linux-7.4.tar.xz" https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-7.4.tar.xz
echo "59e4a4492710120c2bbbb4308a230137d40e5c3addfda656ef443153f02c5db6  $inputs/linux-7.4.tar.xz" | sha256sum -c -
tar -xOf "$inputs/linux-7.4.tar.xz" linux-7.4/LICENSES/preferred/GPL-2.0 > "$inputs/LICENSE.linux"
python3 -I .github/homebrew/bundle.py "$inputs" dist
