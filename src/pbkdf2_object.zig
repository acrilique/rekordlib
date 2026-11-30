// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

//! Root of the object `build.zig` links into the vendored-sqlcipher
//! build: `pbkdf2.zig` behind a C symbol, compiled on its own so it is
//! optimized in a Debug build of the library too. An unoptimized
//! SHA-512 makes the 256000 rounds of one `exportLibrary.db` open take
//! seconds; giving the code its own module would not do, since `std`'s
//! hashes would still be compiled in the library's mode.

const std = @import("std");
const pbkdf2 = @import("pbkdf2.zig").pbkdf2;

/// A failed safety check traps, without the stack-trace machinery a
/// second copy of `std` would bring into the library.
pub const panic = std.debug.no_panic;

/// The ids are SQLCipher's `SQLCIPHER_PBKDF2_HMAC_*`. Returns 0, or 1
/// for an unknown `algorithm` or no rounds.
export fn rl_pbkdf2_hmac(
    algorithm: c_int,
    password: [*]const u8,
    password_len: usize,
    salt: [*]const u8,
    salt_len: usize,
    rounds: u32,
    key: [*]u8,
    key_len: usize,
) c_int {
    if (rounds == 0) return 1;
    const p = password[0..password_len];
    const s = salt[0..salt_len];
    const k = key[0..key_len];
    switch (algorithm) {
        0 => pbkdf2(std.crypto.hash.Sha1, k, p, s, rounds),
        1 => pbkdf2(std.crypto.hash.sha2.Sha256, k, p, s, rounds),
        2 => pbkdf2(std.crypto.hash.sha2.Sha512, k, p, s, rounds),
        else => return 1,
    }
    return 0;
}
