// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

//! Caps the bytes an untrusted decode may allocate, in proportion to its
//! input.
//!
//! The parsers materialize a whole file into memory. A hostile file's
//! declared structure can expand: format-declared counts and offsets can
//! name the same bytes many times, and every copy costs real memory. Such a
//! file could exhaust host memory.
//!
//! A `Budget` wraps an allocator of the decode, so every allocation
//! passes one choke point — including decoder bugs not yet found — instead
//! of per-site accounting. If the running total passes `limit`,
//! allocations fail. `exceeded` then records that the refusal was policy,
//! not host memory, and the caller maps that flag to a typed error.
//!
//! Where the wrapper sits decides what it counts. Over the arena's
//! allocator (the OneLibrary load) it counts the bytes the decoder asked
//! for: the same file draws the same total on every allocator, and the
//! arena's own slack — it grows by half again each time and leaves the
//! tail of each buffer unused, measured at 1.1x to 2.5x of the bytes
//! asked for — stays outside the account. Under the arena (the pdb
//! parse, whose writer allocates from the arena for the database's whole
//! life) it counts the arena's buffers: real memory, slack included, and
//! so a total that moves with the backing allocator.
//!
//! Either way a decoder must not strand memory the limit then pays for:
//! a list grown by appending inside an arena abandons every buffer it
//! outgrows, several times its final size.

const std = @import("std");

/// The proportional-limit policy of the pdb parse. A decode may allocate up to
/// `multiplier` bytes per input byte, and never less than
/// `min_limit`: even a minimal real database still materializes a
/// few hundred kilobytes of pages and rows.
///
/// Sparse real files decode to about their encoded size. Real files with many tiny rows need
/// more: each row carries structs and a duplicated string against ~30 wire bytes. Exports of
/// up to 20,000 tracks measure 3x the encoded size with full metadata and 5x with next to
/// none. So 8x leaves margin over the worst real shape, while catching the hundreds-fold
/// expansion hostile files produce through aliased offsets and presence slots.
///
/// The OneLibrary load carries its own multiplier
/// ([decode_multiplier](#rekordlib.onelibrary.decode_multiplier)): SQLite
/// encodes far more densely against that load's row models.
pub const multiplier: usize = 8;
pub const min_limit: usize = 1 << 20;

/// The ceiling for a decode of `input_len` input bytes at `bytes_per_input_byte`.
pub fn proportionalLimit(input_len: usize, bytes_per_input_byte: usize) usize {
    return @max(min_limit, input_len *| bytes_per_input_byte);
}

/// Caps the bytes one decode may allocate, proportional to its input.
///
/// The wrapper forwards every operation to `child` unchanged; only the
/// running total and the refusal are added. It is not thread-safe.
pub const Budget = struct {
    /// The allocator every byte is actually drawn from.
    child: std.mem.Allocator,
    /// The cumulative allocation ceiling. Raising it after a successful
    /// parse gives a trusted-for-mutation database writer headroom,
    /// without reopening the parse-time ceiling.
    limit: usize,
    /// Bytes currently allocated through the wrapper.
    used: usize = 0,
    /// Set when an allocation was refused because it would pass `limit`.
    /// This distinguishes the policy refusal from a genuine `OutOfMemory`.
    exceeded: bool = false,

    /// Bytes still available under the ceiling.
    pub fn remaining(b: *const Budget) usize {
        return b.limit -| b.used;
    }

    /// The allocator interface to hand to `ArenaAllocator.init`, or to a
    /// decoder directly when `child` is the arena's allocator (see the
    /// module doc for what each placement counts).
    pub fn allocator(b: *Budget) std.mem.Allocator {
        return .{ .ptr = b, .vtable = &vtable };
    }

    const vtable = std.mem.Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn self(ctx: *anyopaque) *Budget {
        return @ptrCast(@alignCast(ctx));
    }

    /// If a growth of `delta` does not fit under the limit, refuse it and
    /// record the refusal in `exceeded`. Shrinks and no-op sizes always
    /// pass the policy check.
    fn allowsGrowth(b: *Budget, delta: usize) bool {
        if (delta > b.remaining()) {
            b.exceeded = true;
            return false;
        }
        return true;
    }

    fn alloc(
        ctx: *anyopaque,
        len: usize,
        alignment: std.mem.Alignment,
        ret_addr: usize,
    ) ?[*]u8 {
        const b = self(ctx);
        if (!b.allowsGrowth(len)) return null;
        const mem = b.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        b.used += len;
        return mem;
    }

    fn resize(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        const b = self(ctx);
        const grow = new_len -| memory.len;
        if (!b.allowsGrowth(grow)) return false;
        if (!b.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        b.used +%= grow;
        b.used -|= memory.len -| new_len;
        return true;
    }

    fn remap(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        const b = self(ctx);
        const grow = new_len -| memory.len;
        if (!b.allowsGrowth(grow)) return null;
        const mem = b.child.rawRemap(memory, alignment, new_len, ret_addr) orelse
            return null;
        b.used +%= grow;
        b.used -|= memory.len -| new_len;
        return mem;
    }

    fn free(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        ret_addr: usize,
    ) void {
        const b = self(ctx);
        b.used -|= memory.len;
        b.child.rawFree(memory, alignment, ret_addr);
    }
};

const testing = std.testing;

test "budget passes allocations under the limit and refuses past it" {
    var b = Budget{ .child = testing.allocator, .limit = 64 };
    const a = b.allocator();

    const first = try a.alloc(u8, 48);
    try testing.expectEqual(@as(usize, 48), b.used);
    try testing.expect(!b.exceeded);

    try testing.expectError(error.OutOfMemory, a.alloc(u8, 48));
    try testing.expect(b.exceeded);

    a.free(first);
    try testing.expectEqual(@as(usize, 0), b.used);
    b.exceeded = false;
    const second = try a.alloc(u8, 64);
    a.free(second);
}

test "budget tracks resize and remap growth and shrink" {
    // The testing allocator refuses every in-place resize, so the child
    // here is a fixed buffer, which resizes its last allocation.
    var backing: [256]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);
    var b = Budget{ .child = fba.allocator(), .limit = 128 };
    const a = b.allocator();

    var mem = try a.alloc(u8, 64);
    // Shrink in place: the freed bytes return to the remaining
    try testing.expect(a.resize(mem, 16));
    mem = mem.ptr[0..16];
    try testing.expectEqual(@as(usize, 16), b.used);

    // Growth past the limit is refused without consulting the child.
    try testing.expect(!a.resize(mem, 256));
    try testing.expect(b.exceeded);
    b.exceeded = false;
    try testing.expectEqual(@as(usize, 16), b.used);

    // Growth within the limit and the child's buffer is forwarded.
    try testing.expect(a.resize(mem, 96));
    mem = mem.ptr[0..96];
    try testing.expectEqual(@as(usize, 96), b.used);

    if (a.remap(mem, 32)) |remapped| {
        try testing.expectEqual(@as(usize, 32), b.used);
        a.free(remapped);
    } else {
        a.free(mem);
    }
    try testing.expectEqual(@as(usize, 0), b.used);
}

test "budget over an arena caps a doubling decoder" {
    var b = Budget{ .child = testing.allocator, .limit = 4 << 10 };
    var arena = std.heap.ArenaAllocator.init(b.allocator());
    defer arena.deinit();
    const a = arena.allocator();

    // A decoder that doubles its demand the way unbounded appends do:
    // each strand is real memory through the child, so the budget sees
    // the arena's true cost.
    var kept: [64][]u8 = undefined;
    var i: usize = 0;
    while (i < kept.len) : (i += 1) {
        kept[i] = a.alloc(u8, 256) catch break;
    }
    try testing.expect(i < kept.len); // the budget refused before host OOM
    try testing.expect(b.exceeded);
    try testing.expect(b.used <= 4 << 10);
}

test "budget frees through deinit bring used back to zero" {
    var b = Budget{ .child = testing.allocator, .limit = 1 << 20 };
    var arena = std.heap.ArenaAllocator.init(b.allocator());
    const a = arena.allocator();
    _ = try a.alloc(u8, 1024);
    arena.deinit();
    try testing.expectEqual(@as(usize, 0), b.used);
    try testing.expect(!b.exceeded);
}
