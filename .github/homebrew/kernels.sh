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
curl -fsSL --retry 3 -o "$inputs/linux-6.12.121.tar.xz" https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.12.121.tar.xz
echo "7b2d2012e6ec4014dd5c4762100e110bc48ee03852ca687afde8a21e85d62608  $inputs/linux-6.12.121.tar.xz" | sha256sum -c -
tar -xOf "$inputs/linux-6.12.121.tar.xz" linux-6.12.121/LICENSES/preferred/GPL-2.0 > "$inputs/LICENSE.linux"
python3 -I .github/homebrew/bundle.py "$inputs" dist
