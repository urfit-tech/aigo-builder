#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root=$(pwd -P)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export RUNNER_TEMP="$work/runner" GITHUB_ENV="$work/env" LOG="$work/log"
export GITHUB_EVENT_NAME=push GITHUB_ACTION_PATH="$root/actions/plan"
VERSION="v$(yq -r .version deploy/chart/Chart.yaml)"
export VERSION
export PATH="$work/bin:$PATH"
mkdir "$RUNNER_TEMP" "$work/bin"
hash=$(printf 'a%.0s' {1..64})
job="ghcr.io/urfit-tech/aigo-builder-job@sha256:$hash"
planner="ghcr.io/urfit-tech/aigo-builder-railpack@sha256:$hash"
export ISSUED_JOB="$job" ISSUED_PLANNER="$planner"
export ASSETS="$work/digests.txt"

cat > "$work/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
[[ $GH_TOKEN == fixture-only ]]
[[ $1 == release && $3 == "$VERSION" ]]
case "$2" in
  download)
    [[ $4 == --repo && $5 == urfit-tech/aigo-builder && $6 == --pattern && $7 == digests.txt && $8 == --dir ]]
    cp "$ASSETS" "$9/digests.txt"
    ;;
  verify-asset)
    [[ $5 == --repo && $6 == urfit-tech/aigo-builder ]]
    cmp "$4" "$ASSETS"
    [[ ${INVALID:-no} == no ]]
    echo verified >>"$LOG"
    ;;
  *) exit 3 ;;
esac
GH
cat > "$work/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
set -euo pipefail
[[ -z ${GH_TOKEN+x} ]]
grep -qx verified "$LOG"
echo "$1" >> "$LOG"
case "$1" in
  create) [[ $2 == "$ISSUED_JOB" ]]; echo testid ;;
  cp)
    [[ $2 == testid:/usr/bin/aigo-builder-actions && ${FAIL_COPY:-no} == no ]]
    cat > "$3" <<'BINARY'
#!/usr/bin/env bash
set -eu
if [[ $1 == plan ]]; then
  printf 'gzip=%s\n' "${AIGO_IMAGE_GZIP_LEVEL-unset}" >>"$LOG"
fi
printf '%s\n' "$@" >>"$LOG"
BINARY
    ;;
  rm) [[ $2 == testid ]] ;;
  *) exit 4 ;;
esac
DOCKER
chmod +x "$work/bin/gh" "$work/bin/docker"

valid() {
  printf 'aigo-builder-job index %s\naigo-builder-railpack index %s\n' "$job" "$planner" >"$ASSETS"
}
run_step() {
  local action=$1
  local id=$2
  local script
  script=$(yq -r ".runs.steps[] | select(.id == \"$id\") | .run" "actions/$action/action.yml")
  [[ -n $script ]]
  bash -euo pipefail -c "$script"
}
check_gzip_bindings() {
  local workflow binding
  local expected="\${{ inputs.image-gzip-level }}"
  for workflow in .github/workflows/{build-and-push,review-dockerfile}.yml; do
    yq -e '
      .on.workflow_call.inputs.image-gzip-level
      | (.type == "string" and .default == "")
    ' "$workflow" >/dev/null
    binding=$(yq -r '
      .jobs[].steps[]
      | select(.id == "plan" and .uses == "./.aigo-builder/actions/plan")
      | .with.image-gzip-level
    ' "$workflow")
    if [[ $binding != "$expected" ]]; then
      echo "$workflow must forward image-gzip-level to the plan action" >&2
      exit 1
    fi
  done
  yq -e '.inputs.image-gzip-level.default == ""' actions/plan/action.yml >/dev/null
  binding=$(yq -r '
    .runs.steps[] | select(.id == "plan") | .env.IMAGE_GZIP_LEVEL
  ' actions/plan/action.yml)
  if [[ $binding != "$expected" ]]; then
    echo "The plan step must bind IMAGE_GZIP_LEVEL to its input" >&2
    exit 1
  fi
}
install_assets() {
  : >"$LOG"
  : >"$GITHUB_ENV"
  GH_TOKEN=fixture-only bash -euo pipefail -c "$(yq -r '.runs.steps[0].run' actions/plan/action.yml)"
}
reject_assets() {
  if install_assets >"$work/output" 2>&1; then
    echo "incorrectly accepted $1" >&2
    exit 1
  fi
  [[ ! -s $GITHUB_ENV ]]
  if grep -q 'create' "$LOG"; then exit 1; fi
  if grep -q 'fixture-only' "$work/output"; then exit 1; fi
}
check_gzip_bindings
: >"$ASSETS"
reject_assets "empty list"
valid
echo "aigo-builder-job index $job" >>"$ASSETS"
reject_assets duplicate
valid
sed 's/urfit-tech/another-org/' "$ASSETS" >"$work/bad"
mv "$work/bad" "$ASSETS"
reject_assets "different repository"
valid
echo 'aigo-builder-railpack index invalid' >"$ASSETS"
reject_assets "malformed digest"
valid
INVALID=yes reject_assets "unverified list"
GITHUB_EVENT_NAME=pull_request reject_assets "untrusted event"
if FAIL_COPY=yes install_assets; then exit 1; fi
grep -qx rm "$LOG"
install_assets
[[ -x $RUNNER_TEMP/aigo-builder-actions ]]
grep -qxF "AIGO_BUILDER_JOB=$job" "$GITHUB_ENV"
grep -qxF "AIGO_BUILDER_RAILPACK=$planner" "$GITHUB_ENV"
grep -qx rm "$LOG"
while IFS='=' read -r key value; do export "$key=$value"; done <"$GITHUB_ENV"
export PROVIDER=offline MODEL=unused REVIEW=false MODE=dockerfile CACHE=true MANIFEST=
unset AIGO_IMAGE_GZIP_LEVEL
export IMAGE_GZIP_LEVEL=
run_step plan plan
grep -qx 'gzip=unset' "$LOG"
grep -qxF "$job" "$LOG"
grep -qxF "$planner" "$LOG"
grep -qx -- --cache "$LOG"
export STATE="$RUNNER_TEMP/test state" IMAGE=ghcr.io/team/example AUTH=github
run_step build build
run_step publish publish
grep -qxF "$STATE" "$LOG"
grep -qxF "$IMAGE" "$LOG"
for inherited in 9 '' invalid; do
  : >"$LOG"
  AIGO_IMAGE_GZIP_LEVEL=$inherited run_step plan plan
  grep -qx 'gzip=unset' "$LOG" || {
    echo "An empty image-gzip-level must clear the inherited level" >&2
    exit 1
  }
done
: >"$LOG"
AIGO_IMAGE_GZIP_LEVEL=9 IMAGE_GZIP_LEVEL=0 run_step plan plan
grep -qx 'gzip=0' "$LOG"
: >"$LOG"
REVIEW=true CACHE=false AIGO_IMAGE_GZIP_LEVEL=invalid IMAGE_GZIP_LEVEL=1 run_step plan plan
grep -qx 'gzip=1' "$LOG"
grep -qx -- --review "$LOG"
if grep -Eq '^(--cache|--mode)$' "$LOG"; then exit 1; fi
if CACHE=wrong run_step plan plan >/dev/null 2>&1; then exit 1; fi
if MANIFEST="$ASSETS" run_step plan plan >/dev/null 2>&1; then exit 1; fi
for action in plan build publish; do
  yq -e '.runs.using == "composite"' "actions/$action/action.yml" >/dev/null
done
echo 'Verified release assets, extraction, event filtering and all three composite invocations'
