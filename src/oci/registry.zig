const std = @import("std");
const j = @import("../json.zig");
const core = @import("../core.zig");
const http = @import("../http.zig");
const auth = @import("auth.zig");
const manifest = @import("manifest.zig");
const Sha256 = @import("checksum.zig").Sha256;
const Io = std.Io;
const mem = std.mem;
const A = j.A;
const S = j.S;
const Registry = @This();

pub const Options = struct {
    plain_http: bool = false,
    ca_pem: ?S = null,
    docker_config: ?S = null,
};

a: A,
transport: std.http.Client,
origin: S,
name: S,
ca: ?S,
credentials: auth.Credentials,
deadline: ?Io.Timestamp,

pub fn init(a: A, io: Io, opts: Options, repository: S, timed: bool) !Registry {
    const host, const name = mem.cutScalar(u8, repository, '/') orelse return error.InvalidRepository;
    if (host.len == 0 or mem.findAny(u8, host, "?#") != null) return error.InvalidRepository;
    var parts = mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or j.eq(part, ".") or j.eq(part, "..")) return error.InvalidRepository;
        for (part) |c| if (!nameChar(c)) return error.InvalidRepository;
    }
    const origin = try j.fmt(a, "{s}://{s}", .{ if (opts.plain_http) "http" else "https", host });
    _ = try originOf(origin);
    var transport = http.newClient(io);
    errdefer transport.deinit();
    if (!opts.plain_http) try http.configureRoots(&transport, .{ .ca_pem = opts.ca_pem });
    return .{
        .a = a,
        .transport = transport,
        .origin = origin,
        .name = name,
        .ca = opts.ca_pem,
        .credentials = try auth.Credentials.load(a, opts.docker_config, host),
        .deadline = if (timed) Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(60)) else null,
    };
}

pub fn deinit(self: *Registry) void {
    self.transport.deinit();
}

fn nameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-';
}

pub fn checkTag(tag: S) !void {
    if (tag.len == 0 or tag.len > 128 or tag[0] == '.' or tag[0] == '-') return error.InvalidTag;
    for (tag) |c| if (!nameChar(c)) return error.InvalidTag;
}

fn originOf(url: S) !S {
    for (url) |c| if (c <= 0x20 or c >= 0x7f or c == '\\' or c == '#') return error.InvalidRegistryUrl;
    const scheme, const rest = mem.cut(u8, url, "://") orelse return error.InvalidRegistryUrl;
    if (!j.eq(scheme, "http") and !j.eq(scheme, "https")) return error.InvalidRegistryUrl;
    const authority = rest[0 .. mem.findAny(u8, rest, "/?") orelse rest.len];
    if (authority.len == 0 or mem.findAny(u8, authority, "@%") != null) return error.InvalidRegistryUrl;
    const uri = std.Uri.parse(url) catch return error.InvalidRegistryUrl;
    if (uri.host == null or uri.host.?.isEmpty() or uri.user != null or uri.password != null or uri.port == 0)
        return error.InvalidRegistryUrl;
    return url[0 .. scheme.len + 3 + authority.len];
}

fn resolve(a: A, from: S, location: S) !S {
    if (mem.startsWith(u8, location, "//")) return error.InvalidRegistryUrl;
    const next = if (mem.startsWith(u8, location, "/"))
        try j.fmt(a, "{s}{s}", .{ try originOf(from), location })
    else
        location;
    _ = try originOf(next);
    if (mem.startsWith(u8, from, "https:") and !mem.startsWith(u8, next, "https:"))
        return error.RegistryDowngrade;
    return next;
}

fn uploadUrl(self: *const Registry, location: S, digest: S) !S {
    const url = try resolve(self.a, self.origin, location);
    if (!j.eq(try originOf(url), self.origin)) return error.ForeignUpload;
    const separator: S = if (mem.findScalar(u8, url, '?') == null) "?" else "&";
    return j.fmt(self.a, "{s}{s}digest={s}", .{ url, separator, try http.escape(self.a, digest) });
}

fn secondsLeft(self: *const Registry) !u32 {
    const end = self.deadline orelse return 30;
    const ns = Io.Timestamp.now(self.transport.io, .awake).durationTo(end).toNanoseconds();
    if (ns <= 0) return error.TimedOut;
    return @intCast(std.math.divCeil(i96, ns, std.time.ns_per_s) catch unreachable);
}

const Call = struct {
    method: std.http.Method = .GET,
    accept: ?S = null,
    content_type: ?S = null,
    body: ?S = null,
    max_bytes: usize = manifest.max_json,
    stream: ?http.Stream = null,
};

fn send(self: *Registry, url: S, call: Call, authorization: ?S) !http.Response {
    const io = self.transport.io;
    const transport = if (j.eq(try originOf(url), self.origin)) &self.transport else null;
    var headers: [4]http.Header = undefined;
    headers[0] = .{ .name = "User-Agent", .value = core.manager ++ "-job/" ++ core.version };
    var n: usize = 1;
    inline for (.{ "Accept", "Content-Type", "Authorization" }, .{ call.accept, call.content_type, authorization }) |name, value| {
        if (value) |v| {
            headers[n] = .{ .name = name, .value = v };
            n += 1;
        }
    }
    var retries: u8 = 0;
    while (true) {
        const response = http.requestWith(self.a, io, url, .{
            .method = call.method,
            .headers = headers[0..n],
            .body = call.body,
            .max_bytes = call.max_bytes,
            .timeout_seconds = try self.secondsLeft(),
            .ca_pem = self.ca,
            .stream = call.stream,
        }, transport) catch |err| switch (err) {
            error.ConnectionRefused, error.NetworkUnreachable, error.HostUnreachable, error.ConnectionTimedOut, error.TemporaryNameServerFailure => {
                if (retries == 30) return err;
                retries += 1;
                try Io.sleep(io, .fromSeconds(1), .awake);
                continue;
            },
            else => return err,
        };
        _ = try self.secondsLeft();
        return response;
    }
}

fn requestToken(self: *Registry, challenge: auth.Challenge, push: bool) !S {
    const realm_origin = try originOf(challenge.realm);
    if (!mem.startsWith(u8, realm_origin, "https:") and !j.eq(realm_origin, self.origin))
        return error.InsecureTokenRealm;
    const url = try challenge.url(self.a, self.name, push);
    const response = try self.send(url, .{ .max_bytes = 1 << 20 }, self.credentials.basic);
    if (!response.success()) return error.TokenRequestFailed;
    return auth.token(self.a, response.body);
}

fn authorized(self: *Registry, url: S, call: Call) !http.Response {
    if (!j.eq(try originOf(url), self.origin)) return error.ForeignRegistry;
    const response = try self.send(url, call, self.credentials.bearer orelse self.credentials.basic);
    if (response.status != 401 or self.credentials.bearer != null) return response;
    const challenge = auth.Challenge.parse(response.header("WWW-Authenticate") orelse return response) orelse return response;
    self.credentials.bearer = try self.requestToken(challenge, call.method != .GET);
    return self.send(url, call, self.credentials.bearer);
}

fn endpoint(self: *const Registry, kind: S, ref: S) !S {
    return j.fmt(self.a, "{s}/v2/{s}/{s}/{s}", .{ self.origin, self.name, kind, ref });
}

fn get(self: *Registry, kind: S, digest: S, call: Call) !S {
    if (!core.isDigest(digest)) return error.InvalidDigest;
    var url = try self.endpoint(kind, digest);
    var trusted = true;
    for (0..6) |_| {
        const response = if (trusted) try self.authorized(url, call) else try self.send(url, call, null);
        if (response.success()) return response.body;
        if (response.status < 300 or response.status >= 400) return error.RegistryRequestFailed;
        url = try resolve(self.a, url, response.header("Location") orelse return error.MissingLocation);
        trusted = trusted and j.eq(try originOf(url), self.origin);
    }
    return error.TooManyRedirects;
}

pub fn fetchJson(self: *Registry, digest: S, accept: ?S) !j.V {
    const kind: S = if (accept != null) "manifests" else "blobs";
    const body = try self.get(kind, digest, .{ .accept = accept });
    return manifest.verifiedJson(self.a, body, digest);
}

pub fn download(self: *Registry, layer: manifest.Descriptor, file: Io.File) !void {
    var staging = Staging{ .file = file, .layer = layer };
    _ = try self.get("blobs", layer.digest, .{
        .max_bytes = @min(manifest.max_json, layer.size),
        .stream = .{ .context = &staging, .read = Staging.receive },
    });
    if (!staging.verified) return error.LayerSizeMismatch;
}

const chunk_size = 128 << 10;
const Progress = [(manifest.max_layer + chunk_size - 1) / chunk_size]Io.Event;
const CheckResult = (Io.File.ReadPositionalError || Io.Cancelable || error{LayerSizeMismatch})![32]u8;

fn checkFile(io: Io, file: Io.File, size: usize, ready: *Progress) CheckResult {
    var hash = Sha256.init();
    var buffer: [chunk_size]u8 = undefined;
    var pos: usize = 0;
    while (pos < size) {
        const block = buffer[0..@min(size - pos, buffer.len)];
        try ready[pos / chunk_size].wait(io);
        if (try file.readPositionalAll(io, block, pos) != block.len) return error.LayerSizeMismatch;
        hash.update(block);
        pos += block.len;
    }
    return hash.finalResult();
}

const Staging = struct {
    file: Io.File,
    layer: manifest.Descriptor,
    verified: bool = false,

    fn receive(context: *anyopaque, io: Io, reader: *Io.Reader) !void {
        const self: *Staging = @ptrCast(@alignCast(context));
        const size = self.layer.size;
        if (size > manifest.max_layer) return error.LayerSizeMismatch;
        // The verifier reads only completed blocks. Its positional reads leave
        // the download's file offset untouched and require no second layer copy.
        var ready: Progress = @splat(.unset);
        var task: ?Io.Future(CheckResult) = if (size > chunk_size)
            io.concurrent(checkFile, .{ io, self.file, size, &ready }) catch null
        else
            null;
        defer if (task) |*t| {
            _ = t.cancel(io) catch {};
        };
        var buffer: [chunk_size]u8 = undefined;
        var pos: usize = 0;
        while (pos < size) {
            const bytes = buffer[0..@min(size - pos, buffer.len)];
            if (try reader.readSliceShort(bytes) != bytes.len) return error.LayerSizeMismatch;
            try self.file.writeStreamingAll(io, bytes);
            ready[pos / chunk_size].set(io);
            pos += bytes.len;
        }
        if (reader.takeByte()) |_| return error.StreamTooLong else |err| if (err != error.EndOfStream) return err;
        if (try self.file.length(io) != size) return error.LayerSizeMismatch;
        const digest = if (task) |*t| try t.await(io) else try checkFile(io, self.file, size, &ready);
        const hex = std.fmt.bytesToHex(digest, .lower);
        if (!core.isDigest(self.layer.digest) or !j.eq(&hex, self.layer.digest[7..])) return error.LayerDigestMismatch;
        self.verified = true;
    }
};

fn put(self: *Registry, url: S, media_type: S, body: S) !void {
    const response = try self.authorized(url, .{ .method = .PUT, .content_type = media_type, .body = body });
    if (response.status != 201) return error.RegistryUploadFailed;
}

fn pushBlob(self: *Registry, media_type: S, bytes: S) !manifest.Descriptor {
    const start = try self.endpoint("blobs", "uploads/");
    const response = try self.authorized(start, .{ .method = .POST, .body = "" });
    if (response.status != 202) return error.RegistryUploadFailed;
    const location = response.header("Location") orelse return error.MissingLocation;
    const descriptor = try manifest.Descriptor.init(self.a, media_type, bytes);
    const url = try self.uploadUrl(location, descriptor.digest);
    try self.put(url, "application/octet-stream", bytes);
    return descriptor;
}

pub fn pushPlan(self: *Registry, tag: S, packed_plan: S) !S {
    const config = try self.pushBlob(manifest.empty_type, "{}");
    const layer = try self.pushBlob(manifest.layer_type, packed_plan);
    const wire = try manifest.encodePlan(self.a, config, layer);
    try self.put(try self.endpoint("manifests", tag), manifest.manifest_type, wire);
    return core.sha256(self.a, wire);
}

test "redirects preserve HTTPS and upload locations require exact origin" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var registry = try init(a, t.io, .{}, "registry.test:5000/team/build", true);
    defer registry.deinit();
    try t.expectEqualStrings("https://registry.test:5000/upload?id=123&digest=sha256%3Aabc", try registry.uploadUrl("/upload?id=123", "sha256:abc"));
    try t.expectEqualStrings("https://storage.test/data", try resolve(a, "https://storage.test/a", "/data"));
    try t.expectError(error.RegistryDowngrade, resolve(a, registry.origin, "http://storage.test/data"));
    for ([_]S{ "https://registry.test:5001/x", "https://registry.test/x", "https://other.test/" }) |foreign|
        try t.expectError(error.ForeignUpload, registry.uploadUrl(foreign, "digest"));
    for ([_]S{ "//other.test/x", "https://registry.test:5000@other.test/x", "/bad#fragment", "file:///etc", "/x\r\n", "/\\x" }) |bad|
        try t.expectError(error.InvalidRegistryUrl, registry.uploadUrl(bad, "digest"));
    try t.expectError(error.InsecureTokenRealm, registry.requestToken(.{ .realm = "http://auth.test/token", .service = null }, false));
    try t.expectError(error.InvalidTag, checkTag("tag?x"));
    try t.expectError(error.InvalidRepository, init(a, t.io, .{}, "registry.test/../x", false));
    try t.expectError(error.InvalidRegistryUrl, init(a, t.io, .{}, "user@registry.test/x", false));
}

test "staged layers require the exact declared size and SHA-256 before extraction" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const a = arena.allocator();
    const layer = try manifest.Descriptor.init(a, manifest.layer_type, "blob");
    for ([_]S{ "", "BLOB", "blobx", "blob" }, [_]?anyerror{
        error.LayerSizeMismatch, error.LayerDigestMismatch, error.StreamTooLong, null,
    }) |bytes, failure| {
        const file = try tmp.dir.createFile(t.io, "layer", .{ .read = true });
        defer file.close(t.io);
        var input = Io.Reader.fixed(bytes);
        var staging = Staging{ .file = file, .layer = layer };
        if (failure) |err| {
            try t.expectError(err, Staging.receive(&staging, t.io, &input));
            try t.expect(!staging.verified);
        } else {
            try Staging.receive(&staging, t.io, &input);
            try t.expect(staging.verified);
        }
        try t.expect(try file.length(t.io) <= layer.size);
    }
}

test "streaming layer digest and file contents span several buffers" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "layer", .{ .read = true });
    defer file.close(t.io);
    const data = try a.alloc(u8, 512 * 1024 + 73);
    var prng = std.Random.DefaultPrng.init(31);
    prng.random().bytes(data);
    var input = Io.Reader.fixed(data);
    var staging = Staging{ .file = file, .layer = try manifest.Descriptor.init(a, manifest.layer_type, data) };
    try Staging.receive(&staging, t.io, &input);
    try t.expect(staging.verified);
    const saved = try a.alloc(u8, data.len);
    try t.expectEqual(data.len, try file.readPositionalAll(t.io, saved, 0));
    try t.expectEqualSlices(u8, data, saved);
    const short = try tmp.dir.createFile(t.io, "short", .{ .read = true });
    defer short.close(t.io);
    var truncated = Io.Reader.fixed(data[0 .. data.len - 1]);
    var incomplete = Staging{ .file = short, .layer = staging.layer };
    try t.expectError(error.LayerSizeMismatch, Staging.receive(&incomplete, t.io, &truncated));
    try t.expect(!incomplete.verified);
}
