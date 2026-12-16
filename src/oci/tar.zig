//! Streaming gzip tar reader. std.tar.Iterator omits hard links and contiguous files.
const std = @import("std");
const j = @import("../json.zig");
const S = j.S;
const mem = std.mem;
const Io = std.Io;
const Crc32 = @import("checksum.zig").Crc32;
const Tar = @This();
const PathBuffer = [Io.Dir.max_path_bytes]u8;

gzip: @import("gzip.zig"),
checksum: Crc32,
member_size: u32 = 0,
left: usize,
name: PathBuffer = undefined,
link: PathBuffer = undefined,
scratch: [16384]u8 = undefined,

pub fn init(input: *Io.Reader, window: []u8, limit: usize) Tar {
    return .{ .gzip = .init(input, window), .checksum = .init(), .left = limit };
}

fn take(self: *Tar, remaining: usize) !S {
    while (true) {
        const chunk = try self.gzip.take(remaining);
        if (chunk.len > 0) {
            if (chunk.len > self.left) return error.UnpackLimitExceeded;
            self.left -= chunk.len;
            self.checksum.update(chunk);
            self.member_size +%= @truncate(chunk.len);
            return chunk;
        }
        const footer = self.gzip.decoder.container_metadata.gzip;
        if (footer.crc != self.checksum.final()) return error.WrongGzipChecksum;
        if (footer.count != self.member_size) return error.WrongGzipSize;
        const input = self.gzip.decoder.input;
        _ = input.peekByte() catch |err| switch (err) {
            error.EndOfStream => return "",
            else => return err,
        };
        self.gzip = .init(input, self.gzip.out.buffer);
        self.checksum = .init();
        self.member_size = 0;
    }
}

fn read(self: *Tar, bytes: []u8) !usize {
    var pos: usize = 0;
    while (pos < bytes.len) {
        const chunk = try self.take(bytes.len - pos);
        if (chunk.len == 0) break;
        @memcpy(bytes[pos..][0..chunk.len], chunk);
        pos += chunk.len;
    }
    return pos;
}

fn exact(self: *Tar, bytes: []u8) !void {
    if (try self.read(bytes) != bytes.len) return error.TruncatedTar;
}

pub fn copy(self: *Tar, size: usize, out: ?*Io.Writer) !void {
    var remaining = size;
    while (remaining > 0) {
        const chunk = try self.take(remaining);
        if (chunk.len == 0) return error.TruncatedTar;
        if (out) |writer| try writer.writeAll(chunk);
        remaining -= chunk.len;
    }
}

pub fn padding(self: *Tar, size: usize) !void {
    try self.copy((512 - size % 512) % 512, null);
}

fn octal(field: S) !usize {
    const digits = mem.trim(u8, field, " \x00");
    if (digits.len == 0) return 0;
    for (digits) |c| if (c < '0' or c > '7') return error.InvalidTarNumber;
    return std.fmt.parseUnsigned(usize, digits, 8) catch return error.InvalidTarNumber;
}

fn headerSize(field: *const [12]u8) !usize {
    if (field[0] != 0x80) return octal(field);
    if (!mem.allEqual(u8, field[1..4], 0)) return error.InvalidTarNumber;
    return std.math.cast(usize, mem.readInt(u64, field[4..12], .big)) orelse error.InvalidTarNumber;
}

fn checkHeader(header: *const [512]u8) !void {
    var sum: usize = 8 * ' ';
    for (header[0..148]) |c| sum += c;
    for (header[156..]) |c| sum += c;
    if (sum != try octal(header[148..156])) return error.InvalidTarChecksum;
}

fn headerName(self: *Tar, header: *const [512]u8) !S {
    const name = mem.sliceTo(header[0..100], 0);
    const prefix = mem.sliceTo(header[345..500], 0);
    if (prefix.len != 0 and j.eq(header[257..263], "ustar\x00"))
        return std.fmt.bufPrint(&self.name, "{s}/{s}", .{ prefix, name });
    @memcpy(self.name[0..name.len], name);
    return self.name[0..name.len];
}

fn longName(self: *Tar, dst: *PathBuffer, size: usize) !S {
    if (size > dst.len) return error.NameTooLong;
    try self.exact(dst[0..size]);
    const name = mem.trimEnd(u8, dst[0..size], "\x00");
    if (mem.findScalar(u8, name, 0) != null) return error.InvalidTarName;
    return name;
}

const Extended = struct {
    name: ?S = null,
    link: ?S = null,
    size: ?usize = null,
};

fn decimal(text: S) !usize {
    for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidPaxRecord;
    return std.fmt.parseUnsigned(usize, text, 10) catch return error.InvalidPaxRecord;
}

fn pax(self: *Tar, size: usize, ext: *Extended) !void {
    var left = size;
    while (left > 0) {
        var digits: [20]u8 = undefined;
        var i: usize = 0;
        while (true) : (i += 1) {
            if (i == digits.len or i == left) return error.InvalidPaxRecord;
            try self.exact(digits[i..][0..1]);
            if (digits[i] == ' ') break;
        }
        const length = try decimal(digits[0..i]);
        if (length > left or length < i + 4) return error.InvalidPaxRecord;
        left -= length;
        const bytes = length - i - 1;
        const record = self.scratch[0..@min(bytes, self.scratch.len)];
        try self.exact(record);
        if (bytes > record.len) {
            for ([_]S{ "path=", "linkpath=", "size=" }) |field| {
                if (mem.startsWith(u8, record, field)) return error.InvalidPaxRecord;
            }
            try self.copy(bytes - record.len, null);
            continue;
        }
        if (record[record.len - 1] != '\n') return error.InvalidPaxRecord;
        const key, const value = mem.cutScalar(u8, record[0 .. record.len - 1], '=') orelse return error.InvalidPaxRecord;
        if (j.eq(key, "size")) {
            ext.size = try decimal(value);
        } else if (j.eq(key, "path") or j.eq(key, "linkpath")) {
            if (value.len > self.name.len or mem.findScalar(u8, value, 0) != null) return error.InvalidTarName;
            const is_name = j.eq(key, "path");
            const dst = if (is_name) &self.name else &self.link;
            @memcpy(dst[0..value.len], value);
            if (is_name) ext.name = dst[0..value.len] else ext.link = dst[0..value.len];
        }
    }
}

pub const Entry = struct {
    name: S,
    link: S,
    size: usize,
    executable: bool,
    kind: enum { file, directory, symlink, hardlink, skip },
};

pub fn next(self: *Tar) !?Entry {
    var ext: Extended = .{};
    var header: [512]u8 = undefined;
    while (true) {
        const n = try self.read(&header);
        if (n == 0) return null;
        if (n != header.len) return error.TruncatedTar;
        if (mem.allEqual(u8, &header, 0)) {
            // Include end markers and all later gzip members in the byte and CRC checks.
            while ((try self.take(std.math.maxInt(usize))).len != 0) {}
            return null;
        }
        try checkHeader(&header);
        const size = try headerSize(header[124..136]);
        const flag = header[156];
        switch (flag) {
            'L' => ext.name = try self.longName(&self.name, size),
            'K' => ext.link = try self.longName(&self.link, size),
            'x' => try self.pax(size, &ext),
            'g' => try self.copy(size, null),
            else => {
                // GNU sparse entries may have extra descriptor blocks before the stored data.
                if (flag == 'S') {
                    var extended = header[482] != 0;
                    while (extended) {
                        try self.exact(self.scratch[0..512]);
                        extended = self.scratch[504] != 0;
                    }
                }
                const name = ext.name orelse try self.headerName(&header);
                const link = ext.link orelse blk: {
                    const raw = mem.sliceTo(header[157..257], 0);
                    @memcpy(self.link[0..raw.len], raw);
                    break :blk self.link[0..raw.len];
                };
                return .{
                    .name = name,
                    .link = link,
                    .size = ext.size orelse size,
                    .executable = (octal(header[100..108]) catch 0) & 0o111 != 0,
                    .kind = switch (flag) {
                        0, '0', '7' => .file,
                        '1' => .hardlink,
                        '2' => .symlink,
                        '5' => .directory,
                        else => .skip,
                    },
                };
            },
        }
        try self.padding(size);
    }
}
