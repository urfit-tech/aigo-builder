//! Streaming gzip with a bounded history window. The standard decoder handles
//! member headers, Huffman trees, stored and fixed blocks, and short reads.
const std = @import("std");
const Io = std.Io;
const flate = std.compress.flate;
const Gzip = @This();
const max_match = 258;
const lookahead = @sizeOf(u64);

decoder: flate.Decompress,
out: Io.Writer,
start: usize = 0,

pub fn init(input: *Io.Reader, window: []u8) Gzip {
    std.debug.assert(window.len >= flate.max_window_len);
    return .{ .decoder = .init(input, .gzip, &.{}), .out = .fixed(window) };
}

pub fn take(self: *Gzip, limit: usize) ![]const u8 {
    if (self.start == self.out.end) try self.fill();
    const end = @min(self.out.end - self.start, limit) + self.start;
    defer self.start = end;
    return self.out.buffer[self.start..end];
}

// A single iteration can emit one literal followed by a full match.
fn hasRoom(w: *const Io.Writer) bool {
    return w.buffer.len - w.end >= 1 + max_match;
}

fn fill(self: *Gzip) !void {
    const w = &self.out;
    const d = &self.decoder;
    const window = w.buffer;
    if (w.end > flate.history_len) {
        @memmove(window[0..flate.history_len], window[w.end - flate.history_len .. w.end]);
        w.end = flate.history_len;
    }
    self.start = w.end;
    while (hasRoom(w) and d.state != .end) {
        const dynamic = switch (d.state) {
            .dynamic_block, .dynamic_block_literal, .dynamic_block_match => true,
            else => false,
        };
        if (dynamic and d.input.bufferedLen() >= lookahead) {
            try decode(d, w);
        } else {
            // Give the standard decoder a short prefix to parse a new block.
            const n = switch (d.state) {
                .stored_block, .fixed_block_match, .fixed_block_literal, .fixed_block => window.len - w.end,
                else => @min(128, window.len - w.end),
            };
            w.buffer = window[0 .. w.end + n];
            defer w.buffer = window;
            _ = d.reader.stream(w, .limited(n)) catch return d.err orelse error.InvalidGzip;
        }
    }
}

fn copyMatch(w: *Io.Writer, len: usize, dist: usize) !void {
    if (dist > w.end) return error.InvalidMatch;
    const to = w.buffer[w.end..][0..len];
    const from = w.buffer[w.end - dist ..][0..len];
    if (dist >= len) {
        @memcpy(to, from);
    } else if (dist == 1) {
        @memset(to, from[0]);
    } else {
        for (to, from) |*dest, byte| dest.* = byte;
    }
    w.end += len;
}

// RFC 1951 section 3.2.5, before adding the extra bits of each code.
const lengths = [_]u16{
    3,   4,   5,   6,   7,   8,  9,  10,
    11,  13,  15,  17,  19,  23, 27, 31,
    35,  43,  51,  59,  67,  83, 99, 115,
    131, 163, 195, 227, 258,
};
const distances = [_]u16{
    1,    2,    3,    4,     5,     7,     9,    13,
    17,   25,   33,   49,    65,    97,    129,  193,
    257,  385,  513,  769,   1025,  1537,  2049, 3073,
    4097, 6145, 8193, 12289, 16385, 24577,
};

fn extra(bits: u64, count: u4) u16 {
    return @as(u16, @truncate(bits)) & ((@as(u16, 1) << count) - 1);
}

fn decode(d: *flate.Decompress, w: *Io.Writer) !void {
    switch (d.state) {
        .dynamic_block_literal => |b| {
            w.buffer[w.end] = b;
            w.end += 1;
        },
        .dynamic_block_match => |m| try copyMatch(w, m.length, m.distance),
        .dynamic_block => {},
        else => unreachable,
    }
    d.state = .dynamic_block;
    const input = d.input.buffered();
    var pos: usize = d.consumed_bits;
    while (hasRoom(w) and pos / 8 <= input.len - lookahead) {
        var bits = std.mem.readInt(u64, input[pos / 8 ..][0..lookahead], .little) >> @as(u3, @truncate(pos));
        var sym = try d.lit_dec.find(@intCast(bits & 0x7fff));
        pos += sym.code_bits;
        if (sym.value < 256) {
            w.buffer[w.end] = @intCast(sym.value);
            w.end += 1;
            if (sym.code_bits > 9) continue;
            // Even after a nine-bit literal there are at least 48 bits left.
            bits >>= sym.code_bits;
            sym = try d.lit_dec.find(@intCast(bits & 0x7fff));
            pos += sym.code_bits;
            if (sym.value < 256) {
                w.buffer[w.end] = @intCast(sym.value);
                w.end += 1;
                continue;
            }
        }
        if (sym.value == 256) {
            d.state = if (d.final_block) .protocol_footer else .block_header;
            break;
        }
        const length_code = sym.value - 257;
        if (length_code >= lengths.len) return error.InvalidCode;
        const length_bits: u4 = if (length_code == 28) 0 else @intCast((length_code / 4) -| 1);
        bits >>= sym.code_bits;
        const len = lengths[length_code] + extra(bits, length_bits);
        bits >>= length_bits;
        pos += length_bits;

        const distance = try d.dst_dec.find(@intCast(bits & 0x7fff));
        if (distance.value >= distances.len) return error.InvalidCode;
        const distance_bits: u4 = @intCast((distance.value / 2) -| 1);
        const dist = distances[distance.value] + extra(bits >> distance.code_bits, distance_bits);
        pos += @as(usize, distance.code_bits) + distance_bits;
        try copyMatch(w, len, dist);
    }
    d.input.toss(pos / 8);
    d.consumed_bits = @truncate(pos);
}

test "a literal followed by the longest match requires 259 bytes of space" {
    var window: [flate.max_window_len]u8 = undefined;
    var output = Io.Writer.fixed(&window);
    output.end = window.len - 259;
    try std.testing.expect(hasRoom(&output));
    output.end += 1;
    try std.testing.expect(!hasRoom(&output));
    output.end -= 1;
    try output.writeByte('a');
    try copyMatch(&output, max_match, 1);
    try std.testing.expectEqual(window.len, output.end);
    try std.testing.expect(std.mem.allEqual(u8, window[window.len - 259 ..], 'a'));
}
