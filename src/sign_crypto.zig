//! Ed25519 keys and detached signatures, from `std.crypto.sign.Ed25519`.
//!
//! Keys and signatures use libsodium's encodings, which mere used before:
//! a 32-byte public key, a 64-byte secret key holding the seed followed by
//! the public key, and a 64-byte signature.

const std = @import("std");
const errors = @import("errors.zig");
const path = @import("path.zig");

const Ed25519 = std.crypto.sign.Ed25519;
const Curve = Ed25519.Curve;

pub const public_key_len = Ed25519.PublicKey.encoded_length;
pub const secret_key_len = Ed25519.SecretKey.encoded_length;
pub const signature_len = Ed25519.Signature.encoded_length;
pub const seed_len = Ed25519.KeyPair.seed_length;

const Std = errors.StandardErrors;
pub const CryptoError = Std.InvalidInput || error{
    CryptoFailed,
};

pub const Keypair = struct {
    public: [public_key_len]u8,
    secret: [secret_key_len]u8,
};

fn fromStd(kp: Ed25519.KeyPair) Keypair {
    return .{ .public = kp.public_key.toBytes(), .secret = kp.secret_key.toBytes() };
}

pub fn genKeypair() CryptoError!Keypair {
    return fromStd(Ed25519.KeyPair.generate(path.currentIo()));
}

pub fn deriveKeypairFromSeed(seed: []const u8) CryptoError!Keypair {
    if (seed.len != seed_len) return CryptoError.InvalidInput;
    const kp = Ed25519.KeyPair.generateDeterministic(seed[0..seed_len].*) catch |err| switch (err) {
        error.IdentityElement => return CryptoError.InvalidInput,
    };
    return fromStd(kp);
}

/// Sign `msg` with a seed-then-public-key secret key. The public half must be
/// the one the seed derives; a mismatched key is refused rather than used.
pub fn signDetached(secret_key: []const u8, msg: []const u8) CryptoError![signature_len]u8 {
    if (secret_key.len != secret_key_len) return CryptoError.InvalidInput;
    const kp = Ed25519.KeyPair.generateDeterministic(secret_key[0..seed_len].*) catch |err| switch (err) {
        error.IdentityElement => return CryptoError.InvalidInput,
    };
    if (!std.mem.eql(u8, &kp.public_key.toBytes(), secret_key[seed_len..])) return CryptoError.InvalidInput;
    const signature = kp.sign(msg, null) catch |err| switch (err) {
        error.IdentityElement, error.NonCanonical, error.KeyMismatch, error.WeakPublicKey => return CryptoError.CryptoFailed,
    };
    return signature.toBytes();
}

/// Whether `sig` is a valid signature of `msg` by `public_key`. As with
/// libsodium, verification is cofactorless and rejects non-canonical
/// encodings and small-order public keys and R values.
pub fn verifyDetached(public_key: []const u8, msg: []const u8, sig: []const u8) CryptoError!bool {
    if (public_key.len != public_key_len) return CryptoError.InvalidInput;
    if (sig.len != signature_len) return CryptoError.CryptoFailed;
    if (hasSmallOrder(public_key[0..32].*) or hasSmallOrder(sig[0..32].*)) return false;
    const key = Ed25519.PublicKey.fromBytes(public_key[0..public_key_len].*) catch return false;
    const signature = Ed25519.Signature.fromBytes(sig[0..signature_len].*);
    signature.verifyStrict(msg, key) catch return false;
    return true;
}

/// True for an encoding that is not a point, or a point of order 1, 2, 4 or 8.
fn hasSmallOrder(encoded: [32]u8) bool {
    const point = Curve.fromBytes(encoded) catch return true;
    point.rejectLowOrder() catch return true;
    return false;
}

test "sign_crypto: genKeypair, signDetached and verifyDetached" {
    const testing = std.testing;

    const kp = try genKeypair();
    const msg = "unit-test-message";

    const sig = try signDetached(kp.secret[0..], msg);
    const ok = try verifyDetached(kp.public[0..], msg, sig[0..]);
    try testing.expect(ok);
}

test "sign_crypto: signDetached rejects invalid secret key length" {
    const testing = std.testing;
    var short: [1]u8 = undefined;
    try testing.expectError(CryptoError.InvalidInput, signDetached(short[0..], "x"));
}

test "sign_crypto: deriveKeypairFromSeed matches generated secret seed" {
    const testing = std.testing;

    const kp = try genKeypair();
    const derived = try deriveKeypairFromSeed(kp.secret[0..seed_len]);

    try testing.expectEqualSlices(u8, kp.public[0..], derived.public[0..]);
    try testing.expectEqualSlices(u8, kp.secret[0..], derived.secret[0..]);
}

test "sign_crypto: verifyDetached rejects invalid public key and signature lengths" {
    const testing = std.testing;

    // invalid public key length
    var pub_short: [1]u8 = undefined;
    try testing.expectError(CryptoError.InvalidInput, verifyDetached(pub_short[0..], "m", pub_short[0..]));

    // invalid signature length
    var sig_short: [1]u8 = undefined;
    // Generate a valid keypair to supply a valid public key for this subcase
    const kp = try genKeypair();
    try testing.expectError(CryptoError.CryptoFailed, verifyDetached(kp.public[0..], "m", sig_short[0..]));
}

test "sign_crypto: rfc8032 ed25519 test vector 1 (empty message)" {
    const testing = std.testing;
    // RFC8032 test vector 1
    const seed_hex = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60";
    const pub_hex = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a";
    const sig_hex = "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155" ++
        "5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b";

    var seed: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&seed, seed_hex);
    var pub_key: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&pub_key, pub_hex);
    var expected_sig: [signature_len]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected_sig, sig_hex);

    // Construct libsodium-style secret key as seed||pub
    var secret: [secret_key_len]u8 = undefined;
    std.mem.copyForwards(u8, secret[0..32], seed[0..]);
    std.mem.copyForwards(u8, secret[32 .. 32 + pub_key.len], pub_key[0..]);

    const msg: []const u8 = "";

    const sig = try signDetached(secret[0..], msg);
    try testing.expectEqualSlices(u8, &expected_sig, &sig);

    const ok = try verifyDetached(pub_key[0..], msg, sig[0..]);
    try testing.expect(ok);
}

// Behaviour pinned while libsodium was the implementation, so a replacement
// can be checked against it: verification must reject everything below.

/// The order of the Ed25519 base point, little-endian.
const group_order_le = [32]u8{
    0xed, 0xd3, 0xf5, 0x5c, 0x1a, 0x63, 0x12, 0x58, 0xd6, 0x9c, 0xf7, 0xa2, 0xde, 0xf9, 0xde, 0x14,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10,
};

/// Point encodings of order 2 and 8, which a verifier must not accept as a
/// public key or as R.
const small_order_points = [_][32]u8{
    .{ 0xec, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f },
    .{ 0x26, 0xe8, 0x95, 0x8f, 0xc2, 0xb2, 0x27, 0xb0, 0x45, 0xc3, 0xf4, 0x89, 0xf2, 0xef, 0x98, 0xf0, 0xd5, 0xdf, 0xac, 0x05, 0xd3, 0xc6, 0x33, 0x39, 0xb1, 0x38, 0x02, 0x88, 0x6d, 0x53, 0xfc, 0x05 },
};

fn testKeypair() !struct { public: [32]u8, secret: [64]u8 } {
    var seed: [32]u8 = undefined;
    for (&seed, 0..) |*b, i| b.* = @intCast(i * 7 + 3);
    const kp = try deriveKeypairFromSeed(&seed);
    return .{ .public = kp.public, .secret = kp.secret };
}

test "sign_crypto: signatures from a seed are deterministic and verify" {
    const kp = try testKeypair();
    const a = try signDetached(&kp.secret, "repository metadata");
    const b = try signDetached(&kp.secret, "repository metadata");
    try std.testing.expectEqualSlices(u8, &a, &b);
    try std.testing.expect(try verifyDetached(&kp.public, "repository metadata", &a));
    try std.testing.expect(!try verifyDetached(&kp.public, "repository metadatA", &a));
}

test "sign_crypto: verifyDetached rejects a non-canonical S" {
    const kp = try testKeypair();
    var sig = try signDetached(&kp.secret, "m");
    // S + L is the same scalar modulo L but not its canonical encoding.
    var carry: u16 = 0;
    for (sig[32..], group_order_le) |*byte, l| {
        const sum = @as(u16, byte.*) + l + carry;
        byte.* = @truncate(sum);
        carry = sum >> 8;
    }
    try std.testing.expect(!try verifyDetached(&kp.public, "m", &sig));
}

test "sign_crypto: verifyDetached rejects small-order public keys and R" {
    const kp = try testKeypair();
    const sig = try signDetached(&kp.secret, "m");
    for (small_order_points) |point| {
        try std.testing.expect(!try verifyDetached(&point, "m", &sig));

        var small_r = sig;
        @memcpy(small_r[0..32], &point);
        try std.testing.expect(!try verifyDetached(&kp.public, "m", &small_r));

        var zero_s = small_r;
        @memset(zero_s[32..], 0);
        try std.testing.expect(!try verifyDetached(&point, "m", &zero_s));
    }
}

test "sign_crypto: signatures match those libsodium produced" {
    // Made by libsodium 1.0.21's crypto_sign_detached for testKeypair(), before
    // the switch to std.crypto: keys and signatures must carry over unchanged.
    const kp = try testKeypair();
    var expected_public: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected_public, "755c4cb9256ca7cdc4acfdc6cfeeda849017e5b9f9514e99191bd67e0b0d4276");
    var expected_sig: [64]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected_sig, "72a3d0ba80a32663a17e6c59aa8974b17d718e7fef978a8c3c5aa1b003229df8bd0e43fc6958e4f03c3b2d5406656a185bfc366eeb521eb7c68b867cef20b203");
    try std.testing.expectEqualSlices(u8, &expected_public, &kp.public);
    const sig = try signDetached(&kp.secret, "repository metadata");
    try std.testing.expectEqualSlices(u8, &expected_sig, &sig);
    try std.testing.expect(try verifyDetached(&expected_public, "repository metadata", &expected_sig));
}
