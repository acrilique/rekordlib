// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

//! PBKDF2-HMAC (RFC 8018) for the OneLibrary key derivation.
//!
//! `std.crypto.pwhash.pbkdf2` keys the HMAC again in every round, four
//! hash compressions where two do: the key's inner and outer pads are
//! the same blocks each time. This one hashes each pad once and resumes
//! from the two saved states, which halves the 256000 rounds an open of
//! `exportLibrary.db` costs.
//!
//! `src/pbkdf2_object.zig` wraps it for the build, which compiles it
//! optimized whatever the mode of the library around it.

const std = @import("std");

/// Fills `dk` with the key PBKDF2-HMAC-`Hash` derives from `password`
/// and `salt` in `rounds` rounds. `rounds` must be at least 1, and `dk`
/// shorter than 2^32 - 1 blocks of `Hash.digest_length`.
pub fn pbkdf2(comptime Hash: type, dk: []u8, password: []const u8, salt: []const u8, rounds: u32) void {
    const h_len = Hash.digest_length;
    std.debug.assert(rounds >= 1);
    std.debug.assert(dk.len / h_len < std.math.maxInt(u32));

    // HMAC's key block: the key zero-padded, or its hash when longer.
    var key: [Hash.block_length]u8 = @splat(0);
    if (password.len > key.len)
        Hash.hash(password, key[0..h_len], .{})
    else
        @memcpy(key[0..password.len], password);

    var pad: [Hash.block_length]u8 = undefined;
    for (&pad, key) |*p, k| p.* = k ^ 0x36;
    var inner = Hash.init(.{});
    inner.update(&pad);
    for (&pad, key) |*p, k| p.* = k ^ 0x5c;
    var outer = Hash.init(.{});
    outer.update(&pad);

    var block: u32 = 1;
    var off: usize = 0;
    while (off < dk.len) : (block += 1) {
        // U_1 = HMAC(password, salt || INT(block))
        var u: [h_len]u8 = undefined;
        var h = inner;
        h.update(salt);
        h.update(&std.mem.toBytes(std.mem.nativeToBig(u32, block)));
        h.final(&u);
        h = outer;
        h.update(&u);
        h.final(&u);

        // T = U_1 ^ U_2 ^ ... ^ U_rounds, U_n = HMAC(password, U_{n-1})
        var t = u;
        var round: u32 = 1;
        while (round < rounds) : (round += 1) {
            h = inner;
            h.update(&u);
            h.final(&u);
            h = outer;
            h.update(&u);
            h.final(&u);
            for (&t, u) |*a, b| a.* ^= b;
        }

        const n = @min(h_len, dk.len - off);
        @memcpy(dk[off..][0..n], t[0..n]);
        off += n;
    }
}

const testing = std.testing;
const Sha1 = std.crypto.hash.Sha1;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Sha512 = std.crypto.hash.sha2.Sha512;

fn hex(comptime s: []const u8) [s.len / 2]u8 {
    var out: [s.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, s) catch unreachable;
    return out;
}

test "RFC 6070 PBKDF2-HMAC-SHA1 vectors" {
    var dk: [20]u8 = undefined;
    pbkdf2(Sha1, &dk, "password", "salt", 1);
    try testing.expectEqualSlices(u8, &hex("0c60c80f961f0e71f3a9b524af6012062fe037a6"), &dk);
    pbkdf2(Sha1, &dk, "password", "salt", 2);
    try testing.expectEqualSlices(u8, &hex("ea6c014dc72d6f8ccd1ed92ace1d41f0d8de8957"), &dk);
    pbkdf2(Sha1, &dk, "password", "salt", 4096);
    try testing.expectEqualSlices(u8, &hex("4b007901b765489abead49d926f721d065a429c1"), &dk);

    // more than one block of output, and a salt with a NUL in it
    var long: [25]u8 = undefined;
    pbkdf2(Sha1, &long, "passwordPASSWORDpassword", "saltSALTsaltSALTsaltSALTsaltSALTsalt", 4096);
    try testing.expectEqualSlices(u8, &hex("3d2eec4fe41c849b80c8d83662c0e44a8b291a964cf2f07038"), &long);
    var short: [16]u8 = undefined;
    pbkdf2(Sha1, &short, "pass\x00word", "sa\x00lt", 4096);
    try testing.expectEqualSlices(u8, &hex("56fa6aa75548099dcc37d7f03425e0c3"), &short);
}

test "agrees with std.crypto.pwhash.pbkdf2" {
    // 200 bytes is past every block length here: the key is hashed first
    const p: [200]u8 = @splat('p');
    const passwords = [_][]const u8{ "", "password", p[0..64], p[0..128], p[0..129], &p };
    const salts = [_][]const u8{ "", "salt", "0123456789abcdef" };
    inline for (.{ Sha1, Sha256, Sha512 }) |Hash| {
        const Hmac = std.crypto.auth.hmac.Hmac(Hash);
        for (passwords) |password| for (salts) |salt| {
            for ([_]usize{ 1, 32, Hash.digest_length, Hash.digest_length + 1, 3 * Hash.digest_length }) |len| {
                var want: [3 * 64]u8 = undefined;
                var got: [3 * 64]u8 = undefined;
                for ([_]u32{ 1, 2, 3, 50 }) |rounds| {
                    try std.crypto.pwhash.pbkdf2(want[0..len], password, salt, rounds, Hmac);
                    pbkdf2(Hash, got[0..len], password, salt, rounds);
                    try testing.expectEqualSlices(u8, want[0..len], got[0..len]);
                }
            }
        };
    }
}
