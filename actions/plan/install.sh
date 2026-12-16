#!/usr/bin/env bash
set -euo pipefail

case "$GITHUB_EVENT_NAME" in
  push|schedule|workflow_dispatch) ;;
  *) echo "::error::Only push, schedule and workflow_dispatch events are supported" >&2; exit 1 ;;
esac
chart="$GITHUB_ACTION_PATH/../../deploy/chart"
version=v$(yq -r '.version' "$chart/Chart.yaml")
repo=urfit-tech/aigo-builder
id=
dir=$(mktemp -d)
cleanup() {
  if [[ -n $id ]]; then docker rm "$id" >/dev/null; fi
  rm -rf -- "$dir"
}
trap cleanup EXIT
gh release download "$version" --repo "$repo" --pattern digests.txt --dir "$dir"
gh release verify-asset "$version" "$dir/digests.txt" --repo "$repo"
unset GH_TOKEN

index() {
  local ref
  ref=$(awk -v name="$1" '$1 == name && $2 == "index" {
    if (NF != 3 || ++count != 1) exit 1
    print $3
  }' "$dir/digests.txt") || return 1
  if [[ ! $ref =~ ^ghcr\.io/urfit-tech/$1@sha256:[0-9a-f]{64}$ ]]; then
    echo "::error::Expected a single verified $1 index in $version" >&2
    return 1
  fi
  echo "$ref"
}
job=$(index aigo-builder-job)
railpack=$(index aigo-builder-railpack)
frontend=$(yq -r '.railpackFrontend.repository + ":" + .railpackFrontend.tag' "$chart/values.yaml")
digest=$(yq -r '.railpackFrontend.digest // ""' "$chart/values.yaml")
if [[ -n $digest ]]; then frontend+="@$digest"; fi
if [[ ! $frontend =~ ^[a-z0-9.-]+(/[a-z0-9._-]+)+:[A-Za-z0-9._-]+(@sha256:[0-9a-f]{64})?$ ]]; then
  echo "::error::Invalid railpackFrontend for $version" >&2
  exit 1
fi
id=$(docker create "$job")
docker cp "$id:/usr/bin/aigo-builder-actions" "$dir/aigo-builder-actions"
install -m 0555 "$dir/aigo-builder-actions" "$RUNNER_TEMP/aigo-builder-actions"
{
  echo "AIGO_BUILDER_JOB=$job"
  echo "AIGO_BUILDER_RAILPACK=$railpack"
  echo "AIGO_BUILDER_RAILPACK_FRONTEND=$frontend"
} >>"$GITHUB_ENV"
