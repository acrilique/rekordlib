// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

//! Onset/interval detector of rekordbox 6.8.6's beat-grid analyzer
//! (`peakss::BeatSensorSignal`), transcribed from the machine code and
//! bit-exact against it.
//!
//! The mono signal is split into six bands (four biquad cascades, plus two
//! "moving average removed" copies of the low and the high band). Each band
//! is rectified, averaged over 8 samples and fed to a peak tracker with a
//! decaying threshold. Every completed peak yields the interval to the
//! previous peak of the band (in ms); the interval matcher tries to explain
//! the last intervals of the band as multiples of one beat length. Bands
//! that found a beat length vote in a tempo histogram, and when the vote is
//! conclusive every agreeing band appends its matched peaks to the event
//! list, which is the input of the tempo estimator.
//!
//! Binary entry points: init `0x1404ac8c0` → `0x1416e7b80`, per chunk
//! `0x1404ab630`, interval matcher `0x1416e7500`, event sink
//! (`PreChecker`) `0x1404ac420`.

const std = @import("std");
const msvc = @import("msvc.zig");

/// One detector event, in the binary's 24-byte layout (the element of the
/// `std::vector` at `Analyzer+0xb0`).
pub const Event = extern struct {
    /// Sample position of the peak (a multiple of 8).
    pos: i32,
    /// Distance to the previous peak of the same band in beats of
    /// `interval_ms`, rounded to a quarter beat.
    beats: f32,
    /// Beat length the band had matched when the event was emitted, in ms.
    interval_ms: f32,
    /// `(emission sequence number << 8) | strength`, where strength is the
    /// number of consecutive intervals explained by `interval_ms`, plus 2.
    serial: u32,
    /// Index of the band that produced the event (0..5).
    band: u32,
    /// Never written by the binary except for its low byte (0): the upper
    /// three bytes are stale stack contents, `0x3fa47a` in every reference
    /// run. Reproduced as that constant.
    pad: u32,
};

comptime {
    std.debug.assert(@sizeOf(Event) == 24);
}

/// Value of [Event.pad](#Event) in the reference runs.
pub const event_pad: u32 = 0x3fa47a00;

/// Number of bands the detector runs (the first dword of the binary's
/// detector object, which the tempo estimator receives next to the events).
pub const band_count = 6;

/// Averaging factor: the trackers run once every 8 samples.
const decimation = 8;

/// Entries in the per-band ring of recent peaks.
const ring_len = 32;

const f32_max: f32 = @bitCast(@as(u32, 0x7f7fffff));

/// `cvttss2si` with a 32-bit destination: truncation toward zero, and the
/// "integer indefinite" value for NaN and out-of-range inputs.
fn trunc32(x: f32) i32 {
    if (!(x > -2147483904.0 and x < 2147483648.0)) return std.math.minInt(i32);
    return @intFromFloat(x);
}

/// `cvttsd2si` (64-bit destination), then keeping the low dword.
fn truncD(x: f64) i32 {
    if (!(x > -9223372036854777856.0 and x < 9223372036854775808.0)) return 0;
    const v: i64 = @intFromFloat(x);
    return @truncate(v);
}

/// `cvttss2si` with a 64-bit destination, then keeping the low dword.
fn truncS(x: f32) i32 {
    if (!(x > -9223373136366403584.0 and x < 9223372036854775808.0)) return 0;
    const v: i64 = @intFromFloat(x);
    return @truncate(v);
}

/// The tolerance used throughout: 4 % of an interval, at most 20 ms.
fn tolerance(interval: f32) f32 {
    @setFloatMode(.strict);
    const t: f64 = @as(f64, interval) * 0.04;
    // minsd: the second operand wins unless the first is smaller.
    return @floatCast(if (t < 20.0) t else 20.0);
}

/// Whether `t`, its double or its half lies within `tol` of `interval`.
fn compatible(t: f32, interval: f32, tol: f32) bool {
    @setFloatMode(.strict);
    if (!(@abs(t - interval) > tol)) return true;
    if (!(@abs((t + t) - interval) > tol)) return true;
    if (!(@abs(t * 0.5 - interval) > tol)) return true;
    return false;
}

/// The binary's `sinh` (`0x141b4b158`, MSVC runtime). Only the branch for
/// `0 <= x < 1` is transcribed, where the table terms are sinh(0) = 0 and
/// cosh(0) = 1; the band-pass design stays well inside it for every rate
/// above 2 kHz. Elsewhere `std.math.sinh` stands in.
fn msSinh(x: f64) f64 {
    @setFloatMode(.strict);
    if (!(x >= 0x1p-28 and x < 1.0)) return std.math.sinh(x);
    const c = struct {
        fn c(bits: u64) f64 {
            return @bitCast(bits);
        }
    }.c;
    const y = x;
    const y2 = y * y;
    const y_hi: f64 = @bitCast(@as(u64, @bitCast(y)) & 0xfffffffff8000000);
    var p = y2 * c(0x3d6b4125921ea08b);
    p += c(0x3de611cb2bdcb7be);
    p *= y2;
    p += c(0x3e5ae6460fbe61c0);
    p *= y2;
    p += c(0x3ec71de3a4e13e7d);
    p *= y2;
    p += c(0x3f2a01a01a01ee80);
    p *= y2;
    p += c(0x3f811111111110fd);
    p *= y2;
    p += c(0x3fc5555555555555);
    const y3 = y2 * y;
    const lo = y - y_hi;
    // sinh(n) terms vanish for n = 0; what is left is cosh(0) * (tail + head).
    return (p * y3 + lo) + y_hi;
}

/// One biquad section (binary: 0x58 bytes, coefficients at `+0x08..+0x30`,
/// history at `+0x38..+0x50`).
const Biquad = struct {
    b0: f64 = 1,
    b1: f64 = 0,
    b2: f64 = 0,
    a1: f64 = 0,
    a2: f64 = 0,
    x2: f64 = 0,
    x1: f64 = 0,
    y2: f64 = 0,
    y1: f64 = 0,

    /// RBJ low-pass (`0x1416d2fd0`).
    fn lowPass(freq: f32, rate: f32, q: f32) Biquad {
        @setFloatMode(.strict);
        const w = (@as(f64, freq) * two_pi) / @as(f64, rate);
        const sc = msvc.sinCos(w);
        const s = sc.sin;
        const c = sc.cos;
        const alpha = s * (0.5 / @as(f64, q));
        const t = 1.0 - c;
        const d = alpha + 1.0;
        const inv = 1.0 / d;
        const b0 = (0.5 / d) * t;
        return .{ .b0 = b0, .b1 = t / d, .b2 = b0, .a1 = (c * -2.0) * inv, .a2 = (1.0 - alpha) * inv };
    }

    /// RBJ high-pass (`0x1416d30b0`).
    fn highPass(freq: f32, rate: f32, q: f32) Biquad {
        @setFloatMode(.strict);
        const w = (@as(f64, freq) * two_pi) / @as(f64, rate);
        const sc = msvc.sinCos(w);
        const s = sc.sin;
        const c = sc.cos;
        const alpha = s * (0.5 / @as(f64, q));
        const t = -1.0 - c;
        const d = alpha + 1.0;
        const inv = 1.0 / d;
        const b0 = ((c + 1.0) * 0.5) / d;
        return .{ .b0 = b0, .b1 = t / d, .b2 = b0, .a1 = (c * -2.0) * inv, .a2 = (1.0 - alpha) * inv };
    }

    /// RBJ band-pass around 150 Hz, 1.5 octaves wide (`0x1416d2550`).
    fn bandPass(rate: f32) Biquad {
        @setFloatMode(.strict);
        const w = 942.477796076937 / @as(f64, rate);
        const sc = msvc.sinCos(w);
        const s = sc.sin;
        const c = sc.cos;
        const alpha = msSinh((w * 0.5198603854199589) / s) * s;
        const d = alpha + 1.0;
        return .{
            .b0 = alpha / d,
            .b1 = 0,
            .b2 = (-1.0 / d) * alpha,
            .a1 = c * (-2.0 / d),
            .a2 = (1.0 - alpha) / d,
        };
    }

    /// Direct form I over a block (`0x1416d2b70`).
    fn process(self: *Biquad, in: []const f64, out: []f64) void {
        @setFloatMode(.strict);
        var x1 = self.x1;
        var x2 = self.x2;
        var y1 = self.y1;
        var y2 = self.y2;
        for (in, out) |x, *o| {
            const y = (((self.b0 * x + self.b1 * x1) + self.b2 * x2) - self.a1 * y1) - self.a2 * y2;
            o.* = y;
            x2 = x1;
            x1 = x;
            y2 = y1;
            y1 = y;
        }
        self.x1 = x1;
        self.x2 = x2;
        self.y1 = y1;
        self.y2 = y2;
    }
};

/// The binary's 2π (truncated to 15 digits).
const two_pi: f64 = 6.28318530717958;

/// Peak tracker of one band (binary: 0x78 bytes, array at detector `+0x20`).
pub const Band = struct {
    /// `+0x00`: 0 = waiting for the level to reach the threshold, 1 = inside
    /// a peak.
    state: i32 = 0,
    /// `+0x04`: samples without a new maximum that end a peak (0.29 s).
    hold: u32,
    /// `+0x08`: the decaying threshold.
    threshold: f32 = 0.001,
    /// `+0x0c`: threshold decay per sample.
    slope: f32 = 0,
    /// `+0x10`: threshold decay per tracker step.
    decay: f32 = 0,
    /// `+0x14`: lower bound of the threshold.
    floor: f32 = 0.001,
    /// `+0x18`: decay phase (0 = holding after a peak, 1 = first ramp set).
    phase: i32 = 0,
    /// `+0x1c`: samples the current phase lasts.
    phase_len: i32 = 0,
    /// `+0x20`: threshold after a peak, relative to the peak.
    k_peak: f32 = 0.75,
    /// `+0x24`: target of the first ramp, relative to the peak.
    k_first: f32 = 0.5,
    /// `+0x28`: target of the later ramps, relative to the threshold.
    k_later: f32 = 0.5,
    /// `+0x2c`: hold after a peak (1.7 s).
    len_hold: i32,
    /// `+0x30`: length of the first ramp (1.3 s).
    len_first: i32,
    /// `+0x34`: length of the later ramps (1.3 s).
    len_later: i32,
    /// `+0x38`: position at which the current phase started.
    phase_start: i32 = 0,
    /// `+0x3c`: current position in samples.
    pos: i32 = 0,
    /// `+0x40`: samples per tracker step.
    step: i32 = decimation,
    /// `+0x44`: level of the current (or last) peak.
    peak: f32 = 0,
    /// `+0x48`: position of that peak.
    peak_pos: i32 = 0,
    /// `+0x4c`: position of the last new maximum.
    last_rise: i32 = 0,
    /// `+0x50`
    rate: u32,
    /// `+0x54`: band whose rectified signal this band copies, or -1 when it
    /// has a filter of its own.
    source: i32 = -1,
    /// `+0x58`, `+0x5c`, `+0x60`, `+0x68`, `+0x70`: moving-average removal
    /// (window, write index, running sum); empty window = disabled.
    window: []f32 = &.{},
    window_pos: usize = 0,
    window_sum: f32 = 0,
};

/// A completed peak in a band's ring (12 bytes in the binary).
pub const Peak = struct {
    pos: i32 = 0,
    level: f32 = 0,
    /// Interval to the previous peak of the band in ms (0 for the first).
    interval_ms: f32 = 0,
};

/// Interval matcher state of one band (binary: 0x40 bytes, array at
/// detector `+0x28`).
pub const Intervals = struct {
    /// `+0x00`: band index.
    index: u32,
    /// `+0x04`: last interval, replaced by the matched beat length when a
    /// match was found.
    interval_ms: f32 = 0,
    /// `+0x08`, `+0x10`, `+0x14`, `+0x18`: ring of the last peaks, write
    /// index and fill count.
    ring: [ring_len]Peak = @splat(.{}),
    write: i32 = 0,
    count: i32 = 0,
    /// `+0x20`: position of the last peak (0 = none yet).
    last_pos: i32 = 0,
    /// `+0x2d`: the last tracker step matched a beat length.
    matched: bool = false,
    /// `+0x30`: deviation of the matched beat length from the newest
    /// interval's own estimate.
    err: f32 = f32_max,
    /// `+0x34`: number of further intervals the beat length explains.
    run: i32 = 0,
    /// `+0x38`, `+0x3c`: level and position of the peak that matched.
    peak: f32 = 0,
    peak_pos: i32 = 0,
};

/// A row of the interval tables: an interval strictly inside `(lo, hi)` ms
/// may be `mult` beats.
const Range = struct { lo: f32, hi: f32, mult: f32 };

/// `0x143964a10`: candidates for the newest interval.
const head_ranges = [9]Range{
    .{ .lo = 500, .hi = 1276, .mult = 1.5 },
    .{ .lo = 468, .hi = 1071, .mult = 1.25 },
    .{ .lo = 923, .hi = 2142, .mult = 2.5 },
    .{ .lo = 290, .hi = 638, .mult = 0.75 },
    .{ .lo = 320, .hi = 860, .mult = 1.0 },
    .{ .lo = 290, .hi = 428, .mult = 0.5 },
    .{ .lo = 666, .hi = 1714, .mult = 2.0 },
    .{ .lo = 1500, .hi = 3333, .mult = 4.0 },
    .{ .lo = 1125, .hi = 2580, .mult = 3.0 },
};

/// `0x143964a80`: candidates for the older intervals.
const tail_ranges = [9]Range{
    .{ .lo = 1500, .hi = 3333, .mult = 4.0 },
    .{ .lo = 923, .hi = 2142, .mult = 2.5 },
    .{ .lo = 666, .hi = 1714, .mult = 2.0 },
    .{ .lo = 500, .hi = 1276, .mult = 1.5 },
    .{ .lo = 468, .hi = 1071, .mult = 1.25 },
    .{ .lo = 320, .hi = 860, .mult = 1.0 },
    .{ .lo = 290, .hi = 638, .mult = 0.75 },
    .{ .lo = 290, .hi = 428, .mult = 0.5 },
    .{ .lo = 1125, .hi = 2580, .mult = 3.0 },
};

/// Result of one [matchIntervals](#matchIntervals) call.
const Match = struct {
    /// Where to resume in `head_ranges` for the next candidate.
    next: i32,
    interval_ms: f32,
    err: f32,
    run: i32,
};

/// `0x1416e7500`: tries to read the newest interval `ms` as a multiple of a
/// beat, starting with row `start` of `head_ranges`, such that the older
/// intervals of the ring complete it to exactly one bar (4 beats; 8 or 16
/// when the multiples overshoot). Returns null when no row is left.
fn matchIntervals(iv: *const Intervals, ms: f32, start: i32) ?Match {
    @setFloatMode(.strict);
    const cap: i32 = ring_len;
    var next: i32 = start;
    if (next >= 9) return null;
    while (true) {
        // Next candidate multiple for the newest interval.
        var idx = next;
        while (true) : (idx += 1) {
            if (idx >= 9) return null;
            const r = head_ranges[@intCast(idx)];
            if (ms > r.lo and ms < r.hi) break;
        }
        next = idx + 1;
        var mult = head_ranges[@intCast(idx)].mult;
        const unit = ms / mult;
        const tol = tolerance(unit);
        var target: f32 = if (mult >= 4.0) 8.0 else 4.0;

        var sum = ms;
        var k: i32 = 0;
        candidate: while (true) {
            const e = iv.ring[@intCast(@rem(iv.write - k - 1 + cap, cap))].interval_ms;
            // A multiple for this older interval that agrees with `unit`.
            var j: usize = 0;
            const m = while (true) {
                while (true) : (j += 1) {
                    if (j >= 9) break :candidate;
                    const r = tail_ranges[j];
                    if (e > r.lo and e < r.hi) break;
                }
                const cand = tail_ranges[j].mult;
                j += 1;
                if (!(@abs(e / cand - unit) >= tol)) break cand;
            };
            mult += m;
            sum += e;
            if (mult == target) {
                var run = k + 1;
                const avg = sum / target;
                const err = @abs(avg - unit);
                const inv = 1.0 / avg;
                const tol2 = tolerance(avg);
                var p = cap - 1 + (iv.write - run);
                var t = run + 2;
                // Count the further intervals `avg` explains.
                while (true) {
                    const e2 = iv.ring[@intCast(@rem(p, cap))].interval_ms;
                    var q = @as(f32, @floatFromInt(trunc32(inv * e2 * 4.0 + 0.5))) * 0.25;
                    if (q > 2.5) q = @floatFromInt(trunc32(q + 0.5));
                    // minss: 4.0 unless q is smaller.
                    q = if (q < 4.0) q else 4.0;
                    if (@abs(e2 / q - avg) >= tol2) break;
                    t += 1;
                    run += 1;
                    p -= 1;
                    if (t - 1 >= iv.count) break;
                    if (t >= 32) break;
                }
                return .{ .next = next, .interval_ms = avg, .err = err, .run = run };
            }
            if (mult > target) {
                if (!(target > 4.0)) break;
                if (target >= 16.0) break;
                if (mult >= 16.0) break;
                target += target;
            } else if (mult >= target) {
                break;
            }
            k += 1;
            if (k + 1 >= iv.count) break;
            if (!(k + 2 < 32)) break;
        }
        if (next >= 9) return null;
    }
}

/// The detector. Feed it the mono signal in chunks, then read
/// [events](#Detector.events).
pub const Detector = struct {
    alloc: std.mem.Allocator,
    rate: u32,
    /// `+0x54`: samples per internal block (`rate / 75`).
    chunk: usize,
    /// `+0x58`: samples seen so far.
    counter: i32 = 0,
    /// `+0x5c`: first sample (1-based) the trackers look at.
    start: i32 = 0,
    /// `+0x60`: the trackers stop once `counter` reaches this (the
    /// analyzer's `total`).
    limit: i32,
    /// `+0x18`: per-band biquad cascades (bands 4 and 5 have none).
    filter_store: [10]Biquad,
    /// `+0x20`
    bands: [band_count]Band,
    /// `+0x28`
    intervals: [band_count]Intervals,
    /// `+0x08`: rectified band signals of the current block.
    bufs: [band_count][]f32,
    scratch: [2][]f64,
    /// `+0x30`: per-band sums of the current tracker step.
    acc: [band_count]f32 = @splat(0),
    /// `+0x3c`: samples in the current tracker step.
    acc_count: i32 = 0,
    /// `+0x40`, `+0x44`, `+0x48`: beat length, peak position and peak
    /// level of the band that led the last conclusive vote.
    best_interval_ms: f32 = 0,
    best_pos: i32 = 0,
    best_peak: f32 = 0,
    /// `+0x4c`: samples fed since that vote (counted per feed call).
    since_vote: i32 = 0,
    /// `+0x64`: tempo histogram, one bin per BPM.
    hist: [256]i32 = @splat(0),
    /// `+0x464`, `+0x468`: lowest and highest bin in use.
    hist_min: i32 = 200,
    hist_max: i32 = 40,
    /// `PreChecker+0x1c`: emission counter, see [Event.serial](#Event).
    serial: u32 = 0,
    /// The vector at `Analyzer+0xb0`.
    list: std.ArrayList(Event) = .empty,

    // Locals of the binary's routine that survive between tracker steps
    // (only read after being written in the same step).
    lead_interval: f32 = 0,
    lead_bin: i32 = 0,

    /// Sets up the detector for `rate` Hz. `limit` is the analyzer's
    /// `total` (frame count minus one): samples from the `limit`-th on are
    /// ignored by the trackers.
    pub fn init(alloc: std.mem.Allocator, rate: u32, limit: i32) !Detector {
        @setFloatMode(.strict);
        const rate_i: i32 = @bitCast(rate);
        const rate_f: f32 = @floatFromInt(rate_i);
        const rate_uf: f32 = @floatFromInt(rate);
        const chunk: usize = @intCast(@max(@divTrunc(rate_i, 75), 0));

        var self: Detector = .{
            .alloc = alloc,
            .rate = rate,
            .chunk = chunk,
            .limit = limit,
            .filter_store = undefined,
            .bands = undefined,
            .intervals = undefined,
            .bufs = @splat(&.{}),
            .scratch = @splat(&.{}),
        };
        for (&self.bands, &self.intervals, 0..) |*b, *iv, i| {
            b.* = .{
                .hold = @bitCast(truncS(rate_uf * 0.29)),
                .len_hold = truncS(rate_f * 1.7),
                .len_first = truncS(rate_f * 1.3),
                .len_later = truncS(rate_f * 1.3),
                .rate = rate,
            };
            iv.* = .{ .index = @intCast(i) };
        }

        const q: f32 = 0.70710677;
        const low: f32 = 283.0;
        const high: f32 = 7900.0;
        self.filter_store = .{
            Biquad.lowPass(low, rate_f, q),   Biquad.lowPass(low, rate_f, q),
            Biquad.bandPass(rate_f),          Biquad.bandPass(rate_f),
            Biquad.highPass(low, rate_f, q),  Biquad.lowPass(high, rate_f, q),
            Biquad.highPass(low, rate_f, q),  Biquad.lowPass(high, rate_f, q),
            Biquad.highPass(high, rate_f, q), Biquad.highPass(high, rate_f, q),
        };

        errdefer self.deinit();
        for (&self.bufs) |*b| {
            b.* = try alloc.alloc(f32, chunk);
            @memset(b.*, 0);
        }
        for (&self.scratch) |*s| s.* = try alloc.alloc(f64, chunk);
        // `0x1404b58f0`: bands 4 and 5 are bands 0 and 3 minus their mean
        // over 1 ms and 0.2 ms.
        try self.setWindow(4, 0, 1.0);
        try self.setWindow(5, 3, 0.2);
        return self;
    }

    fn setWindow(self: *Detector, band: usize, source: i32, ms: f32) !void {
        @setFloatMode(.strict);
        const b = &self.bands[band];
        const secs = ms * @as(f32, 0.001);
        var n = trunc32(@as(f32, @floatFromInt(b.rate)) * secs + 0.5);
        if (n < 2) n = 2;
        b.window = try self.alloc.alloc(f32, @intCast(n));
        @memset(b.window, 0);
        b.source = source;
    }

    pub fn deinit(self: *Detector) void {
        for (&self.bands) |*b| self.alloc.free(b.window);
        for (self.bufs) |b| self.alloc.free(b);
        for (self.scratch) |s| self.alloc.free(s);
        self.list.deinit(self.alloc);
        self.* = undefined;
    }

    /// The events emitted so far, ordered by position.
    pub fn events(self: *const Detector) []const Event {
        return self.list.items;
    }

    /// The cascade of band `b` (0..3) inside `filter_store`.
    fn cascade(self: *Detector, b: usize) []Biquad {
        return switch (b) {
            0 => self.filter_store[0..2],
            1 => self.filter_store[2..4],
            2 => self.filter_store[4..8],
            else => self.filter_store[8..10],
        };
    }

    /// Processes `mono` (`(L + R) * 2^-16` of s16-ranged samples); the
    /// analyzer passes one chunk of at most `rate / 75` samples per call.
    /// Returns whether a vote was conclusive during the call.
    pub fn feed(self: *Detector, mono: []const f32) !bool {
        @setFloatMode(.strict);
        var voted = false;
        self.since_vote +%= @as(i32, @intCast(mono.len));
        var rest = mono;
        while (rest.len > 0) {
            const n = @min(rest.len, self.chunk);
            if (n == 0) break;
            const in = rest[0..n];
            rest = rest[n..];
            self.splitBands(in);

            for (0..n) |i| {
                self.counter +%= 1;
                if (self.counter < self.start) continue;
                if (self.counter >= self.limit) break;
                for (&self.acc, self.bufs) |*a, buf| a.* = buf[i] + a.*;
                self.acc_count += 1;
                if (self.acc_count < decimation) continue;
                self.acc_count = 0;
                if (try self.step()) voted = true;
            }
        }
        return voted;
    }

    /// Fills `bufs[*][0..in.len]` from one block of input.
    fn splitBands(self: *Detector, in: []const f32) void {
        @setFloatMode(.strict);
        const n = in.len;
        for (&self.bands, 0..) |*band, b| {
            const out = self.bufs[b][0..n];
            if (band.source < 0) {
                // `0x1416d3230`: the cascade runs in f64, ping-ponging
                // between two scratch blocks.
                for (self.scratch[0][0..n], in) |*d, s| d.* = s;
                var cur: usize = 0;
                for (self.cascade(b)) |*sec| {
                    sec.process(self.scratch[cur][0..n], self.scratch[cur ^ 1][0..n]);
                    cur ^= 1;
                }
                for (out, self.scratch[cur][0..n]) |*o, d| o.* = @abs(@as(f32, @floatCast(d)));
            } else {
                @memcpy(out, self.bufs[@intCast(band.source)][0..n]);
            }
            if (band.window.len != 0) {
                const len_f: f32 = @floatFromInt(band.window.len);
                for (out) |*o| {
                    const x = o.*;
                    const sum = (x - band.window[band.window_pos]) + band.window_sum;
                    band.window_sum = sum;
                    band.window[band.window_pos] = x;
                    band.window_pos = (band.window_pos + 1) % band.window.len;
                    const y = x - sum / len_f;
                    // maxss against +0.0
                    o.* = if (y > 0.0) y else 0.0;
                }
            }
        }
    }

    /// One tracker step (every 8 samples): peak tracking per band, then the
    /// tempo vote. Returns whether the vote was conclusive.
    fn step(self: *Detector) !bool {
        @setFloatMode(.strict);
        for (&self.bands, &self.intervals, &self.acc) |*b, *iv, *a| {
            const v = a.* / @as(f32, @floatFromInt(@as(i32, decimation)));
            a.* = 0;
            iv.matched = false;
            b.pos +%= b.step;
            const pos = b.pos;
            var thr = b.threshold - b.decay;
            b.threshold = thr;
            if (b.state == 0) {
                if (thr < b.floor) {
                    thr = b.floor;
                    b.threshold = thr;
                }
                if (pos -% b.phase_start > b.phase_len) ramp: {
                    var target: f32 = undefined;
                    var len: i32 = undefined;
                    if (b.phase == 0) {
                        target = b.peak * b.k_first;
                        len = b.len_first;
                        b.phase = 1;
                    } else if (b.phase == 1) {
                        len = b.len_later;
                        target = thr * b.k_later;
                    } else break :ramp;
                    b.phase_len = len;
                    b.phase_start = pos;
                    const slope = (thr - target) / @as(f32, @floatFromInt(@as(u32, @bitCast(len))));
                    b.slope = slope;
                    b.decay = @as(f32, @floatFromInt(b.step)) * slope;
                }
                if (v >= thr) {
                    b.peak = v;
                    b.peak_pos = pos;
                    b.last_rise = pos;
                    b.phase_len = b.len_hold;
                    b.threshold = v * b.k_peak;
                    b.phase = 0;
                    b.slope = 0;
                    b.decay = 0;
                    b.phase_start = pos;
                    b.state = 1;
                }
            } else if (b.state == 1) {
                if (v > b.peak) {
                    b.peak = v;
                    b.phase_len = b.len_hold;
                    b.peak_pos = pos;
                    b.last_rise = pos;
                    b.threshold = v * b.k_peak;
                    b.phase = 0;
                    b.slope = 0;
                    b.decay = 0;
                    b.phase_start = pos;
                }
                const quiet: u32 = @bitCast(pos -% b.last_rise);
                if (quiet >= b.hold) {
                    // The peak is complete.
                    b.state = 0;
                    const prev = iv.last_pos;
                    iv.last_pos = b.peak_pos;
                    const dist: u32 = @bitCast(b.peak_pos -% prev);
                    var ms = (@as(f32, 1000.0) / @as(f32, @floatFromInt(b.rate))) * @as(f32, @floatFromInt(dist));
                    if (prev == 0) {
                        ms = 0;
                    } else {
                        iv.interval_ms = ms;
                        var best_run: i32 = 0;
                        var found = false;
                        var from: i32 = 0;
                        while (matchIntervals(iv, ms, from)) |m| {
                            if (m.interval_ms >= min_beat_ms and best_run < m.run) {
                                iv.interval_ms = m.interval_ms;
                                best_run = m.run;
                                found = true;
                                iv.err = m.err;
                                iv.run = m.run;
                            }
                            from = m.next;
                        }
                        iv.matched = found;
                    }
                    if (iv.count < ring_len) iv.count += 1;
                    iv.ring[@intCast(iv.write)] = .{ .pos = b.peak_pos, .level = b.peak, .interval_ms = ms };
                    iv.write = @rem(iv.write + 1, ring_len);
                    if (iv.matched) {
                        iv.peak = b.peak;
                        iv.peak_pos = b.peak_pos;
                    }
                }
            }
        }

        var lead: ?*Intervals = null;
        var lead_err: f32 = f32_max;
        for (&self.intervals) |*iv| {
            if (!iv.matched) continue;
            const bin = trunc32(@as(f32, 60000.0) / iv.interval_ms + 0.5);
            var w = trunc32(@as(f32, 4.0) / (iv.err + 1.0));
            if (w <= 0) w = 1;
            // Matched beat lengths are at least `min_beat_ms`, so the bin
            // is at most 180; the binary does not check.
            self.hist[@intCast(bin)] +%= w;
            if (bin < self.hist_min) self.hist_min = bin;
            if (bin > self.hist_max) self.hist_max = bin;
            if (iv.err < lead_err) {
                self.lead_interval = iv.interval_ms;
                lead_err = iv.err;
                lead = iv;
                self.lead_bin = bin;
            }
        }
        var top = self.histTop();
        var t = @as(f32, 60000.0) / @as(f32, @floatFromInt(top));
        if (lead != null) {
            const li = self.lead_interval;
            const tol = tolerance(li);
            if (top > 0) {
                while (true) {
                    if (compatible(t, li, tol)) break;
                    if (self.hist[@intCast(self.lead_bin)] < 3) {
                        lead = null;
                        break;
                    }
                    // The leader disagrees with the histogram's top but has
                    // support: drop every bin it is not compatible with.
                    const lo = self.hist_min;
                    const hi = self.hist_max;
                    self.hist_min = 200;
                    self.hist_max = 40;
                    var c = lo;
                    while (c <= hi) : (c += 1) {
                        const tc = @as(f32, 60000.0) / @as(f32, @floatFromInt(c));
                        const slot = &self.hist[@intCast(c)];
                        if (compatible(tc, li, tol)) {
                            if (slot.* != 0) {
                                if (c < self.hist_min) self.hist_min = c;
                                if (c > self.hist_max) self.hist_max = c;
                            }
                        } else {
                            slot.* = 0;
                        }
                    }
                    top = self.histTop();
                    t = @as(f32, 60000.0) / @as(f32, @floatFromInt(top));
                    if (top <= 0) break;
                }
            }
            if (top < 0 or self.hist[@intCast(top)] < 3) {
                lead = null;
            } else if (lead != null) {
                for (&self.intervals) |*iv| {
                    if (!iv.matched) continue;
                    if (!compatible(t, iv.interval_ms, tolerance(iv.interval_ms))) iv.matched = false;
                }
            }
        }
        if (top < 0) lead = null;
        const l = lead orelse return false;

        self.best_interval_ms = l.interval_ms;
        self.best_pos = l.peak_pos;
        self.best_peak = l.peak;
        self.since_vote = 0;
        for (&self.intervals) |*iv| {
            if (iv.matched) try self.emit(iv.interval_ms, iv);
        }
        return true;
    }

    /// `0x1404ab5d0`: the first fullest bin between `hist_min` and
    /// `hist_max`, or -1 when all are empty.
    fn histTop(self: *const Detector) i32 {
        var best: i32 = -1;
        var most: i32 = 0;
        var c = self.hist_min;
        while (c <= self.hist_max) : (c += 1) {
            const n = self.hist[@intCast(c)];
            if (n > most) {
                most = n;
                best = c;
            }
        }
        return best;
    }

    /// `0x1404ac420` (`PreChecker`): merges the newest `run + 2` peaks of
    /// the band into the event list, keeping it sorted by position. An
    /// existing event at the same position whose beat length is the same
    /// tempo (or half, or double), or unrelated to it, is replaced when the
    /// new one is stronger and otherwise wins.
    fn emit(self: *Detector, interval: f32, iv: *const Intervals) !void {
        @setFloatMode(.strict);
        var k: i32 = iv.run + 1;
        self.serial +%= @bitCast(iv.run +% 2);
        if (k >= 0) {
            const inv = @as(f32, 1.0) / interval;
            while (true) {
                const d = iv.write - k;
                k -= 1;
                const e = iv.ring[@intCast(@rem(d - 1 + ring_len, ring_len))];
                const beats = @as(f32, @floatFromInt(trunc32(inv * e.interval_ms * 4.0 + 0.5))) * 0.25;
                const items = self.list.items;
                var i: usize = items.len;
                while (i > 0 and items[i - 1].pos > e.pos) i -= 1;
                var skip = false;
                var p = i;
                while (p > 0) {
                    p -= 1;
                    if (items[p].pos != e.pos) break;
                    const fv = items[p].interval_ms;
                    const a = trunc32(@as(f32, 600000.0) / fv + 0.5);
                    const b = trunc32(inv * 600000.0 + 0.5);
                    var hit = a == b or a *% 2 == b or a == b *% 2;
                    if (!hit) {
                        const tol = tolerance(interval);
                        hit = tol < @abs(fv - interval) and
                            tol < @abs((fv + fv) - interval) and
                            tol < @abs(fv * 0.5 - interval);
                    }
                    if (hit) {
                        const mine: u8 = @truncate(self.serial);
                        const theirs: u8 = @truncate(items[p].serial);
                        if (mine <= theirs) {
                            skip = true;
                        } else {
                            _ = self.list.orderedRemove(p);
                            i -= 1;
                        }
                        break;
                    }
                }
                if (!skip) {
                    try self.list.insert(self.alloc, i, .{
                        .pos = e.pos,
                        .beats = beats,
                        .interval_ms = interval,
                        .serial = self.serial,
                        .band = iv.index,
                        .pad = event_pad,
                    });
                }
                if (k < 0) break;
            }
        }
        self.serial = (self.serial & 0xffffff00) +% 0x100;
    }
};

/// `DAT_143c1eea4`: shortest beat length a match may propose.
const min_beat_ms: f32 = 333.0;
