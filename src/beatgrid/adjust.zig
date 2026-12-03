// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

//! `UnitBeatAdjust`: the last step of rekordbox 6.8.6's beat-grid analysis.
//!
//! The analyzer feeds this unit every chunk of the track. It keeps a
//! quarter-rate *onset envelope*: each fourth stereo frame is mixed to mono,
//! high-passed (2 kHz), rectified, low-passed (1 kHz) and stored as a
//! non-negative `i16`, for at most the first 900 seconds.
//!
//! Once the tempo estimator and the envelope stage have produced a beat list
//! and a tempo, `finalize`:
//!
//!  1. scans constant-tempo grids anchored at the first beat, at tempi around
//!     the estimate in steps of 0.002 BPM, scoring each one by the peak of the
//!     envelope summed over ±50 ms windows around its beats, and (when the
//!     winner differs from the estimate at the 0.001 BPM level) replaces the
//!     beat list by the winning grid and the tempo by its tempo;
//!  2. shifts the whole grid so that the envelope peak inside that summed
//!     window lands on the beat (minus 1 ms in most cases), drops beats that
//!     fell off either end and extends the grid by whole beats to cover the
//!     track from its start to its end.
//!
//! Transcribed from the machine code (`FUN_1416e50c0` init, `FUN_1416e4e70`
//! feed, `FUN_1416e4c50` finalize and their callees); every operation keeps
//! the binary's types and order, and the result is bit-identical.

const std = @import("std");
const msvc = @import("msvc.zig");

/// A beat record as the analyzer keeps it (24 bytes).
pub const Beat = @import("grid.zig").Beat;

/// `cvttsd2si`: truncate toward zero; `0x8000_0000` when out of range or NaN.
fn truncF64(x: f64) i32 {
    if (!(x > -2147483649.0 and x < 2147483648.0)) return std.math.minInt(i32);
    return @intFromFloat(x);
}

/// `cvttss2si`: truncate toward zero; `0x8000_0000` when out of range or NaN.
fn truncF32(x: f32) i32 {
    if (!(x >= -2147483648.0 and x < 2147483648.0)) return std.math.minInt(i32);
    return @intFromFloat(x);
}

/// The binary's `cdq; and 3; add; sar 2`.
fn div4(x: i32) i32 {
    return @divTrunc(x, 4);
}

/// A direct-form-I biquad (`HighPathFilter2D` / `LowPathFilter2D`, 0x58 bytes).
const Biquad = struct {
    b0: f64 = 1.0, // +0x08
    b1: f64 = 0.0, // +0x10
    b2: f64 = 0.0, // +0x18
    a0: f64 = 1.0, // +0x20, never read
    a1: f64 = 0.0, // +0x28
    a2: f64 = 0.0, // +0x30
    x2: f64 = 0.0, // +0x38
    x1: f64 = 0.0, // +0x40
    y2: f64 = 0.0, // +0x48
    y1: f64 = 0.0, // +0x50

    /// `FUN_1416d1ed0`: high-pass at 2 kHz, Q = 1/sqrt(2).
    fn highPass(fs: f64) Biquad {
        @setFloatMode(.strict);
        const sc = msvc.sinCos(12566.37061435916 / fs);
        const alpha = sc.sin * 0.7071067811865476;
        const den = alpha + 1.0;
        const inv = 1.0 / den;
        const b0 = ((sc.cos + 1.0) * 0.5) * inv;
        return .{
            .b0 = b0,
            .b1 = (-1.0 - sc.cos) * inv,
            .b2 = b0,
            .a1 = (sc.cos * -2.0) / den,
            .a2 = (1.0 - alpha) / den,
        };
    }

    /// `S4_LowPathFilter2D_cook`: low-pass at `freq` Hz.
    fn lowPass(freq: f64, fs: f64) Biquad {
        @setFloatMode(.strict);
        // The binary's 2 pi, truncated to 15 digits.
        const sc = msvc.sinCos((freq * 6.28318530717958) / fs);
        const alpha = sc.sin * 0.7071067811865476;
        const one_minus_cos = 1.0 - sc.cos;
        const den = alpha + 1.0;
        const inv = 1.0 / den;
        const b0 = (one_minus_cos * 0.5) * inv;
        return .{
            .b0 = b0,
            .b1 = inv * one_minus_cos,
            .b2 = b0,
            .a1 = (sc.cos * -2.0) / den,
            .a2 = (1.0 - alpha) / den,
        };
    }

    inline fn step(f: *Biquad, x: f64) f64 {
        @setFloatMode(.strict);
        const x1 = f.x1;
        const x2 = f.x2;
        f.x2 = x1;
        f.x1 = x;
        const y1 = f.y1;
        const y2 = f.y2;
        f.y2 = y1;
        const y = (((x * f.b0 + x1 * f.b1) + f.b2 * x2) - y1 * f.a1) - f.a2 * y2;
        f.y1 = y;
        return y;
    }
};

pub const BeatAdjust = struct {
    /// +0x08: frames the analyzer will process (frame count minus one).
    total: i32,
    /// +0x0c: envelope sample rate, `rate / 4`.
    rate4: i32,
    /// +0x10: envelope samples produced so far.
    fed: i32 = 0,
    /// +0x18: index the next candidate grid will get.
    cand_index: i32 = 0,
    /// +0x1c: `min(total / 4, 900 * rate4)`, the envelope length limit.
    limit: i32,
    /// +0x20: beat count while finalizing.
    beat_count: i32 = 0,
    /// +0x28: `2 * (int)(rate4 * 0.05)` doubles, the summed ±50 ms window.
    window: []f64,
    /// +0x30: candidate grids (`std::vector<std::vector<int>>`), positions in
    /// envelope samples.
    cands: std.ArrayList([]i32) = .empty,
    /// +0x48: the envelope (`std::vector<short>`).
    env: std.ArrayList(i16) = .empty,
    /// +0x60
    hp: Biquad,
    /// +0x68
    lp: Biquad,

    pub const Error = std.mem.Allocator.Error || error{
        /// The first beat's interval is below one sample: the binary would
        /// prepend beats forever.
        DegenerateInterval,
    };

    /// `FUN_1416e50c0`. Returns null where the binary's init returns false:
    /// its only failure is a C++ exception from the allocations, which the
    /// arguments trigger when `total <= -4` (the envelope reserve gets a
    /// negative size) or when the rate is negative as an `i32` (the window
    /// allocation gets a negative size).
    pub fn init(alloc: std.mem.Allocator, rate: u32, total: i32) std.mem.Allocator.Error!?BeatAdjust {
        @setFloatMode(.strict);
        const rate4 = div4(@bitCast(rate));
        var limit = div4(total);
        const cap = rate4 *% 900;
        if (cap < limit) limit = cap;
        if (limit < 0) return null;
        const half = truncF64(@as(f64, @floatFromInt(rate4)) * 0.05);
        if (half < 0) return null;

        var env: std.ArrayList(i16) = .empty;
        errdefer env.deinit(alloc);
        try env.ensureTotalCapacityPrecise(alloc, @intCast(limit));
        const window = try alloc.alloc(f64, @intCast(half * 2));
        @memset(window, 0.0);
        const fs: f64 = @floatFromInt(rate4);
        return .{
            .total = total,
            .rate4 = rate4,
            .limit = limit,
            .window = window,
            .env = env,
            .hp = Biquad.highPass(fs),
            .lp = Biquad.lowPass(1000.0, fs),
        };
    }

    pub fn deinit(self: *BeatAdjust, alloc: std.mem.Allocator) void {
        for (self.cands.items) |c| alloc.free(c);
        self.cands.deinit(alloc);
        self.env.deinit(alloc);
        alloc.free(self.window);
        self.* = undefined;
    }

    /// `FUN_1416e4e70`: one chunk of interleaved stereo `i16` (`s16.len / 2`
    /// frames). Only every fourth frame of the chunk is used, starting with
    /// its first one, so the chunking is part of the result: the analyzer
    /// uses `rate / 75` frames per call.
    pub fn feed(self: *BeatAdjust, alloc: std.mem.Allocator, s16: []const i16) std.mem.Allocator.Error!void {
        @setFloatMode(.strict);
        var n: i32 = @intCast(s16.len / 2);
        if (n <= 0) return;
        const done = self.fed *% 4;
        if (self.total < done +% n) n = self.total -% done;
        const cap = self.rate4 *% 900;
        const have: i32 = @intCast(self.env.items.len);
        if (cap < div4(n) +% have) n = (cap -% have) *% 4;
        if (n <= 0) return;
        const count: usize = (@as(u32, @bitCast(n - 1)) >> 2) + 1;
        try self.env.ensureUnusedCapacity(alloc, count);
        var hp = self.hp;
        var lp = self.lp;
        for (0..count) |k| {
            const l: f64 = @floatFromInt(s16[8 * k]);
            const r: f64 = @floatFromInt(s16[8 * k + 1]);
            const y = lp.step(@abs(hp.step((r + l) * 0.5)));
            const v: i16 = if (y > 32767.0)
                0x7fff
            else if (y >= 0.0)
                @truncate(truncF64(y))
            else
                0;
            self.env.appendAssumeCapacity(v);
        }
        self.hp = hp;
        self.lp = lp;
        self.fed +%= @intCast(count);
    }

    /// `FUN_1416e4c50`: turns the estimated beats into the final grid and
    /// sets the final tempo. Call once.
    pub fn finalize(self: *BeatAdjust, alloc: std.mem.Allocator, tempo: *f32, beats: *std.ArrayList(Beat)) Error!void {
        @setFloatMode(.strict);
        if (0.0 >= tempo.*) return;
        if (beats.items.len == 0) return;
        self.beat_count = @intCast(beats.items.len);

        // How many grid beats take part in the tempo scan: all of them, or
        // those inside the 900 s the envelope covers when it filled up.
        const cap = self.rate4 *% 900;
        const span: i32 = if (@as(i32, @intCast(self.env.items.len)) < cap)
            @intCast(beats.items.len)
        else blk: {
            const lhs = (@as(f64, @floatFromInt(cap)) - @as(f64, @floatFromInt(beats.items[0].pos)) * 0.25) /
                @as(f64, @floatFromInt(self.rate4));
            break :blk truncF64(lhs * @as(f64, tempo.* * @as(f32, 0.01666666753590107)));
        };
        try self.refineTempo(alloc, tempo, beats, span);

        const count: i32 = @intCast(beats.items.len);
        if (count == 0) return;
        const half = truncF64(@as(f64, @floatFromInt(self.rate4)) * 0.05);
        self.clearWindow();
        var i: i32 = 1;
        while (i < count - 1) : (i += 1) {
            const q = div4(beats.items[@intCast(i)].pos);
            self.accumulate(q -% half, q +% half);
        }
        var peak: i32 = 0;
        if (half *% 2 > 0) peak = self.argMax(half *% 2).index;
        try self.shiftGrid(alloc, half, peak, beats);
    }

    fn clearWindow(self: *BeatAdjust) void {
        @memset(self.window, 0.0);
    }

    /// `FUN_1416e3b60`: adds envelope samples `[lo, hi)` to the window.
    fn accumulate(self: *BeatAdjust, lo: i32, hi: i32) void {
        @setFloatMode(.strict);
        if (lo < 0 or lo >= hi or hi > self.limit) return;
        const width = hi - lo;
        if (width > @as(i32, @intCast(self.window.len))) return;
        const env = self.env.items;
        if (@as(usize, @intCast(width)) > env.len) return;
        const base: usize = @intCast(lo);
        for (self.window[0..@intCast(width)], 0..) |*w, k| {
            // The binary only checks the width against the envelope length; a
            // window past its end (possible only when fewer frames were fed
            // than `total` announced) reads reserved, unwritten vector
            // storage there. This port reads zeros instead.
            const s: i16 = if (base + k < env.len) env[base + k] else 0;
            w.* = @as(f64, @floatFromInt(s)) + w.*;
        }
    }

    const Peak = struct { value: f64, index: i32 };

    /// `FUN_1416e3a40`: first strict maximum of the window's first `n`
    /// entries, against a floor of 0 at index 0.
    fn argMax(self: *const BeatAdjust, n: i32) Peak {
        var best: f64 = 0.0;
        var index: i32 = 0;
        for (self.window[0..@intCast(n)], 0..) |v, k| {
            if (v > best) {
                best = v;
                index = @intCast(k);
            }
        }
        return .{ .value = best, .index = index };
    }

    const Best = struct {
        tempo: f64 = 0.0,
        score: f64 = 0.0,
        index: u32 = 0,
    };

    /// `FUN_1416e4850`: scans tempi around the estimate and applies the best.
    fn refineTempo(self: *BeatAdjust, alloc: std.mem.Allocator, tempo: *f32, beats: *std.ArrayList(Beat), span: i32) Error!void {
        @setFloatMode(.strict);
        if (!(tempo.* > @as(f32, 0.05000000074505806))) return;
        if (span < 1) return;
        if (beats.items.len == 0) return;
        var best: Best = .{};
        const start = div4(beats.items[0].pos);
        const t: f64 = tempo.*;
        try self.cands.ensureTotalCapacity(alloc, 0x24);

        scan: {
            var next: f64 = t - 0.016;
            const first = next > 0.0;
            if (first) try self.scan(alloc, next, 17, start, span, &best);
            if (!first or best.index <= 2) {
                // The best is at the low end (or nothing ran): look lower.
                if (t - 0.034 > 0.0) try self.scan(alloc, t - 0.034, 9, start, span, &best);
                if (best.index -% 0x11 > 2) break :scan;
                next = t - 0.05;
            } else {
                // The best is at the high end: look higher.
                if (best.index -% 0xf > 2) break :scan;
                if (t + 0.018000000000000002 > 0.0) try self.scan(alloc, t + 0.018000000000000002, 9, start, span, &best);
                if (best.index -% 0x18 > 2) break :scan;
                next = t + 0.036000000000000004;
            }
            if (next > 0.0) try self.scan(alloc, next, 8, start, span, &best);
        }

        // Two more candidates half a step either side of the best.
        const around = best.tempo - 0.001;
        const best_milli = truncF64(best.tempo * 1000.0);
        const est_milli = truncF32(tempo.* * @as(f32, 1000.0));
        if (best_milli > est_milli -% 0x32 and around > 0.0)
            try self.scan(alloc, around, 1, start, span, &best);
        if (best_milli < est_milli +% 0x32 and around + 0.002 > 0.0)
            try self.scan(alloc, around + 0.002, 1, start, span, &best);

        try self.applyBest(alloc, best.tempo, tempo, beats, best.index);
    }

    /// `FUN_1416e4560`: scores `steps` tempi from `from` in 0.002 BPM steps
    /// (clamped to 70..180 BPM) and keeps the best.
    fn scan(self: *BeatAdjust, alloc: std.mem.Allocator, from: f64, steps: i32, start: i32, span: i32, best: *Best) Error!void {
        @setFloatMode(.strict);
        if (@as(u32, @bitCast(steps -% 1)) > 0x10) return;
        if (start < 0 or start >= self.limit) return;
        if (span <= 0) return;
        var score: f64 = 0.0;
        var step: i32 = 0;
        while (step < steps) : (step += 1) {
            var t = @as(f64, @floatFromInt(step)) * 0.002 + from;
            t = if (t > 70.0) t else 70.0; // maxsd
            t = if (t < 180.0) t else 180.0; // minsd
            try self.makeCandidate(alloc, t, start);
            const idx = self.cand_index;
            if (idx >= 0 and @as(usize, @intCast(idx)) < self.cands.items.len) {
                const cand = self.cands.items[@intCast(idx)];
                var n: u32 = @bitCast(span);
                if (@as(u64, n) > cand.len) n = @truncate(cand.len);
                const half = truncF64(@as(f64, @floatFromInt(self.rate4)) * 0.05);
                self.clearWindow();
                const last: i64 = @as(i32, @bitCast(n -% 1));
                var j: i64 = 1;
                while (j < last) : (j += 1) {
                    const c = cand[@intCast(j)];
                    self.accumulate(c -% half, c +% half);
                }
                if (half *% 2 > 0) score = self.argMax(half *% 2).value;
            }
            if (score > best.score) {
                best.score = score;
                best.tempo = t;
                best.index = @bitCast(self.cand_index);
            }
            self.cand_index +%= 1;
        }
    }

    /// `FUN_1416e4250`: appends the constant-tempo grid at `t` BPM anchored
    /// at envelope sample `start`, running to the end of the track.
    fn makeCandidate(self: *BeatAdjust, alloc: std.mem.Allocator, t: f64, start: i32) Error!void {
        @setFloatMode(.strict);
        if (!(t > 0.0)) return;
        if (start < 0 or start >= self.limit) return;
        if (self.beat_count <= 0) return;
        const step = @as(f64, @floatFromInt(self.rate4)) * (60.0 / t);
        const end: f64 = @floatFromInt(div4(self.total));
        const origin: f64 = @floatFromInt(start);
        var list: std.ArrayList(i32) = .empty;
        errdefer list.deinit(alloc);
        try list.ensureTotalCapacity(alloc, @intCast(self.beat_count));
        var v: f64 = 0.0;
        var i: i32 = 0;
        while (i < self.beat_count) : (i += 1) {
            v = @as(f64, @floatFromInt(i)) * step + origin;
            if (v < end) try list.append(alloc, truncF64(v + 0.5));
        }
        // Past the beat count the grid continues by accumulation.
        v = step + v;
        while (v < end) {
            try list.append(alloc, truncF64(v + 0.5));
            v = step + v;
        }
        const owned = try list.toOwnedSlice(alloc);
        errdefer alloc.free(owned);
        try self.cands.append(alloc, owned);
    }

    /// `FUN_1416e3e30`: replaces the beats by candidate `index` and the tempo
    /// by `best_tempo`, unless both tempi truncate to the same 0.001 BPM.
    fn applyBest(self: *BeatAdjust, alloc: std.mem.Allocator, best_tempo: f64, tempo: *f32, beats: *std.ArrayList(Beat), index: u32) Error!void {
        @setFloatMode(.strict);
        if (!(best_tempo > 0.0)) return;
        if (@as(i32, @bitCast(index)) < 0) return;
        if (index >= self.cands.items.len) return;
        if (!(tempo.* > 0.0)) return;
        if (beats.items.len == 0) return;
        const est_milli = truncF32(tempo.* * @as(f32, 1000.0));
        const best_milli = truncF64(best_tempo * 1000.0);
        if (!(best_milli <= est_milli -% 1 or est_milli < best_milli)) return;

        const cand = self.cands.items[index];
        const interval: f32 = @floatCast(60000.0 / best_tempo);
        const n: i32 = @truncate(@as(i64, @intCast(cand.len)));
        while (self.beat_count != n) {
            if (self.beat_count < n) {
                var rec = beats.items[@intCast(self.beat_count - 1)];
                rec.number = if (rec.number == 4) 1 else rec.number +% 1;
                rec.w14 &= 0xffff_ff00;
                try beats.append(alloc, rec);
                self.beat_count += 1;
            } else {
                _ = beats.pop();
                self.beat_count -= 1;
            }
        }
        for (beats.items[0..@intCast(n)], cand) |*b, c| {
            b.pos = c << 2;
            b.interval_ms = interval;
        }
        tempo.* = @floatCast(best_tempo);
    }

    /// `FUN_1416e3710`: moves the grid by the offset of the window peak
    /// (`peak` against the window centre `half`), trims it to the track and
    /// extends it by whole beats to both ends.
    fn shiftGrid(self: *BeatAdjust, alloc: std.mem.Allocator, half: i32, peak: i32, beats: *std.ArrayList(Beat)) Error!void {
        @setFloatMode(.strict);
        if (half < 0) return;
        const r4: f64 = @floatFromInt(self.rate4);
        const width = truncF64(r4 * 0.05) *% 2;
        if (half > width or peak < 0 or peak > width) return;
        var n: i32 = @intCast(beats.items.len);
        if (n == 0) return;

        var shift = (peak -% half) *% 4;
        // One millisecond, in samples, taken back unless the shift is small.
        const lead = (0 -% truncF64(r4 * 0.001)) *% 4;
        // The beat length in samples.
        const interval = truncF32(@as(f32, @floatFromInt(self.rate4)) * beats.items[0].interval_ms *
            @as(f32, 0.004000000189989805));
        if (beats.items[0].pos +% shift < interval or shift +% lead *% 4 +% lead > 0) shift +%= lead;

        var before: i32 = 0;
        var after: i32 = 0;
        for (beats.items) |*b| {
            b.pos +%= shift;
            if (b.pos < 0) before += 1;
            if (b.pos +% shift > self.total) after += 1;
        }
        if (before + after >= n) {
            // Nothing is left (seen with a single beat less than ~50 ms into
            // the track). The binary goes on with an empty vector: it takes
            // the interval test from the stale first record and then extends
            // the grid from the 24 bytes *before* the vector's storage, that
            // is from foreign heap memory, so its output is not defined by
            // its inputs. This port stops with no beats.
            beats.clearRetainingCapacity();
            self.beat_count = 0;
            return;
        }
        if (before > 0) {
            const keep: usize = @intCast(n - before);
            std.mem.copyForwards(Beat, beats.items[0..keep], beats.items[@intCast(before)..]);
            beats.shrinkRetainingCapacity(keep);
            n -= before;
        }
        if (after > 0) {
            n -= after;
            beats.shrinkRetainingCapacity(@intCast(n));
        }

        if (interval <= 0) return error.DegenerateInterval;

        while (beats.items[0].pos -% interval >= 0) {
            var rec = beats.items[0];
            rec.pos -%= interval;
            rec.number = if (rec.number == 1) 4 else rec.number -% 1;
            rec.w14 &= 0xffff_ff00;
            try beats.insert(alloc, 0, rec);
            n += 1;
        }
        while (beats.items[@intCast(n - 1)].pos +% interval <= self.total) {
            var rec = beats.items[@intCast(n - 1)];
            rec.pos +%= interval;
            rec.number = if (rec.number == 4) 1 else rec.number +% 1;
            rec.w14 &= 0xffff_ff00;
            try beats.append(alloc, rec);
            n += 1;
        }
        self.beat_count = n;
    }
};
