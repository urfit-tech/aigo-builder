#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# == 4 ]]; then
  tools=$(mktemp -d)
  trap 'rm -rf -- "$tools"' EXIT
  for binary in "$@"; do
    ln -s "$(realpath "$binary")" "$tools/$(basename "$binary")"
  done
else
  tools=${1:-zig-out/bin}
fi
version=$(sed -n 's/^version: *//p' deploy/chart/Chart.yaml)
for name in aigo-builder aigo-builder-job aigo-builder-agent aigo-builder-actions; do
  test "$("$tools/$name" --version)" = "$name $version"
  "$tools/$name" --help >/dev/null
done
"$tools/aigo-builder" crds | cmp - deploy/chart/crds/crds.yaml
"$tools/aigo-builder" github-app manifest --webhook-url https://ci.example.test/hooks/github-app \
  | python3 -c 'import json, sys; assert json.load(sys.stdin)["hook_attributes"]["url"] == "https://ci.example.test/hooks/github-app"'
python3 tests/controller.py "$tools/aigo-builder"
python3 tests/job.py "$tools/aigo-builder-job"
python3 tests/agent.py "$tools/aigo-builder-agent"
sh tests/actions.sh "$tools/aigo-builder-actions"
python3 tests/pipeline.py "$tools"
