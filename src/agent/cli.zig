const std = @import("std");
const j = @import("../json.zig");
const trial = @import("trial.zig");
const S = j.S;
const A = j.A;

pub const help =
    \\Writes a Dockerfile for a repository and trial-builds it on BuildKit.
    \\
    \\Usage: aigo-builder-agent --context <DIR> --buildkit <ADDR> --provider <NAME> --model <MODEL> [OPTIONS]
    \\
    \\Options:
    \\      --context <DIR>        Repository root
    \\      --buildkit <ADDR>      BuildKit daemon address
    \\      --tlsdir <DIR>         Directory with ca.pem, cert.pem and key.pem
    \\      --out <DIR>            Plan directory [default: /workspace/plan]
    \\      --previous <DIR>       Try the last plan before calling the model
    \\      --provider <NAME>      Model provider, e.g. anthropic, openai, gcp.gemini, openrouter
    \\      --model <MODEL>        Provider's model name
    \\      --base-url <URL>       Model API base URL
    \\      --registry <REGISTRY>  Allowed image registry, repeatable [default: docker.io ghcr.io quay.io gcr.io]
    \\      --secret <NAME>        Pass AIGO_SECRET_<NAME> to trial builds, repeatable
    \\      --review               Trial-build the repository Dockerfile and ignore --previous
    \\  -h, --help                 Print help
    \\  -V, --version              Print version
    \\
    \\AIGO_IMAGE_GZIP_LEVEL sets the gzip level for new trial image layers (0-9).
    \\Leave it unset to use the BuildKit default.
    \\
    \\Exits 0 with a plan, 2 when stopped with a reason, and 1 on an internal error.
    \\
;

pub const Args = struct {
    context: S,
    buildkit: S,
    tlsdir: ?S,
    out: S,
    previous: ?S,
    provider: S,
    model: S,
    base_url: ?S,
    registries: []const S,
    secrets: []const S,
    review: bool,
};

pub const Command = union(enum) { help, version, run: Args };

pub fn parse(a: A, argv: []const S) !Command {
    var values: std.StringHashMapUnmanaged(S) = .empty;
    var registries: std.ArrayList(S) = .empty;
    var secrets: std.ArrayList(S) = .empty;
    var review = false;
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (j.eq(arg, "-h") or j.eq(arg, "--help")) return .help;
        if (j.eq(arg, "-V") or j.eq(arg, "--version")) return .version;
        if (j.eq(arg, "--review")) {
            if (review) return error.DuplicateOption;
            review = true;
            continue;
        }
        const pair = std.mem.cutScalar(u8, arg, '=');
        const key = if (pair) |p| p[0] else arg;
        const value = if (pair) |p| p[1] else blk: {
            i += 1;
            if (i >= argv.len or std.mem.startsWith(u8, argv[i], "-")) return error.MissingValue;
            break :blk argv[i];
        };
        if (j.eq(key, "--registry")) {
            if (!trial.validRegistry(value)) return error.InvalidRegistry;
            try registries.append(a, value);
        } else if (j.eq(key, "--secret")) {
            if (!trial.validSecret(value)) return error.InvalidSecret;
            try secrets.append(a, value);
        } else {
            for ([_]S{ "--context", "--buildkit", "--tlsdir", "--out", "--previous", "--provider", "--model", "--base-url" }) |name| {
                if (j.eq(name, key)) break;
            } else return error.UnknownOption;
            if (values.contains(key)) return error.DuplicateOption;
            try values.put(a, key, value);
        }
    }
    return .{ .run = .{
        .context = values.get("--context") orelse return error.MissingContext,
        .buildkit = values.get("--buildkit") orelse return error.MissingBuildkit,
        .tlsdir = values.get("--tlsdir"),
        .out = values.get("--out") orelse "/workspace/plan",
        .previous = values.get("--previous"),
        .provider = values.get("--provider") orelse return error.MissingProvider,
        .model = values.get("--model") orelse return error.MissingModel,
        .base_url = values.get("--base-url"),
        .registries = if (registries.items.len == 0) trial.default_registries else registries.items,
        .secrets = secrets.items,
        .review = review,
    } };
}

test "required arguments, repeated values, review and registry defaults" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const args = [_]S{ "--context=dir", "--buildkit", "addr", "--provider", "openai", "--model=next" };
    const defaults = (try parse(a, &args)).run;
    try t.expectEqualStrings("/workspace/plan", defaults.out);
    try t.expectEqual(4, defaults.registries.len);
    const review = (try parse(a, &(args ++ [_]S{ "--registry=a", "--registry", "b:123", "--review", "--secret=X", "--secret", "Y" }))).run;
    try t.expectEqual(2, review.registries.len);
    try t.expectEqual(2, review.secrets.len);
    try t.expect(review.review);
    try t.expectError(error.MissingModel, parse(a, args[0..5]));
    try t.expectError(error.DuplicateOption, parse(a, &(args ++ [_]S{"--model=new"})));
    try t.expectError(error.InvalidSecret, parse(a, &(args ++ [_]S{"--secret=bad,src=file"})));
    try t.expectError(error.InvalidRegistry, parse(a, &(args ++ [_]S{"--registry=*"})));
}
