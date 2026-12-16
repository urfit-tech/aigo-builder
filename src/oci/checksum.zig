const std = @import("std");
const builtin = @import("builtin");
const StdSha256 = std.crypto.hash.sha2.Sha256;
const arm_linux = builtin.cpu.arch == .aarch64 and builtin.os.tag == .linux;
const dispatch_sha = arm_linux and !builtin.cpu.has(.aarch64, .sha2);

fn hasArmFeature(mask: usize) bool {
    const caps = if (builtin.link_libc)
        std.c.getauxval(std.elf.AT.HWCAP)
    else
        std.os.linux.getauxval(std.elf.AT.HWCAP);
    return caps & mask == mask;
}

extern fn builderSha256Update(state: *StdSha256, bytes: [*]const u8, len: usize) void;

pub const Sha256 = struct {
    state: StdSha256 = .init(.{}),
    accelerated: bool,

    pub fn init() Sha256 {
        return .{ .accelerated = dispatch_sha and hasArmFeature(std.os.linux.HWCAP.ASIMD | std.os.linux.HWCAP.SHA2) };
    }

    pub fn update(self: *Sha256, bytes: []const u8) void {
        if (dispatch_sha and self.accelerated) {
            builderSha256Update(&self.state, bytes.ptr, bytes.len);
        } else {
            self.state.update(bytes);
        }
    }

    pub fn finalResult(self: *Sha256) [32]u8 {
        return self.state.finalResult();
    }
};

const arm_crc = builtin.cpu.arch == .aarch64 and builtin.cpu.has(.aarch64, .crc);

pub const Crc32 = struct {
    state: std.hash.Crc32 = .init(),
    accelerated: bool,

    pub fn init() Crc32 {
        return .{ .accelerated = arm_crc or (arm_linux and hasArmFeature(std.os.linux.HWCAP.CRC32)) };
    }

    pub fn update(self: *Crc32, bytes: []const u8) void {
        const end = bytes.len - bytes.len % 8;
        const words = std.mem.bytesAsSlice([8]u8, bytes[0..end]);
        var crc = self.state.crc;
        if ((arm_linux or arm_crc) and self.accelerated) {
            // Three independent CRC chains hide instruction latency. The first
            // starts at the running CRC and each following stripe starts at zero.
            const lane = stride / 8;
            var remaining = words;
            while (remaining.len >= 3 * lane) : (remaining = remaining[3 * lane ..]) {
                var b: u32 = 0;
                var c: u32 = 0;
                for (0..lane) |i| {
                    crc = extend(crc, &remaining[i]);
                    b = extend(b, &remaining[lane + i]);
                    c = extend(c, &remaining[2 * lane + i]);
                }
                crc = shift(shift(crc) ^ b) ^ c;
            }
            for (remaining) |*word| crc = extend(crc, word);
        } else {
            for (words) |*block| {
                const word = std.mem.readInt(u64, block, .little) ^ crc;
                crc = 0;
                inline for (0..8) |j| {
                    const byte: u8 = @truncate(word >> (j * 8));
                    crc ^= tables[7 - j][byte];
                }
            }
        }
        self.state.crc = crc;
        self.state.update(bytes[end..]);
    }

    fn extend(value: u32, block: *const [8]u8) u32 {
        const word = std.mem.readInt(u64, block, .little);
        return asm (
            \\.arch_extension crc
            \\crc32x %[result:w], %[value:w], %[word]
            : [result] "=r" (-> u32),
            : [value] "r" (value),
              [word] "r" (word),
        );
    }

    const stride = 1024;

    fn shift(crc: u32) u32 {
        var out: u32 = 0;
        inline for (0..4) |row| out ^= combine[row][@as(u8, @truncate(crc >> (row * 8)))];
        return out;
    }

    // Advancing a CRC by a stripe of zeros is linear over XOR. Build the
    // four byte tables from the 32 basis vectors using the IEEE polynomial.
    const combine = blk: {
        @setEvalBranchQuota(900000);
        var matrix: [4][256]u32 = undefined;
        for (&matrix, 0..) |*row, i| {
            row[0] = 0;
            for (0..8) |b| {
                var basis: std.hash.Crc32 = .{ .crc = @as(u32, 1) << (i * 8 + b) };
                basis.update(&@as([stride]u8, @splat(0)));
                const bit = 1 << b;
                for (0..bit) |n| row[n + bit] = row[n] ^ basis.crc;
            }
        }
        break :blk matrix;
    };

    pub fn final(self: *const Crc32) u32 {
        return self.state.final();
    }

    // Slicing by eight. Row n advances a byte's contribution past n more zero bytes.
    const tables = blk: {
        @setEvalBranchQuota(50000);
        var rows: [8][256]u32 = undefined;
        for (0..256) |byte| {
            var state: std.hash.Crc32 = .{ .crc = byte };
            for (&rows) |*row| {
                state.update(&.{0});
                row[byte] = state.crc;
            }
        }
        break :blk rows;
    };
};

test "streaming checksums match std across unaligned blocks, padding and tails" {
    var data: [4097]u8 = undefined;
    var random = std.Random.DefaultPrng.init(42);
    random.random().bytes(&data);
    for (0..130) |split| {
        for ([_]usize{ split, split + 1, split + 63, split + 64, data.len }) |len| {
            const bytes = data[0..len];
            var digest: [32]u8 = undefined;
            StdSha256.hash(bytes, &digest, .{});
            const checksum = std.hash.Crc32.hash(bytes);
            for ([_]bool{ false, true }) |fallback| {
                var sha = Sha256.init();
                var crc = Crc32.init();
                if (fallback) {
                    sha.accelerated = false;
                    crc.accelerated = false;
                }
                for ([_][]const u8{ bytes[0..split], &.{}, bytes[split..] }) |chunk| {
                    sha.update(chunk);
                    crc.update(chunk);
                }
                try std.testing.expectEqual(digest, sha.finalResult());
                try std.testing.expectEqual(checksum, crc.final());
            }
        }
    }
}

test "CRC chains combine across complete stripes and arbitrary split points" {
    var bytes: [128 * 1024 + 19]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(84);
    prng.random().bytes(&bytes);
    const want = std.hash.Crc32.hash(&bytes);
    for ([_]usize{ 3071, 3072, 3073, 16385, bytes.len }) |size| {
        var crc = Crc32.init();
        var blocks = std.mem.window(u8, &bytes, size, size);
        while (blocks.next()) |part| crc.update(part);
        try std.testing.expectEqual(want, crc.final());
    }
}
