pub const top =
    \\Run an AIGO Build on a GitHub Actions runner
    \\
    \\Usage: aigo-builder-actions <COMMAND>
    \\
    \\Commands:
    \\  plan     Check the Build and run its planner
    \\  build    Build the image into the loopback registry
    \\  publish  Copy the image by digest to its registry with its tags
    \\  help     Print this message or the help of the given subcommand(s)
    \\
    \\Options:
    \\  -h, --help     Print help
    \\  -V, --version  Print version
    \\
;

pub const plan_short =
    \\Check the Build and run its planner
    \\
    \\Usage: aigo-builder-actions plan [OPTIONS] --job-image <JOB_IMAGE> --railpack-image <RAILPACK_IMAGE> --railpack-frontend <RAILPACK_FRONTEND>
    \\
    \\Options:
    \\      --source <SOURCE>
    \\          The checkout of the event's commit [default: .]
    \\      --manifest <MANIFEST>
    \\          A Build manifest as JSON. The plan action converts the YAML in the checkout
    \\      --mode <MODE>
    \\          Without a manifest: how to pick the builder [default: auto] [possible values: auto, dockerfile, railpack, agent]
    \\      --job-image <JOB_IMAGE>
    \\          The release's `aigo-builder-job` image, by digest
    \\      --railpack-image <RAILPACK_IMAGE>
    \\          The release's `aigo-builder-railpack` image, by digest
    \\      --railpack-frontend <RAILPACK_FRONTEND>
    \\          The release chart's `railpackFrontend`, as `repository:tag[@digest]`
    \\      --provider <PROVIDER>
    \\          The agent's provider [default: ""]
    \\      --model <MODEL>
    \\          The agent's model [default: ""]
    \\      --review
    \\          Review the root Dockerfile instead of building: the agent trial-builds it and keeps it while it builds, else proposes a fix. With none, it proposes one. Nothing is published
    \\      --cache
    \\          Run buildkitd on the state in `RUNNER_TEMP/aigo-buildkit`, unpacked from `RUNNER_TEMP/aigo-buildkit.tar` if the Actions cache restored one ([`cache`])
    \\  -h, --help
    \\          Print help (see more with '--help')
    \\
;

pub const plan =
    \\Check the Build and run its planner
    \\
    \\Usage: aigo-builder-actions plan [OPTIONS] --job-image <JOB_IMAGE> --railpack-image <RAILPACK_IMAGE> --railpack-frontend <RAILPACK_FRONTEND>
    \\
    \\Options:
    \\      --source <SOURCE>
    \\          The checkout of the event's commit
    \\
    \\          [default: .]
    \\
    \\      --manifest <MANIFEST>
    \\          A Build manifest as JSON. The plan action converts the YAML in the checkout
    \\
    \\      --mode <MODE>
    \\          Without a manifest: how to pick the builder
    \\
    \\          Possible values:
    \\          - auto:       The root Dockerfile, else Railpack
    \\          - dockerfile: The root Dockerfile
    \\          - railpack:   Railpack
    \\          - agent:      The agent, unless the root Dockerfile exists
    \\
    \\          [default: auto]
    \\
    \\      --job-image <JOB_IMAGE>
    \\          The release's `aigo-builder-job` image, by digest
    \\
    \\      --railpack-image <RAILPACK_IMAGE>
    \\          The release's `aigo-builder-railpack` image, by digest
    \\
    \\      --railpack-frontend <RAILPACK_FRONTEND>
    \\          The release chart's `railpackFrontend`, as `repository:tag[@digest]`
    \\
    \\      --provider <PROVIDER>
    \\          The agent's provider
    \\
    \\          [default: ""]
    \\
    \\      --model <MODEL>
    \\          The agent's model
    \\
    \\          [default: ""]
    \\
    \\      --review
    \\          Review the root Dockerfile instead of building: the agent trial-builds it and keeps it while it builds, else proposes a fix. With none, it proposes one. Nothing is published
    \\
    \\      --cache
    \\          Run buildkitd on the state in `RUNNER_TEMP/aigo-buildkit`, unpacked from `RUNNER_TEMP/aigo-buildkit.tar` if the Actions cache restored one ([`cache`])
    \\
    \\  -h, --help
    \\          Print help (see a summary with '-h')
    \\
    \\AIGO_IMAGE_GZIP_LEVEL sets the gzip level for new image layers (0-9).
    \\Set it during plan to apply it to trial builds and the subsequent build.
    \\
;

pub const build =
    \\Build the image into the loopback registry
    \\
    \\Usage: aigo-builder-actions build --state <STATE>
    \\
    \\Options:
    \\      --state <STATE>  The state directory `plan` printed
    \\  -h, --help           Print help
    \\
;

pub const publish_short =
    \\Copy the image by digest to its registry with its tags
    \\
    \\Usage: aigo-builder-actions publish [OPTIONS] --state <STATE>
    \\
    \\Options:
    \\      --state <STATE>  The state directory `build` printed
    \\      --image <IMAGE>  The repository to publish to, without a tag. Default: the Build's
    \\      --auth <AUTH>    How to sign in to it [possible values: github, docker]
    \\  -h, --help           Print help (see more with '--help')
    \\
;

pub const publish =
    \\Copy the image by digest to its registry with its tags
    \\
    \\Usage: aigo-builder-actions publish [OPTIONS] --state <STATE>
    \\
    \\Options:
    \\      --state <STATE>
    \\          The state directory `build` printed
    \\
    \\      --image <IMAGE>
    \\          The repository to publish to, without a tag. Default: the Build's
    \\
    \\      --auth <AUTH>
    \\          How to sign in to it
    \\
    \\          Possible values:
    \\          - github: `github.token`, for GHCR
    \\          - docker: The runner's Docker config, after `docker login`
    \\
    \\  -h, --help
    \\          Print help (see a summary with '-h')
    \\
;
