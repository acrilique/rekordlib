// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

//! The last step of Rekordbox's beat analysis: the analyzer's beat list
//! becomes the wire grid — one entry per beat with its bar position, its
//! tempo in centi-BPM and its time split into whole milliseconds (`PQTZ`)
//! and the microsecond remainder (`PQT2`) — and a tempo outside the
//! user's BPM range is doubled or halved into it. Transcribed from
//! `FUN_14143eb70`, `FUN_14143e810` and `FUN_14143e1f0` of rekordbox 6.8.6.

const std = @import("std");

/// One beat of the analyzer's list (24 bytes in the binary).
pub const Beat = extern struct {
    /// Sample index of the beat.
    pos: i32,
    f4: f32,
    /// Beat interval in milliseconds; the tempo is `60000 / interval_ms`.
    interval_ms: f32,
    /// Position in the bar, 1-4.
    number: i32,
    w10: u32,
    w14: u32,
};

/// One beat of the wire grid.
pub const Entry = struct {
    /// Position in the bar, 1-4.
    number: u16,
    /// Tempo in centi-BPM.
    tempo: u16,
    /// Whole milliseconds of the beat time.
    ms: u32,
    /// Microseconds past `ms`; under 1000 except on the beat a range fix
    /// appends, where the binary adds two remainders without carrying.
    us: u16,

    fn micros(e: Entry) i64 {
        return @as(i64, e.ms) * 1000 + e.us;
    }
};

/// The BPM range of the analysis (Preferences > Analysis > BPM Range): a
/// tempo found below the range is doubled until it is inside, one above
/// it halved. A tempo that doubling would carry past the range stays as
/// found (see [build](#rekordlib.beatgrid.grid.build)).
pub const TempoRange = enum(u8) {
    @"70-180" = 1,
    @"48-95" = 2,
    @"58-115" = 3,
    @"68-135" = 4,
    @"78-155" = 5,
    @"88-175" = 6,
    @"98-195" = 7,
    @"108-215" = 8,
    @"118-235" = 9,
    @"128-255" = 10,

    /// The range bounds in BPM.
    pub fn bounds(r: TempoRange) struct { low: i32, high: i32 } {
        return switch (r) {
            .@"70-180" => .{ .low = 70, .high = 180 },
            .@"48-95" => .{ .low = 48, .high = 95 },
            .@"58-115" => .{ .low = 58, .high = 115 },
            .@"68-135" => .{ .low = 68, .high = 135 },
            .@"78-155" => .{ .low = 78, .high = 155 },
            .@"88-175" => .{ .low = 88, .high = 175 },
            .@"98-195" => .{ .low = 98, .high = 195 },
            .@"108-215" => .{ .low = 108, .high = 215 },
            .@"118-235" => .{ .low = 118, .high = 235 },
            .@"128-255" => .{ .low = 128, .high = 255 },
        };
    }
};

/// The wire grid of one track.
pub const Grid = struct {
    /// Track tempo in centi-BPM; zero without beats.
    tempo: u32,
    /// The beats, in time order.
    entries: []Entry,
};

/// The tempo of the grid as the analyzer reports it: `tempo` in BPM,
/// rounded to centi-BPM (`FUN_1415622a0`).
pub fn centiBpm(tempo: f32) i32 {
    @setFloatMode(.strict);
    return truncToInt(tempo * 100.0 + 0.5);
}

/// `cvttss2si`: truncation toward zero, the "integer indefinite" value
/// when the float is out of range or not a number.
fn truncToInt(x: f32) i32 {
    if (!(x > -2147483904.0 and x < 2147483648.0)) return std.math.minInt(i32);
    return @intFromFloat(x);
}

fn entryOf(beat: Beat, rate: u32) Entry {
    @setFloatMode(.strict);
    const tempo = truncToInt(6000000.0 / beat.interval_ms + 0.5);
    const t = @divTrunc(@as(i64, beat.pos) * 1000000, @as(i64, rate));
    const ms = @divTrunc(t, 1000);
    return .{
        .number = @truncate(@as(u32, @bitCast(beat.number))),
        .tempo = @truncate(@as(u32, @bitCast(tempo))),
        .ms = @truncate(@as(u64, @bitCast(ms))),
        .us = @truncate(@as(u64, @bitCast(t - ms * 1000))),
    };
}

fn splitMicros(t: i64) struct { ms: u32, us: u16 } {
    const ms = @divTrunc(t, 1000);
    return .{
        .ms = @truncate(@as(u64, @bitCast(ms))),
        .us = @truncate(@as(u64, @bitCast(t - ms * 1000))),
    };
}

/// Numbers the beats from `start` on, puts a beat before the first one
/// when a whole interval fits ahead of it, and one after the last when a
/// whole interval fits before the track end (`FUN_14143e1f0`).
fn renumber(alloc: std.mem.Allocator, out: *std.ArrayList(Entry), start: u16, dur: i64) !void {
    var k: i32 = @as(i32, start) - 1;
    for (out.items) |*e| {
        k = @rem(k, 4);
        e.number = @truncate(@as(u32, @bitCast(k + 1)));
        k += 1;
    }

    const zero: Entry = .{ .number = 0, .tempo = 0, .ms = 0, .us = 0 };
    const first = if (out.items.len > 0) out.items[0] else zero;
    const second = if (out.items.len > 1) out.items[1] else zero;
    const t0 = first.micros();
    const head = second.micros() - t0;
    if (head <= t0) {
        const at = splitMicros(t0 - head);
        try out.insert(alloc, 0, .{
            .number = ((first.number -% 2) & 3) + 1,
            .tempo = first.tempo,
            .ms = at.ms,
            .us = at.us,
        });
    }

    const len = out.items.len;
    const last = out.items[len - 1];
    const tl = last.micros();
    if (tl <= dur) {
        const prev = if (len > 1) out.items[len - 2] else zero;
        const tail = tl - prev.micros();
        const whole = @divTrunc(tail, 1000);
        if (dur - tl > 0 and tail <= dur - tl) try out.append(alloc, .{
            .number = (last.number & 3) + 1,
            .tempo = last.tempo,
            .ms = last.ms +% @as(u32, @truncate(@as(u64, @bitCast(whole)))),
            .us = @as(u16, @truncate(@as(u64, @bitCast(tail - whole * 1000)))) +% last.us,
        });
    }
}

/// Doubles the tempo: every beat is followed by one halfway to the next
/// (`FUN_14143e810`).
fn double(alloc: std.mem.Allocator, list: []const Entry, out: *std.ArrayList(Entry), dur: i64) !void {
    const start: u16 = switch (list[0].number) {
        2, 4 => 3,
        3 => 1,
        else => |n| n,
    };
    for (list, 0..) |e, i| {
        const tempo = e.tempo *% 2;
        try out.append(alloc, .{ .number = e.number, .tempo = tempo, .ms = e.ms, .us = e.us });
        const t = e.micros();
        const gap = if (i + 1 < list.len)
            list[i + 1].micros() - t
        else if (i < 1)
            dur - t
        else
            t - list[i - 1].micros();
        const mid = splitMicros(t + @divTrunc(gap, 2));
        try out.append(alloc, .{ .number = e.number, .tempo = tempo, .ms = mid.ms, .us = mid.us });
    }
    while (out.items.len > 0 and out.items[out.items.len - 1].micros() > dur) _ = out.pop();
    try renumber(alloc, out, start, dur);
}

/// Builds the wire grid from the analyzer's final `beats` and `tempo`
/// (BPM). `total` is the analyzed length in samples, the frame count
/// minus one. The caller owns `entries`.
///
/// One case departs from the binary on purpose: a tempo under the range
/// whose double lies over it. The binary returns a doubled grid followed
/// by a quarter-tempo one there; this returns the grid unchanged.
pub fn build(
    alloc: std.mem.Allocator,
    beats: []const Beat,
    tempo: f32,
    rate: u32,
    total: i32,
    range: TempoRange,
) !Grid {
    @setFloatMode(.strict);
    if (beats.len == 0) return .{ .tempo = 0, .entries = &.{} };

    var list = try alloc.alloc(Entry, beats.len);
    errdefer alloc.free(list);
    for (beats, list) |b, *e| e.* = entryOf(b, rate);

    const bounds = range.bounds();
    const low = bounds.low * 100;
    const high = bounds.high * 100;
    // The binary compares the first beat's tempo, not the track tempo.
    var first: i32 = truncToInt(6000000.0 / beats[0].interval_ms + 0.5);
    if (first >= low and first <= high) {
        return .{ .tempo = @intCast(@max(centiBpm(tempo), 0)), .entries = list };
    }

    var out: std.ArrayList(Entry) = .empty;
    errdefer out.deinit(alloc);
    const dur: i64 = @intFromFloat((@as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(rate))) * 1000000.0);
    // The binary keeps passing the original beat count to every further
    // pass, so a second doubling only covers that many entries of the
    // first one's result.
    const count = beats.len;

    var fixed = false;
    while (first < low) {
        // Not the binary's: when doubling would carry the tempo past the
        // range (every range but 70-180 is narrower than an octave), the
        // binary doubles, then halves the original list into the same
        // output, and returns the two grids one after the other with
        // times that run backwards. The grid stays as it stands here
        // instead, just under the range. A tempo that is not positive
        // would never reach the range and stays as well.
        if (first <= 0 or first * 2 > high) {
            const kept = if (fixed) first else centiBpm(tempo);
            return .{ .tempo = @intCast(@max(kept, 0)), .entries = list };
        }
        fixed = true;
        try double(alloc, list[0..@min(count, list.len)], &out, dur);
        first *%= 2;
        if (first >= low) break;
        const next = try out.toOwnedSlice(alloc);
        alloc.free(list);
        list = next;
    }
    while (first > high) {
        const start: u16 = switch (list[0].number) {
            2, 3 => 4,
            4 => 1,
            else => |n| n,
        };
        var i: usize = 0;
        while (i < @min(count, list.len)) : (i += 2) {
            var e = list[i];
            e.tempo >>= 1;
            try out.append(alloc, e);
        }
        try renumber(alloc, &out, start, dur);
        first = @divTrunc(first, 2);
        if (first > high) {
            const next = try out.toOwnedSlice(alloc);
            alloc.free(list);
            list = next;
        }
    }
    alloc.free(list);
    return .{ .tempo = @intCast(@max(first, 0)), .entries = try out.toOwnedSlice(alloc) };
}

fn testBeats(comptime n: usize, bpm: f32, step: i32) [n]Beat {
    var beats: [n]Beat = undefined;
    for (&beats, 0..) |*b, i| b.* = .{
        .pos = @as(i32, @intCast(i)) * step + 500,
        .f4 = 0,
        .interval_ms = 60000.0 / bpm,
        .number = @intCast(i % 4 + 1),
        .w10 = 0,
        .w14 = 0,
    };
    return beats;
}

test "a tempo whose double overshoots the range keeps its grid" {
    const alloc = std.testing.allocator;
    // 127.8 BPM is under 128-255 and its double, 255.6, over it.
    const beats = testBeats(20, 127.8, 20_704);
    const total = 20 * 20_704 + 1000;
    const kept = try build(alloc, &beats, 127.8, 44_100, total, .@"128-255");
    defer alloc.free(kept.entries);
    const plain = try build(alloc, &beats, 127.8, 44_100, total, .@"70-180");
    defer alloc.free(plain.entries);
    try std.testing.expectEqual(@as(u32, 12_780), kept.tempo);
    try std.testing.expectEqualSlices(Entry, plain.entries, kept.entries);

    // One BPM lower the double fits, and the grid is doubled.
    const slower = testBeats(20, 126.8, 20_867);
    const doubled = try build(alloc, &slower, 126.8, 44_100, 20 * 20_867 + 1000, .@"128-255");
    defer alloc.free(doubled.entries);
    try std.testing.expectEqual(@as(u32, 25_360), doubled.tempo);
    try std.testing.expect(doubled.entries.len >= 40);
    for (doubled.entries[1..], doubled.entries[0 .. doubled.entries.len - 1]) |e, prev| {
        try std.testing.expect(e.micros() > prev.micros());
    }
}

test "the range fix frees what it allocated when an allocation fails" {
    const run = struct {
        fn run(alloc: std.mem.Allocator, bpm: f32, step: i32, range: TempoRange) !void {
            const beats = testBeats(12, bpm, step);
            const result = try build(alloc, &beats, bpm, 44_100, 12 * step + 1000, range);
            alloc.free(result.entries);
        }
    }.run;
    // 30 BPM is doubled three times into 128-255, 250 BPM halved twice
    // into 48-95.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, run, .{ 30.0, 88_200, TempoRange.@"128-255" });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, run, .{ 250.0, 10_584, TempoRange.@"48-95" });
}
