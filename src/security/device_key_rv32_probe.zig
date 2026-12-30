//! RV32 freestanding compile/size probe for P-256 device key operations.
//! Exports C-ABI roots so LLVM retains all code/tables without dead-code elimination.
const dk = @import("device_key.zig");

export fn nih_devkey_rv32_generate(seed: *const [32]u8, epoch: u32, out: *dk.KeyPair) callconv(.c) i32 {
    out.* = dk.KeyPair.generate(seed, epoch) catch return -1;
    return 0;
}

export fn nih_devkey_rv32_sign(kp: *const dk.KeyPair, msg: [*]const u8, msg_len: usize, noise: ?*const [32]u8, out_sig: *[64]u8) callconv(.c) i32 {
    const n: ?[32]u8 = if (noise) |p| p.* else null;
    out_sig.* = kp.sign(msg[0..msg_len], n) catch return -1;
    return 0;
}

export fn nih_devkey_rv32_verify(pub_sec1: *const [65]u8, msg: [*]const u8, msg_len: usize, sig: *const [64]u8) callconv(.c) i32 {
    dk.verify(pub_sec1, msg[0..msg_len], sig) catch return -1;
    return 0;
}

export fn nih_devkey_rv32_sign_auth(
    kp: *const dk.KeyPair,
    method: [*]const u8,
    method_len: usize,
    path: [*]const u8,
    path_len: usize,
    ts_unix: u64,
    body_sha256: *const [32]u8,
    noise: ?*const [32]u8,
    out_sig: *[64]u8,
) callconv(.c) i32 {
    const n: ?[32]u8 = if (noise) |p| p.* else null;
    out_sig.* = kp.signAuthRequest(method[0..method_len], path[0..path_len], ts_unix, body_sha256, n) catch return -1;
    return 0;
}

export fn nih_devkey_rv32_verify_auth(
    pub_sec1: *const [65]u8,
    method: [*]const u8,
    method_len: usize,
    path: [*]const u8,
    path_len: usize,
    ts_unix: u64,
    body_sha256: *const [32]u8,
    sig: *const [64]u8,
) callconv(.c) i32 {
    dk.verifyAuthRequest(pub_sec1, method[0..method_len], path[0..path_len], ts_unix, body_sha256, sig) catch return -1;
    return 0;
}

export fn nih_devkey_rv32_encode(kp: *const dk.KeyPair, out: *[dk.ascii_record_bytes]u8) callconv(.c) void {
    dk.encodeRecord(kp, out);
}

export fn nih_devkey_rv32_decode(encoded: [*]const u8, len: usize, out: *dk.KeyPair) callconv(.c) i32 {
    out.* = dk.decodeRecord(encoded[0..len]) catch return -1;
    return 0;
}

export fn nih_devkey_rv32_wipe(kp: *dk.KeyPair) callconv(.c) void {
    kp.wipe();
}
