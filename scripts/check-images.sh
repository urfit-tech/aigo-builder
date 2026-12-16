#!/usr/bin/env bash
set -euo pipefail

prefix=${1:?usage: scripts/check-images.sh <registry/prefix> <tag> [amd64|arm64]}
tag=${2:?missing tag}
case "${3:-$(uname -m)}" in
  arm64|aarch64) arch=arm64 ;;
  amd64|x86_64) arch=amd64 ;;
  *) echo 'Expected amd64 or arm64' >&2; exit 2 ;;
esac
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
base="${prefix%/}/aigo-builder"
version=$(yq -r .version deploy/chart/Chart.yaml)
railpack=$(yq -r .railpackFrontend.tag deploy/chart/values.yaml)
run=(docker run --rm -i --pull never --platform "linux/$arch" --network none --read-only
  --tmpfs '/tmp:rw,nosuid,nodev,mode=1777' --cap-drop ALL --security-opt no-new-privileges
  --entrypoint /bin/sh)

"${run[@]}" "$base:$tag" -se -- "$version" <<'CONTROLLER'
test "$(id -u)" = 65532
test "$(/aigo-builder --version)" = "aigo-builder $1"
test -s /etc/ssl/certs/ca-certificates.crt
cd /tmp
umask 077
openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
  -subj /CN=local-test -keyout ca.key -out ca.pem -days 1 2>/dev/null
openssl verify -CAfile ca.pem ca.pem
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out sign.pem 2>/dev/null
openssl pkey -in sign.pem -pubout -out public.pem
echo 'synthetic' > input
openssl dgst -sha256 -sign sign.pem -passin pass: -sigopt rsa_padding_mode:pkcs1 -out signed input
openssl dgst -sha256 -verify public.pem -signature signed input
ssh -T -G -F /dev/null -o BatchMode=yes -o StrictHostKeyChecking=yes localhost </dev/null | grep -q '^batchmode yes$'
git init -q --bare repo.git
git ls-remote --symref -- ./repo.git HEAD
CONTROLLER

"${run[@]}" --user 1000:1000 "$base-job:$tag" -se -- "$version" <<'JOB'
test "$(id -un)" = aigo
for program in aigo-builder-job aigo-builder-actions aigo-builder-agent; do
  test "$("$program" --version)" = "$program $1"
done
buildctl --version
git --version
ssh -V
mkdir /tmp/repo
echo 'FROM scratch' >/tmp/repo/Dockerfile
aigo-builder-agent --context /tmp/repo --out /tmp/plan --provider offline \
  --model unused --buildkit unix:///tmp/unused.sock > /tmp/info
cmp /tmp/repo/Dockerfile /tmp/plan/Dockerfile
grep -q '"modelCalled":false' /tmp/plan/info.json
JOB

"${run[@]}" "$base-railpack:$tag" -se -- "${railpack#v}" <<'RAILPACK'
test "$(id -u)" = 1000
railpack --version | grep -F "$1"
RAILPACK

echo "Verified $arch controller, job and planner images"
