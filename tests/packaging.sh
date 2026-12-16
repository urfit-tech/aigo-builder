#!/usr/bin/env bash
# Compile and check the image build contexts without contacting Docker.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
export PATH="$scratch:$PATH"
export RECORD="$scratch/images"
cat >"$scratch/docker" <<'DOCKER'
#!/usr/bin/env bash
set -euo pipefail
[[ $1 == build && $2 == --platform && $4 == -f && $6 == -t && $# == 8 ]]
arch=${3#linux/}
case "$arch" in
  amd64) machine='x86-64' ;;
  arm64) machine='aarch64' ;;
  *) exit 2 ;;
esac
recipe=$5
name=$(basename "$(dirname "$recipe")")
context=$8
case "$name" in
  controller)
    image=aigo-builder
    expected=(aigo-builder)
    grep -Fq 'apk add --no-cache ca-certificates openssl git openssh-client' "$recipe"
    grep -Fxq 'USER 65532:65532' "$recipe"
    ;;
  job)
    image=aigo-builder-job
    expected=(aigo-builder-job aigo-builder-agent aigo-builder-actions)
    grep -Fq 'aigo:x:1000:1000:' "$recipe"
    grep -Fq 'command -v buildctl' "$recipe"
    grep -Fq "$(yq -r '.buildkitdImage.tag + "@" + .buildkitdImage.digest' deploy/chart/values.yaml)" "$recipe"
    ;;
  railpack)
    image=aigo-builder-railpack
    expected=()
    grep -Fxq "ARG RAILPACK_VERSION=$(yq -r .railpackFrontend.tag deploy/chart/values.yaml)" "$recipe"
    grep -Fq 'sha256sum -c -' "$recipe"
    ;;
  *) exit 1 ;;
esac
[[ "$7" == "registry.test/example/$image:check" ]]
[[ $(find "$context" -mindepth 1 | wc -l) -eq ${#expected[@]} ]]
grep -Eq '^FROM [^ ]+@sha256:[a-f0-9]{64}$' "$recipe"
for file in "${expected[@]}"; do
  test -x "$context/$file"
  cmp "$context/$file" "zig-out/linux-$arch/bin/$file"
  file "$context/$file" | grep -Eq "ELF 64-bit.*$machine.*statically linked.*, stripped"
  grep -Fq "COPY --chmod=0555 $file " "$recipe"
done
echo "$arch/$name" >>"$RECORD"
DOCKER
chmod +x "$scratch/docker"
for architecture in amd64 arm64; do
  scripts/build-images.sh registry.test/example check "$architecture"
done
[[ $(sort -u "$RECORD" | wc -l) -eq 6 ]]
echo 'All six image contexts contain the expected files for their architecture'
