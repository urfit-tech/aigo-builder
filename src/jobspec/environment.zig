const std = @import("std");
const j = @import("../json.zig");
const config = @import("inputs.zig");
const ImageExport = @import("../image_export.zig");
const required = config.required;
const A = j.A;
const V = j.V;
const S = j.S;
const token_file = config.model_dir ++ "/token";

pub const ModelToken = struct {
    service_account: S,
    audience: S,
};

pub const Env = struct {
    name: S,
    value: union(enum) {
        Raw: S,
        Value: S,
        Secret: struct { name: S, key: S },
    },
};

pub const List = std.ArrayList(Env);

pub fn raw(name: S, value: S) Env {
    return .{ .name = name, .value = .{ .Raw = value } };
}

fn literal(name: S, value: S) Env {
    return .{ .name = name, .value = .{ .Value = value } };
}

fn secret(name: S, ref: V) !Env {
    return .{ .name = name, .value = .{ .Secret = .{
        .name = try required(ref, "name"),
        .key = try required(ref, "key"),
    } } };
}

pub fn registry(a: A, in: config.Inputs) !List {
    var env: List = .empty;
    try env.appendSlice(a, &.{ raw("HOME", "/tmp"), raw("DOCKER_CONFIG", config.registry_dir) });
    if (in.registry_ca) |ca| try env.append(a, literal("AIGO_REGISTRY_CA", ca));
    return env;
}

pub fn imageExport(a: A, env: *List, options: ImageExport) !void {
    if (options.gzip_level) |level| {
        try env.append(a, raw(ImageExport.gzip_env, try j.fmt(a, "{d}", .{level})));
    }
}

pub fn buildVariables(a: A, in: config.Inputs) ![]const Env {
    const variables = in.variables();
    const env = try a.alloc(Env, variables.len);
    for (variables, env) |variable, *entry| {
        const name = try required(variable, "name");
        if (std.ascii.isDigit(name[0]) or name.len > 128) return error.InvalidVariable;
        for (name) |c| if (c != '_' and !std.ascii.isAlphanumeric(c)) return error.InvalidVariable;
        const prefixed = try j.fmt(a, config.secret_prefix ++ "{s}", .{name});
        const from = j.get(variable, "valueFrom");
        entry.* = if (from == .null)
            raw(prefixed, j.str(variable, "value"))
        else
            try secret(prefixed, j.get(from, "secretKeyRef"));
    }
    return env;
}

fn exchange(a: A, env: *List, spec: V) !S {
    const url = try required(spec, "url");
    const subject = try required(spec, "subjectField");
    const fields = j.get(spec, "form");
    if (!std.mem.startsWith(u8, url, "https://") or j.get(fields, subject) != .null)
        return error.InvalidTokenExchange;
    var form = j.obj();
    for (try config.sortedKeys(a, fields)) |key| try j.put(a, &form, key, j.get(fields, key));
    try env.appendSlice(a, &.{
        literal("AIGO_TOKEN_EXCHANGE_URL", url),
        literal("AIGO_TOKEN_EXCHANGE_SUBJECT_FIELD", subject),
        literal("AIGO_TOKEN_EXCHANGE_FORM", try j.encode(a, form)),
        raw("AIGO_TOKEN_EXCHANGE_TOKEN_FILE", token_file),
    });
    return required(spec, "audience");
}

pub fn signIn(a: A, env: *List, model: V) !?ModelToken {
    const auth = j.get(model, "auth");
    const kind = j.str(auth, "type");
    const spec = j.get(auth, kind);
    if (j.eq(kind, "apiKey")) {
        try env.append(a, try secret("AIGO_MODEL_API_KEY", spec));
        return null;
    }
    const provider = j.str(model, "provider");
    const audience: S = if (j.eq(kind, "anthropicFederation") and j.eq(provider, "anthropic")) blk: {
        try env.appendSlice(a, &.{
            raw("ANTHROPIC_FEDERATION_RULE_ID", try required(spec, "federationRuleId")),
            raw("ANTHROPIC_ORGANIZATION_ID", try required(spec, "organizationId")),
            raw("ANTHROPIC_IDENTITY_TOKEN_FILE", token_file),
        });
        if (j.get(spec, "workspaceId") != .null)
            try env.append(a, raw("ANTHROPIC_WORKSPACE_ID", try required(spec, "workspaceId")));
        if (j.get(spec, "serviceAccountId") != .null)
            try env.append(a, raw("ANTHROPIC_SERVICE_ACCOUNT_ID", try required(spec, "serviceAccountId")));
        break :blk "https://api.anthropic.com";
    } else if (j.eq(kind, "openaiFederation") and j.eq(provider, "openai")) blk: {
        try env.appendSlice(a, &.{
            raw("OPENAI_IDENTITY_PROVIDER_ID", try required(spec, "identityProviderId")),
            raw("OPENAI_SERVICE_ACCOUNT_ID", try required(spec, "serviceAccountId")),
            raw("OPENAI_IDENTITY_TOKEN_FILE", token_file),
        });
        break :blk "https://api.openai.com/v1";
    } else if (j.eq(kind, "tokenExchange"))
        try exchange(a, env, spec)
    else
        return error.InvalidModelAuth;
    return .{ .service_account = try required(spec, "serviceAccountName"), .audience = audience };
}
