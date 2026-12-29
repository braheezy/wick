#!/usr/bin/env bash
# Produce the two pinned kernels from the same inputs as build.zig.
set -euo pipefail
inputs=$(mktemp -d)
trap 'rm -rf "$inputs"' EXIT
for kind in stream builder; do
  dir="${WICK_KERNEL_CACHE:-}/kernel-$kind"
  pin="$PWD/guest/kernel/$kind.sha256"
  if [[ -z ${WICK_KERNEL_CACHE:-} || ! -d $dir ]] || ! (cd "$dir" && shasum -a 256 -c "$pin"); then
    zig build "kernel-$kind" -Dkernel-builder="${BUILDKIT_HOST:?Set BUILDKIT_HOST to an ARM64 BuildKit worker}"
    dir="zig-out/kernel-$kind"
  fi
  cp "$dir/Image" "$inputs/wick-linux-$kind"
  cp "$dir/config" "$inputs/$kind.config"
done
# Ship the exact corresponding upstream source alongside the configs.
if [[ -n ${WICK_LINUX_SOURCE:-} ]]; then
  cp "$WICK_LINUX_SOURCE" "$inputs/linux-7.4.tar.xz"
else
  curl -fsSL --retry 3 -o "$inputs/linux-7.4.tar.xz" https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-7.4.tar.xz
fi
echo "59e4a4492710120c2bbbb4308a230137d40e5c3addfda656ef443153f02c5db6  $inputs/linux-7.4.tar.xz" | shasum -a 256 -c -
tar -xOf "$inputs/linux-7.4.tar.xz" linux-7.4/LICENSES/preferred/GPL-2.0 > "$inputs/LICENSE.linux"
python3 -I .github/homebrew/bundle.py "$inputs" dist
