// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

//! Repeating-key XOR cipher used by Rekordbox to obfuscate data (for example
//! the song-structure section of ANLZ files).
//!
//! Ported from rekordcrate's `src/xor.rs`.
//!
//! XOR is self-inverse, so the same [apply](#rekordlib.xor.apply) covers
//! both directions.

/// XOR `buf` in place with `key`, repeating the key from the start. An empty
/// key leaves `buf` unchanged.
pub fn apply(buf: []u8, key: []const u8) void {
    applyAt(buf, key, 0);
}

/// XOR `buf` in place with `key`, repeating it as if `keystream_offset` bytes
/// of the key stream had already been consumed. If you transform consecutive
/// chunks with their matching offsets, the result equals transforming them
/// in one go.
pub fn applyAt(buf: []u8, key: []const u8, keystream_offset: usize) void {
    if (key.len == 0) return;
    for (buf, 0..) |*byte, i| {
        byte.* ^= key[(keystream_offset + i) % key.len];
    }
}
