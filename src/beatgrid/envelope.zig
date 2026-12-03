// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

//! The envelope stage of the beat-grid analysis: `UnitEnvelopeMaker` of
//! rekordbox 6.8.6, transcribed from the binary (init `0x1416dea60`,
//! per-chunk process `0x1416de840`, finalize `0x1416dcc60`) and meant to be
//! bit-exact with it.
//!
//! While the track is fed, the stage builds a slow amplitude envelope of the
//! mono sum: two cascaded 150 Hz low-pass biquads at the sample rate, the
//! magnitude of every 128th output, a 5 Hz low-pass biquad and a first order
//! high-pass at the decimated rate, truncated to `i16`. One value is stored
//! per 128 frames ("envelope frame").
//!
//! The finalize picks the peaks of that envelope and uses them to edit the
//! beat list the tempo estimator produced: it may move the whole grid by
//! half a beat, it numbers the beats 1 to 4 so that the bar starts where
//! the envelope peaks are strongest, and it extends the grid by one beat at
//! each end (or drops a beat that lies outside the track).
//!
//! All arithmetic mirrors the binary: `f64` filters, `cvttsd2si`
//! truncations, wrapping 32-bit integers, no fused multiply-add.

const std = @import("std");
const msvc = @import("msvc.zig");

/// A beat record of the analyzer's beat list, 24 bytes little-endian.
pub const Beat = @import("grid.zig").Beat;

/// Frames per envelope value (`+0x18` of the object, always 0x80).
pub const hop: i32 = 128;

/// Error of [EnvelopeMaker.finalize](#EnvelopeMaker.finalize):
/// an allocation failed, or the binary reads memory it does not own for
/// this input (`UndefinedInBinary`, see there).
pub const FinalizeError = error{ OutOfMemory, UndefinedInBinary };

/// `cvttsd2si r32, xmm`: truncation toward zero, 0x80000000 when the value
/// is NaN or does not fit.
fn truncI32(x: f64) i32 {
    if (x != x) return std.math.minInt(i32);
    if (x >= 2147483648.0 or x <= -2147483649.0) return std.math.minInt(i32);
    return @intFromFloat(x);
}

/// `cvtdq2pd`.
fn toF64(x: i32) f64 {
    return @floatFromInt(x);
}

/// `LowPathFilter2D` (0x58 bytes): a biquad in direct form 1.
/// `+0x08` b0, `+0x10` b1, `+0x18` b2, `+0x20` a0 (1.0, unused), `+0x28`
/// a1, `+0x30` a2, `+0x38` x[n-2], `+0x40` x[n-1], `+0x48` y[n-2], `+0x50`
/// y[n-1].
const LowPass2 = struct {
    b0: f64,
    b1: f64,
    b2: f64,
    a1: f64,
    a2: f64,
    x2: f64 = 0,
    x1: f64 = 0,
    y2: f64 = 0,
    y1: f64 = 0,

    /// `FUN_1416d22c0(this, cutoff, rate)`: the cookbook low-pass with
    /// Q = 1/sqrt(2), written with the binary's operation order.
    fn cook(cutoff: f64, rate: f64) LowPass2 {
        @setFloatMode(.strict);
        const w = (cutoff * two_pi) / rate;
        const sc = msvc.sinCos(w);
        const s = sc.sin;
        const c = sc.cos;
        const alpha = s * 0.7071067811865476;
        const one_minus_cos = 1.0 - c;
        const cos_m2 = c * -2.0;
        const den = alpha + 1.0;
        const num_a2 = 1.0 - alpha;
        const half = one_minus_cos * 0.5;
        const inv = 1.0 / den;
        const b0 = half * inv;
        return .{
            .b0 = b0,
            .b1 = inv * one_minus_cos,
            .b2 = b0,
            .a1 = cos_m2 / den,
            .a2 = num_a2 / den,
        };
    }

    /// One sample; the block routine `FUN_1416d2000` and the inlined
    /// single-sample copy in the process use this same expression.
    inline fn step(f: *LowPass2, x: f64) f64 {
        @setFloatMode(.strict);
        const y = (((f.b1 * f.x1 + f.b0 * x) + f.b2 * f.x2) - f.a1 * f.y1) - f.a2 * f.y2;
        f.x2 = f.x1;
        f.x1 = x;
        f.y2 = f.y1;
        f.y1 = y;
        return y;
    }
};

/// `HighPathFilter1D` (0x38 bytes): `+0x08` b0, `+0x10` b1 (= -b0),
/// `+0x18` a0 (1.0, unused), `+0x20` a1, `+0x28` x[n-1], `+0x30` y[n-1].
const HighPass1 = struct {
    b0: f64,
    b1: f64,
    a1: f64,
    x1: f64 = 0,
    y1: f64 = 0,

    /// Inlined in the init: the corner sits at 1 rad/s-normalised
    /// `pi / rate`, i.e. 0.5 Hz.
    fn cook(rate: f64) HighPass1 {
        @setFloatMode(.strict);
        const k = pi / rate;
        const g = 1.0 / (k + 2.0);
        const b0 = g + g;
        return .{ .b0 = b0, .b1 = -b0, .a1 = (k - 2.0) * g };
    }

    inline fn step(f: *HighPass1, x: f64) f64 {
        @setFloatMode(.strict);
        const y = (x * f.b0 + f.b1 * f.x1) - f.a1 * f.y1;
        f.x1 = x;
        f.y1 = y;
        return y;
    }
};

/// The binary's constants `DAT_143c1e350` and `DAT_143c1e2c0`; they are
/// the decimal literals 6.28318530717958 and 3.14159265358979, not the
/// correctly rounded values of 2 pi and pi.
const two_pi: f64 = 6.28318530717958;
const pi: f64 = 3.14159265358979;

/// The `UnitEnvelopeMaker` object (0x68 bytes at `Analyzer+0x5a0`):
/// `+0x08` total, `+0x0c` frames consumed, `+0x10` fill of the block,
/// `+0x14` rate, `+0x18` hop (0x80), `+0x20` block of mono `f64`, `+0x28`
/// and `+0x30` the outputs of the two 150 Hz low-passes, `+0x38`/`+0x40`
/// those filters, `+0x48` the 5 Hz low-pass, `+0x50` the high-pass,
/// `+0x58` the envelope (`i16` per hop), `+0x60` its peaks (`i16` per hop,
/// written by the finalize).
pub const EnvelopeMaker = struct {
    rate: i32,
    total: i32,
    consumed: i32 = 0,
    fill: i32 = 0,
    block: [hop]f64 = undefined,
    lp_a: LowPass2,
    lp_b: LowPass2,
    lp_env: LowPass2,
    hp_env: HighPass1,
    /// The envelope, one value per `hop` frames; `(total - 1 + hop) / hop`
    /// values, zero where nothing was fed.
    env: []i16,
    /// Peak heights at the envelope frames of the peaks, zero elsewhere;
    /// all zero until [finalize](#EnvelopeMaker.finalize) ran.
    peaks: []i16,

    /// `FUN_1416dea60(this, rate, total)`. `total` is the number of frames
    /// that will be fed (the analyzer passes the frame count minus one).
    pub fn init(alloc: std.mem.Allocator, rate: u32, total: i32) error{OutOfMemory}!EnvelopeMaker {
        @setFloatMode(.strict);
        const rate_i: i32 = @bitCast(rate);
        const n: usize = if (total > 0) @intCast(@divTrunc(total - 1 + hop, hop)) else 0;
        const env = try alloc.alloc(i16, n);
        errdefer alloc.free(env);
        const peaks = try alloc.alloc(i16, n);
        @memset(env, 0);
        @memset(peaks, 0);
        const fr = toF64(rate_i);
        const env_rate = fr / toF64(hop);
        return .{
            .rate = rate_i,
            .total = total,
            .lp_a = .cook(150.0, fr),
            .lp_b = .cook(150.0, fr),
            .lp_env = .cook(5.0, env_rate),
            .hp_env = .cook(env_rate),
            .env = env,
            .peaks = peaks,
        };
    }

    pub fn deinit(self: *EnvelopeMaker, alloc: std.mem.Allocator) void {
        alloc.free(self.env);
        alloc.free(self.peaks);
        self.* = undefined;
    }

    /// `FUN_1416de840(this, s16, n)`: feeds one chunk of interleaved stereo
    /// frames (`s16.len / 2` frames). Frames beyond `total` are ignored
    /// (the binary returns at that point as well, and is never called
    /// again afterwards).
    pub fn feed(self: *EnvelopeMaker, s16: []const i16) void {
        @setFloatMode(.strict);
        const n: usize = s16.len / 2;
        var i: usize = 0;
        while (i < n) {
            if (self.consumed >= self.total) return;
            const room: usize = @intCast(hop - self.fill);
            const take: usize = @min(room, n - i);
            var k: usize = 0;
            while (k < take) : (k += 1) {
                const l: i32 = s16[2 * (i + k)];
                const r: i32 = s16[2 * (i + k) + 1];
                self.block[@as(usize, @intCast(self.fill)) + k] = (toF64(r) + toF64(l)) * 0.5;
            }
            i += take;
            self.fill += @intCast(take);
            self.consumed += @intCast(take);
            if (self.fill != hop and self.consumed < self.total) continue;

            // Both low-passes run over the whole block; only the first
            // output of the second one is used.
            const count: usize = @intCast(self.fill);
            var first: f64 = 0;
            for (self.block[0..count], 0..) |x, j| {
                const y = self.lp_b.step(self.lp_a.step(x));
                if (j == 0) first = y;
            }
            const smooth = self.lp_env.step(@abs(first));
            const out = self.hp_env.step(smooth);
            const idx: usize = @intCast(@divTrunc(self.consumed - self.fill, hop));
            if (idx < self.env.len) self.env[idx] = @truncate(truncI32(out));
            self.fill = 0;
        }
    }

    /// `FUN_1416dcc60(this, tempo, &beats, dynamic_flag = 0)`: edits the
    /// beat list in place. Nothing happens when `tempo` is not positive or
    /// there are fewer than two beats. The tempo itself is not changed
    /// (the function returns nothing).
    ///
    /// Only the `dynamic_flag = 0` behaviour is implemented. With the flag
    /// set the binary skips the half-beat test (the block that can move
    /// the grid by half a beat); everything else is the same.
    ///
    /// `UndefinedInBinary` is returned, with `beats` untouched, where the
    /// binary reads memory it does not own: no envelope peak at all (it
    /// dereferences the null `begin` of an empty vector), or a list of
    /// exactly two beats that is moved by half a beat after a beat was
    /// prepended to the working grid (it reads one element past a vector
    /// of two).
    pub fn finalize(
        self: *EnvelopeMaker,
        alloc: std.mem.Allocator,
        tempo: f32,
        beats: *std.ArrayList(Beat),
    ) FinalizeError!void {
        @setFloatMode(.strict);
        if (!(tempo > 0.0)) return;
        if (beats.items.len < 2) return;
        const n: usize = beats.items.len;
        const env = self.env;
        const peaks = self.peaks;
        const nenv: usize = env.len;

        const frame_rate: f64 = toF64(self.rate) / toF64(hop);
        // 0.11 s in envelope frames: the lag of the envelope filters.
        const win: i32 = truncI32(frame_rate * 0.11 + 0.5);

        // The working grid: beat positions in envelope frames (`bf`) and
        // beat intervals in envelope frames (`bi`).
        const bf = try alloc.alloc(i32, n);
        defer alloc.free(bf);
        const bi = try alloc.alloc(f64, n);
        defer alloc.free(bi);
        var prepended = false;
        var shifted = false;
        {
            const b = beats.items;
            const off: usize = if (toF64(b[0].pos) / toF64(hop) >
                @as(f64, b[0].interval_ms) * frame_rate * 0.0009) 1 else 0;
            if (off == 1) {
                // The first beat is more than 0.9 beats into the track: a
                // virtual beat at frame 1 goes in front, and the last beat
                // drops out of the working grid.
                bf[0] = 1;
                bi[0] = frame_rate * @as(f64, b[0].interval_ms) * 0.001;
                prepended = true;
            }
            for (0..n - off) |i| {
                bf[i + off] = truncI32(toF64(b[i].pos) / toF64(hop) + 0.5);
                bi[i + off] = frame_rate * @as(f64, b[i].interval_ms) * 0.001;
            }
        }
        if (bf[0] < 1) bf[0] = 1;
        const first_bf: i32 = bf[0];

        // Peak picking. A peak opens on a rise and is closed, at its
        // highest value, once the envelope fell below two thirds of it.
        var avg: i16 = 0;
        if (nenv > 1) {
            var cur: i16 = 0;
            var in_peak = false;
            var peak_idx: usize = 0;
            var sum: i64 = 0;
            var cnt: i32 = 0;
            for (1..nenv) |i| {
                const v = env[i];
                if (in_peak or env[i - 1] <= v) {
                    if (cur < v) {
                        in_peak = true;
                        peak_idx = i;
                        cur = v;
                    }
                } else {
                    cur = v;
                }
                if (in_peak and (v == 0 or 1.5 < toF64(cur) / toF64(v))) {
                    peaks[peak_idx] = cur;
                    if (cur > 0) {
                        sum += cur;
                        cnt += 1;
                    }
                    cur = v;
                    in_peak = false;
                }
            }
            if (cnt > 0) avg = @truncate(@divTrunc(sum, cnt));
        }

        var pk: std.ArrayList(i32) = .empty;
        defer pk.deinit(alloc);
        for (1..nenv) |i| {
            if (peaks[i] < avg) {
                peaks[i] = 0;
            } else {
                try pk.append(alloc, @intCast(i));
            }
        }
        const npk: usize = pk.items.len;
        if (npk == 0) return error.UndefinedInBinary;
        const p = pk.items;

        // Peaks followed by gaps of about two beats then one and a half or
        // two (`list_a`), and peaks followed by a gap of about one and a
        // half beats (`list_b`).
        var list_a: std.ArrayList(i32) = .empty;
        defer list_a.deinit(alloc);
        var list_b: std.ArrayList(i32) = .empty;
        defer list_b.deinit(alloc);
        var cnt_a: i32 = 0;
        var cnt_b: i32 = 0;
        if (npk > 2) {
            for (0..npk - 2) |j| {
                const q = p[j];
                const d1 = p[j + 1] -% q;
                const d2 = p[j + 2] -% p[j + 1];
                const iv = intervalAt(bf, bi, q);
                if (truncI32(iv * 2.25) < d1 and d1 < 1 -% truncI32(iv * -2.75)) {
                    if (truncI32(iv * 1.35) < d2 and d2 < 1 -% truncI32(iv * -1.6500000000000001)) {
                        cnt_a += 1;
                        try list_a.append(alloc, q);
                    } else if (truncI32(iv * 1.8) < d2 and d2 < 1 -% truncI32(iv * -2.2)) {
                        cnt_a += 1;
                        try list_a.append(alloc, q);
                    }
                }
                if (truncI32(iv * 1.35) < d1 and d1 < 1 -% truncI32(iv * -1.6500000000000001)) {
                    cnt_b += 1;
                    try list_b.append(alloc, q);
                } else {
                    const lo = truncI32(iv * 0.9);
                    const hi = 1 -% truncI32(iv * -1.1);
                    if (lo < d1 and d1 < hi and lo < d2 and d2 < hi) cnt_b -= 1;
                }
            }
        }
        // The syncopation evidence, if there is enough of it.
        const marks: ?[]const i32 = if (cnt_a >= 11) list_a.items else if (cnt_b >= 81) list_b.items else null;

        // Half-beat test (dynamic_flag = 0 only): when more than half of
        // the reference peaks lie further than a quarter beat from the
        // grid, the grid moves by half a beat.
        {
            const period: f64 = frame_rate * (60.0 / @as(f64, tempo));
            const refs: []const i32 = marks orelse p;
            const tol = truncI32(period * 0.25);
            var off_count: i32 = 0;
            for (refs) |q| {
                const x = q -% win;
                const d = bf[nearest(bf, x)] -% x;
                if (tol < absI32(d)) off_count += 1;
            }
            const m: i32 = @truncate(@as(i64, @intCast(refs.len)));
            if (@divTrunc(m, 2) < off_count) {
                const half = period * 0.5;
                const shift = truncI32(half + 0.5);
                if (!(toF64(first_bf) > half * 0.9 + 0.5)) {
                    for (bf) |*v| v.* +%= shift;
                } else {
                    for (bf) |*v| v.* -%= shift;
                }
                if (bf[0] < 1) bf[0] = 1;
                shifted = true;
            }
        }
        if (shifted and prepended and n < 3) return error.UndefinedInBinary;

        // Score of each of the four bar phases.
        var score = [4]f64{ 0, 0, 0, 0 };
        const p0: i32 = p[0];
        {
            const w0: i32 = if (p0 <= win) p0 else win;
            const iv0 = intervalAt(bf, bi, p0);
            const lo1 = truncI32(iv0 * 0.9 + 0.5);
            const hi1 = truncI32(iv0 * 1.1 + 0.5);
            const lo2 = truncI32(iv0 * 1.8 + 0.5);
            const hi2 = truncI32(iv0 * 2.2 + 0.5);
            const h0 = toF64(peaks[@intCast(p0)]);
            var d: i32 = if (npk < 2) 0 else p[1] -% p0;
            if (lo1 <= d and d <= hi1) score[nearest(bf, p0 -% w0) & 3] = h0 + h0;
            if (lo2 <= d and d <= hi2) score[nearest(bf, p0 -% w0) & 3] = h0 + h0;
            d = if (npk < 3) 0 else p[2] -% p0;
            if (lo1 <= d and d <= hi1) score[nearest(bf, p0 -% w0) & 3] = h0 + h0;
        }
        var max_peak: f64 = toF64(peaks[@intCast(p0)]);
        for (p[1..]) |q| {
            const h = toF64(peaks[@intCast(q)]);
            if (!(h <= max_peak)) max_peak = h;
        }
        // A peak after a pause of more than seven beats marks a bar start.
        if (npk > 2) {
            for (1..npk - 1) |j| {
                const q = p[j];
                const iv = intervalAt(bf, bi, q);
                if (!(iv * 7.0 < toF64(q) - toF64(p[j - 1]))) continue;
                const dn = p[j + 1] -% q;
                const h = toF64(peaks[@intCast(q)]);
                if (dn < truncI32(iv * 1.8 + 0.5) or truncI32(iv * 2.2 + 0.5) < dn) {
                    if (max_peak * 0.6 < h) {
                        const s = &score[nearest(bf, q -% win) & 3];
                        s.* = h + s.*;
                    }
                } else {
                    const s = &score[nearest(bf, q -% win) & 3];
                    s.* = h + s.*;
                }
            }
        }
        if (marks) |list| {
            for (list) |q| {
                const s = &score[nearest(bf, q -% win) & 3];
                s.* = s.* + 983.04;
            }
        }

        var best: usize = 0;
        var top: f64 = 0.0;
        for (score, 0..) |s, i| {
            if (s > top) {
                top = s;
                best = i;
            }
        }
        if (top == 0.0) best = nearest(bf, p0) & 3;

        // Renumber, and apply the half-beat move to the sample positions.
        var phase: u32 = @intCast(4 - best);
        var delta: i32 = 0;
        if (shifted) {
            const k: usize = if (prepended) 2 else 1;
            delta = bf[k] *% hop -% beats.items[1].pos;
        }
        if (prepended) phase = @intCast((5 - best) & 3);
        for (beats.items) |*b| {
            b.pos +%= delta;
            b.number = @intCast((phase & 3) + 1);
            phase += 1;
        }

        {
            const last = beats.items[n - 1];
            if (last.pos < self.total) {
                const step = truncI32(@as(f64, last.interval_ms) * toF64(self.rate) * 0.001 + 0.5);
                if (last.pos +% step < self.total) {
                    var nb = last;
                    nb.pos = last.pos +% step;
                    nb.number = @rem(last.number, 4) + 1;
                    try beats.append(alloc, nb);
                }
            } else {
                beats.items.len -= 1;
            }
        }
        {
            const head = beats.items[0];
            if (head.pos < 0) {
                _ = beats.orderedRemove(0);
            } else {
                const step = truncI32(@as(f64, head.interval_ms) * toF64(self.rate) * 0.001 + 0.5);
                if (head.pos -% step >= 0) {
                    var nb = head;
                    nb.pos = head.pos -% step;
                    nb.number = @rem(head.number +% 2, 4) + 1;
                    try beats.insert(alloc, 0, nb);
                }
            }
        }
    }
};

fn absI32(x: i32) i32 {
    // The binary's branchless form, which leaves `minInt` as it is.
    const s = x >> 31;
    return (x ^ s) -% s;
}

/// Interval of the last grid beat at or before frame `x`, of the first
/// beat when there is none.
fn intervalAt(bf: []const i32, bi: []const f64, x: i32) f64 {
    var lo: i32 = 0;
    var hi: i32 = @as(i32, @intCast(bf.len)) - 1;
    while (lo <= hi) {
        const mid = @divTrunc(hi - lo, 2) + lo;
        if (bf[@intCast(mid)] <= x) lo = mid + 1 else hi = mid - 1;
    }
    return bi[@intCast(@max(hi, 0))];
}

/// Index of the grid beat nearest to frame `x`: the last beat whose
/// midpoint with its predecessor is at or before `x`, 0 when there is
/// none.
fn nearest(bf: []const i32, x: i32) usize {
    var lo: i32 = 0;
    var hi: i32 = @as(i32, @intCast(bf.len)) - 1;
    while (lo <= hi) {
        const mid = @divTrunc(hi - lo, 2) + lo;
        const m: i32 = if (mid == 0) bf[0] else @divTrunc(bf[@intCast(mid - 1)] +% bf[@intCast(mid)], 2);
        if (m <= x) lo = mid + 1 else hi = mid - 1;
    }
    return @intCast(@max(hi, 0));
}
