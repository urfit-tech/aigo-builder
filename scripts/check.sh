#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
zig fmt --check build.zig build.zig.zon src
zig build test --summary all
zig build integration
shellcheck scripts/*.sh tests/*.sh actions/plan/*.sh
shellcheck -s sh src/jobspec/agent-plan.sh src/jobspec/plan.sh
# Git runs the literal command substitutions later when it invokes the credential helper.
shellcheck -s sh -e SC2016 src/jobspec/fetch.sh
ruff format --check tests
ruff check tests
# actionlint 1.7.12 predates these two GitHub.com job context properties.
# https://docs.github.com/en/actions/reference/workflows-and-actions/contexts#job-context
actionlint -ignore 'property "workflow_(repository|sha)" is not defined in object type \{check_run_id:' .github/workflows/*.yml
actionlint examples/github-actions/*.yml
scripts/check-chart.sh
tests/composites.sh
