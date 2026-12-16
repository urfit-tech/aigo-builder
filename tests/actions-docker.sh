#!/bin/sh
set -eu

reject() {
    echo "unexpected Docker invocation: $1" >&2
    exit 23
}

[ -z "${AIGO_GITHUB_TOKEN+x}${AIGO_MODEL_KEY+x}${AIGO_BUILD_SECRETS+x}" ] || reject environment
case "$*" in
    *fixture-token*|*fixture-model*|*fixture-build*) reject argv ;;
esac

printf '%s\n' "$*" >> "$RUNNER_TEMP/log"
case "$1" in
    --config)
        [ "$3 $4 $5 $6 $7" = "login ghcr.io -u tester --password-stdin" ] || reject login
        [ "$(/bin/cat)" = fixture-token ] || reject stdin
        printf '{}\n' > "$2/config.json"
        [ "$SCENARIO" != login-failed ] || exit 3
        exit 0
        ;;
    port)
        [ "$2 $3" = 'registry 5000/tcp' ] || reject port
        if [ "$SCENARIO" = bad-port ]; then echo 0.0.0.0:42311; else echo 127.0.0.1:42311; fi
        exit 0
        ;;
    exec|stop|rm) exit 0 ;;
    run) ;;
    *) reject "$1" ;;
esac

case "$*" in
    *"127.0.0.1::5000 docker.io/library/registry:"*) echo registry ;;
    *"--privileged"*"job:fixture --group "*) echo daemon ;;
    *"--network none"*"--entrypoint tar "*"--xattrs --xattrs-include=* --acls --numeric-owner"*)
        case "$*" in
            *"--same-owner -p -C /state -xf /archive.tar") : > "$RUNNER_TEMP/aigo-buildkit/restored" ;;
            *"-C /state -cf /out/aigo-buildkit.tar .") : > "$RUNNER_TEMP/aigo-buildkit.tar" ;;
            *) reject archive ;;
        esac
        ;;
    *"crane:"*" copy "*)
        case "$*" in
            *"--network host"*":/auth:ro "*" copy 127.0.0.1:42311/app@$DIGEST "*) echo copied ;;
            *) reject copy ;;
        esac
        ;;
    *"crane:"*" digest "*)
        case "$SCENARIO $*" in
            mismatch*" digest "*:edge) echo changed ;;
            *) echo "$DIGEST" ;;
        esac
        ;;
    *"--entrypoint aigo-builder-job job:fixture build /etc/aigo-builder/build-plan/plan.json")
        for word in "$@"; do
            case "$word" in
                *:/dev/termination-log) term=${word%:/dev/termination-log} ;;
                *:/etc/aigo-builder/registry:ro) auth=${word%:/etc/aigo-builder/registry:ro} ;;
                *:/etc/aigo-builder/build-plan:ro) plan=${word%:/etc/aigo-builder/build-plan:ro} ;;
            esac
        done
        [ -f "$auth/config.json" ] && [ -s "$plan/plan.json" ] || reject mount
        [ "$DOCKER_CONFIG" = /etc/aigo-builder/registry ] || reject config
        case "$SCENARIO" in
            missing-result) exit 0 ;;
            oversized-result) printf '%5000s' '' > "$term" ;;
            failed-result) echo '{"result":"failed","reason":"BuildFailed"}' > "$term" ;;
            invalid-result) echo '{"result":"succeeded","digest":"sha256:abc"}' > "$term" ;;
            build-failed) exit 8 ;;
            *)
                [ "${AIGO_SECRET_API_KEY-}" = fixture-build ] || reject secret
                printf '{"result":"succeeded","digest":"%s"}\n' "$DIGEST" > "$term"
                ;;
        esac
        echo "build stream"
        ;;
    *"--entrypoint sh rail:fixture -c "*)
        [ "$AIGO_SECRET_API_KEY" = fixture-build ] || reject railpack
        echo "railpack stream"
        ;;
    *"--entrypoint sh job:fixture -c "*"aigo-builder-agent"*)
        [ "$AIGO_MODEL_API_KEY" = fixture-model ] || reject model
        for word in "$@"; do
            case "$word" in *:/workspace) plan=${word%:/workspace}/plan ;; esac
        done
        case "$SCENARIO" in
            stopped)
                echo '{"reason":"NoAppFound","detail":"no entry point","modelCalled":true,"inputTokens":1,"outputTokens":2}' > "$plan/info.json"
                exit 1
                ;;
            passed)
                echo '{"source":"repository","modelCalled":false,"inputTokens":0,"outputTokens":0}' > "$plan/info.json"
                ;;
            *)
                echo '{"source":"agent","modelCalled":true,"inputTokens":1,"outputTokens":2}' > "$plan/info.json"
                if [ "$SCENARIO" = linked ]; then
                    /bin/ln -s "$RUNNER_TEMP/log" "$plan/Dockerfile"
                else
                    printf 'FROM scratch\n# ```\n' > "$plan/Dockerfile"
                    printf '.git\n' > "$plan/Dockerfile.dockerignore"
                fi
                ;;
        esac
        ;;
    *) reject run ;;
esac
