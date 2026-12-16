#!/bin/sh
# Run with sh tests/actions.sh /path/to/aigo-builder-actions.
set -eu

binary=${1:-zig-out/bin/aigo-builder-actions}
[ -x "$binary" ] || { echo "missing $binary" >&2; exit 1; }
scratch=$(mktemp -d "${TMPDIR:-/tmp}/actions.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
root=$(cd "$scratch" && pwd -P)
runner="$root/runner"
source="$root/source"
mkdir "$root/bin" "$root/auth" "$runner" "$source" "$root/source-other"
cp "$(dirname "$0")/actions-docker.sh" "$root/bin/docker"
cat > "$root/bin/git" <<'GIT'
#!/bin/sh
set -eu
[ "$1 $3 $4" = "-C rev-parse HEAD" ]
[ -z "${AIGO_GITHUB_TOKEN+x}${AIGO_MODEL_KEY+x}${AIGO_BUILD_SECRETS+x}" ]
echo 0123456789abcdef0123456789abcdef01234567
GIT
chmod +x "$root/bin/git" "$root/bin/docker"

cat > "$root/build.json" <<'JSON'
{
  "apiVersion": "builder.aigo.dev/v1alpha1",
  "kind": "Build",
  "metadata": {"name":"web"},
  "spec": {
    "source": {"type":"git","git":{"url":"https://fixture-user@github.com/example/app?fixture-query","ref":"main"}},
    "builderRef":"dockerfile",
    "env":[{"name":"API_KEY","valueFrom":{"secretKeyRef":{"name":"api","key":"value"}}}],
    "output":{"tagTemplate":"web-{{.ShortSHA}}","extraTags":["edge","latest"]}
  }
}
JSON

sha=0123456789abcdef0123456789abcdef01234567
digest=sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
event=push
ref=refs/heads/main
scenario=ok
token=fixture-token
secrets='{"api":{"value":"fixture-build"}}'
printf 'existing\n' > "$root/summary"
printf 'existing\n' > "$root/output"
: > "$runner/log"

actions() {
    env -i PATH="$root/bin" HOME="$root" RUNNER_TEMP="$runner" DOCKER_CONFIG="$root/auth" \
        GITHUB_REPOSITORY=Example/App GITHUB_REPOSITORY_OWNER=Example GITHUB_SHA="$sha" \
        GITHUB_RUN_ID=123 GITHUB_ACTOR=tester GITHUB_EVENT_NAME="$event" GITHUB_REF="$ref" \
        GITHUB_OUTPUT="$root/output" GITHUB_STEP_SUMMARY="$root/summary" \
        AIGO_DEFAULT_BRANCH=main AIGO_GITHUB_TOKEN="$token" AIGO_MODEL_KEY=fixture-model \
        AIGO_BUILD_SECRETS="$secrets" SCENARIO="$scenario" DIGEST="$digest" \
        "$binary" "$@" > "$root/stdout" 2> "$root/stderr" || {
            cat "$root/stderr" >&2
            return 1
        }
    [ ! -s "$root/stdout" ]
}

plan() {
    actions plan --job-image job:fixture --railpack-image rail:fixture --railpack-frontend frontend:v1 \
        --source "$source" --provider test --model example "$@"
}

refuse() {
    reason=$1
    shift
    if "$@" 2> "$root/diagnostic"; then
        echo "unexpected success for $*" >&2
        exit 1
    fi
    grep -Fq "$reason" "$root/diagnostic" || { cat "$root/diagnostic" >&2; exit 1; }
}

state_path() {
    sed -n 's/^state=//p' "$root/output" | tail -1
}

(event=pull_request refuse "never on a pull request" plan --mode dockerfile)
(sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa refuse "check out the event's commit" plan --mode dockerfile)
ln -s "$root/source-other" "$source/link"
sed 's/"type":"git"/"type":"git","contextDir":"link"/' "$root/build.json" > "$root/outside.json"
refuse "outside the checkout" plan --manifest "$root/outside.json"
[ ! -s "$runner/log" ]

: > "$runner/aigo-buildkit.tar"
plan --manifest "$root/build.json" --cache
state=$(state_path)
[ "$state" = "$runner/aigo-123-0" ]
[ -f "$runner/aigo-buildkit/restored" ]
[ ! -e "$runner/aigo-buildkit.tar" ]
grep -q '^existing$' "$root/output"
grep -q '^builder=dockerfile$' "$root/output"
grep -q '"built":null' "$state/state.json"
if grep -q 'fixture-' "$state/state.json"; then exit 1; fi
cp "$state/state.json" "$root/original"
refuse "run build first" actions publish --state "$state"
refuse "pass the state output of plan" actions build --state "$root"
(sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa refuse "another commit" actions build --state "$state")
(scenario=bad-port refuse "only on loopback" actions build --state "$state")
(scenario=login-failed refuse "docker --config failed" actions build --state "$state")
[ ! -e "$state/auth" ]
(secrets='{}' refuse "no value for secret api key value" actions build --state "$state")
[ ! -e "$state/auth" ]
(scenario=build-failed refuse "docker run failed" actions build --state "$state")
(scenario=failed-result refuse "the build failed" actions build --state "$state")
(scenario=invalid-result refuse "cannot read the build result" actions build --state "$state")
(scenario=oversized-result refuse "cannot read the build result: TooLong" actions build --state "$state")
(scenario=missing-result refuse "cannot read the build result" actions build --state "$state")
cmp "$root/original" "$state/state.json"
[ ! -e "$state/auth" ]
grep -q '^rm -f registry$' "$runner/log"
grep -q '^stop -t 30 daemon$' "$runner/log"

actions build --state "$state"
grep -q '^build stream$' "$root/stderr"
grep -q '^image=127.0.0.1:42311/app@' "$root/output"
grep -q '^cache=.*/aigo-buildkit.tar$' "$root/output"
grep -q 'snapshotter = "native"' "$state/buildkitd.toml"
grep -q '127.0.0.1:5000' "$state/buildkitd.toml"
[ ! -e "$state/auth" ]
[ -e "$runner/aigo-buildkit.tar" ]
refuse "already built" actions build --state "$state"
mkdir "$runner/aigo-invalid"
sed 's/127.0.0.1:42311/0.0.0.0:42311/' "$state/state.json" > "$runner/aigo-invalid/state.json"
refuse "InvalidState" actions publish --state "$runner/aigo-invalid"
refuse "only to ghcr.io" actions publish --state "$state" --image registry.test/group/web --auth github
refuse "without a tag" actions publish --state "$state" --image ghcr.io/example/web:release
: > "$runner/log"
(scenario=mismatch refuse "changed the digest of ghcr.io/example/web:edge" actions publish --state "$state")
[ ! -e "$state/publish-auth" ]
[ "$(grep -c ' digest ' "$runner/log")" = 2 ]
if grep -q '^rm -f registry$' "$runner/log"; then exit 1; fi
: > "$runner/log"
actions publish --state "$state"
[ "$(grep -c ' copy ' "$runner/log")" = 3 ]
[ "$(grep -c ' digest ' "$runner/log")" = 3 ]
grep -q '^rm -f registry$' "$runner/log"
grep -qxF "image=ghcr.io/example/web@$digest" "$root/output"
grep -qxF 'tag=ghcr.io/example/web:web-0123456' "$root/output"
[ ! -e "$state/publish-auth" ]

: > "$root/output"
(event=schedule scenario=passed plan --review --cache)
grep -qx 'review=passed' "$root/output"
grep -q '^cache=' "$root/output"
grep -q '^existing$' "$root/summary"
grep -q 'still builds' "$root/summary"
refuse "publishes nothing" actions publish --state "$(state_path)"
: > "$root/output"
(event=workflow_dispatch ref=refs/heads/feature plan --review --cache)
review=$(state_path)
grep -qx 'review=proposed' "$root/output"
grep -q '^````dockerfile$' "$root/summary"
cmp "$review/workspace/plan/Dockerfile" "$review/proposal/Dockerfile"
cmp "$review/workspace/plan/Dockerfile.dockerignore" "$review/proposal/Dockerfile.dockerignore"
if grep -q '^cache=' "$root/output"; then exit 1; fi
(scenario=linked refuse "Dockerfile is not a file" plan --review)
(scenario=stopped refuse "the agent stopped (NoAppFound): no entry point" plan --review)
plan --mode agent
grep -Fq '> [!WARNING]' "$root/summary"
grep -Fq 'inspect the proposed Dockerfile in the job summary' "$root/summary"

sed 's/"builderRef":"dockerfile"/"builderRef":"railpack"/' "$root/build.json" > "$root/rail.json"
: > "$root/output"
: > "$runner/log"
plan --manifest "$root/rail.json"
grep -q '^builder=railpack$' "$root/output"
grep -q 'railpack stream' "$root/stderr"
state=$(state_path)
(token='' actions build --state "$state")
actions publish --state "$state" --image registry.test/team/app
grep -Fq "$root/auth:/auth:ro" "$runner/log"
grep -qxF 'tag=registry.test/team/app:web-0123456' "$root/output"
if grep -q '^--config ' "$runner/log"; then exit 1; fi
[ -d "$root/auth" ]
echo "Actions plan, build, publish, review and failure checks passed"
