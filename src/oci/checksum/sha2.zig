const std = @import("std");

// Keep safety traps without linking a second copy of the panic runtime.
pub const panic = std.debug.no_panic;

export fn builderSha256Update(state: *std.crypto.hash.sha2.Sha256, bytes: [*]const u8, len: usize) void {
    state.update(bytes[0..len]);
}
