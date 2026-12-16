#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 || -z $1 || -z $2 ]]; then
  echo "Usage: scripts/build-images.sh <registry/prefix> <tag> [amd64|arm64]" >&2
  exit 2
fi
prefix=${1%/}
tag=$2
case "${3:-$(uname -m)}" in
  arm64|aarch64) arch=arm64; target=aarch64-linux-musl ;;
  amd64|x86_64) arch=amd64; target=x86_64-linux-musl ;;
  *) echo 'Supported Linux architectures are amd64 and arm64' >&2; exit 2 ;;
esac
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
out="$root/zig-out/linux-$arch"
zig build -Dtarget="$target" -Doptimize=ReleaseSafe -Dstrip=true --prefix "$out"

context=$(mktemp -d "${TMPDIR:-/tmp}/aigo-images.XXXXXXXX")
trap 'rm -rf -- "$context"' EXIT
mkdir "$context/controller" "$context/job" "$context/railpack"
install -m 0555 "$out/bin/aigo-builder" "$context/controller/"
for tool in job agent actions; do
  install -m 0555 "$out/bin/aigo-builder-$tool" "$context/job/"
done

for image in controller job railpack; do
  name=aigo-builder
  if [[ $image != controller ]]; then name+="-$image"; fi
  docker build --platform "linux/$arch" -f "$root/images/$image/Containerfile" \
    -t "$prefix/$name:$tag" "$context/$image"
done
