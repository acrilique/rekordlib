// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

//! Tempo and beat-list estimator of rekordbox 6.8.6's beat-grid analysis:
//! a bit-exact transcription of `BeatInfoAnalyzer::analyze`
//! (`FUN_1416e8230`) and its helpers, for the fixed-tempo mode the
//! analyzer runs in (the function's `dynamic` flag clear).
//!
//! The input is the list of events of the onset detector, each carrying a
//! position, the interval the detector measured there and the band it was
//! measured in. The estimator
//!
//! 1. histograms the intervals as tempos (1 BPM buckets, then 0.1 BPM
//!    buckets around the winner) and drops the events whose interval is
//!    neither near that tempo (or its double or half) nor near the
//!    interval of the event before them;
//! 2. repeats the histogram on what is left, which gives the tempo of the
//!    single segment a fixed-tempo track has;
//! 3. merges events closer than an eighth of a beat, keeping the one whose
//!    group is the stronger;
//! 4. searches the phase: the start position and interval (the tempo's,
//!    or 1 or 2 ms off) whose comb of expected positions meets the most
//!    events;
//! 5. walks the track in quarter beats, snapping to events, and lays beats
//!    out over a sliding window of 32 beats, remembering the first and the
//!    last beat that sit on an event;
//! 6. replaces everything by one uniform grid through those two beats,
//!    numbers the beats 1 to 4 and drops the ones outside the track.
//!
//! The tempo returned is the one of that final grid.

const std = @import("std");

/// One event of the onset detector, in the binary's 24-byte layout.
pub const Event = extern struct {
    /// Sample index.
    pos: i32,
    /// Weight of the event; not read by the estimator.
    weight: f32,
    /// Interval measured at the event, in milliseconds.
    interval_ms: f32,
    /// Group of the event in the bits above the low byte, strength of the
    /// group in the low byte.
    id: i32,
    /// Band the interval was measured in, 0 to 5.
    band: i32,
    /// Not read by the estimator.
    w14: u32,
};

/// One beat, in the binary's 24-byte layout. The estimator leaves `f4` at
/// zero, `w10` at `0xffffffff` except on the two beats the grid was laid
/// through (their event's band), and `w14` at zero except on the first of
/// those two (1).
pub const Beat = @import("grid.zig").Beat;

/// What [estimate](#rekordlib.beatgrid.tempo.estimate) returns; the caller
/// owns `beats`.
pub const Result = struct {
    /// Tempo in BPM, zero when no grid was found.
    tempo: f32,
    beats: []Beat,
};

/// The two stack arguments the analyzer derives from its beat setting
/// (0x20): half of it, and half of it minus four.
pub const Options = struct {
    /// Beats laid out past the first one of a window before the window's
    /// interval is measured again (`param_6`).
    lead: i32 = 16,
    /// `param_7`; `lead + tail + 4` is the length of the window in beats.
    tail: i32 = 12,
};

/// Error of [estimate](#rekordlib.beatgrid.tempo.estimate).
/// `DegenerateInput` stands for inputs on which the binary itself reads
/// or writes outside its buffers or divides by zero (a band above 5 on an
/// event the walk snaps to, a negative group, a grid of zero or negative
/// step, ...); the detector does not produce them.
pub const Error = error{ OutOfMemory, DegenerateInput };

/// Offsets, in milliseconds, from an event to the beat it marks, by band
/// (`FUN_1404b5ae0`).
const band_offset_ms = [6]f64{ -30.0, -20.0, -3.0, -3.0, -20.0, -3.0 };

/// `cvttsd2si` with a 32-bit destination.
fn truncF64(x: f64) i32 {
    if (!(x > -2147483649.0 and x < 2147483648.0)) return std.math.minInt(i32);
    return @intFromFloat(x);
}

/// `cvttss2si` with a 32-bit destination.
fn truncF32(x: f32) i32 {
    if (!(x >= -2147483648.0 and x < 2147483648.0)) return std.math.minInt(i32);
    return @intFromFloat(x);
}

/// Not `@min`: like the instruction, `b` wins when either is a NaN.
fn minsd(a: f64, b: f64) f64 {
    return if (a < b) a else b;
}

/// Not `@max`, for the same reason as `minsd`.
fn maxsd(a: f64, b: f64) f64 {
    return if (a > b) a else b;
}

/// The carry flag after `comisd a, b`: below or unordered.
fn below(a: f64, b: f64) bool {
    return !(a >= b);
}

/// `|a - b|` the way `cdq; xor; sub` computes it.
fn absDiff(a: i32, b: i32) i32 {
    const v = a -% b;
    const s = v >> 31;
    return (v ^ s) -% s;
}

/// Index of the last record at or before `x` in a list sorted by `pos`,
/// 0 when all are after it, -1 when the list is empty (`FUN_1404b57e0`).
fn lastAtOrBefore(comptime T: type, list: []const T, x: i32) i32 {
    if (list.len == 0) return -1;
    var lo: i32 = 0;
    var hi: i32 = @as(i32, @intCast(list.len)) - 1;
    while (lo <= hi) {
        const mid = lo + @divTrunc(hi - lo, 2);
        if (list[@intCast(mid)].pos <= x) {
            lo = mid + 1;
        } else {
            hi = mid - 1;
        }
    }
    return if (hi != -1) hi else 0;
}

/// Index of the event nearest to `x` among those within `tol` of it,
/// looking no further than the first one after `x`; -1 when there is
/// none. The scan shared by `FUN_1416e6e20` and `FUN_1416e5cf0`.
fn nearestIndex(events: []const Event, x: i32, tol: i32) i32 {
    const a = lastAtOrBefore(Event, events, x);
    const b = lastAtOrBefore(Event, events, x +% tol);
    if (a < 0 and b < 0) return -1;
    var i: i32 = if (a >= 0) a else 0;
    const e: i32 = if (b >= 0) b else @as(i32, @intCast(events.len)) - 1;
    var best: i32 = std.math.maxInt(i32);
    var found: i32 = -1;
    while (i <= e) : (i += 1) {
        const p = events[@intCast(i)].pos;
        const d = absDiff(x, p);
        if (d <= tol) {
            if (d < best) found = i;
            if (p > x) break;
            if (d < best) best = d;
        }
    }
    return found;
}

/// `FUN_1416e6e20`: the index of the event nearest to `x` within `tol`,
/// or null when there is none or its position is negative.
fn snap(events: []const Event, x: i32, tol: i32) ?usize {
    const i = nearestIndex(events, x, tol);
    if (i < 0) return null;
    if (events[@intCast(i)].pos < 0) return null;
    return @intCast(i);
}

/// `peakss::BpmCountTbl`: a histogram of tempos in buckets of
/// `1 / scale` BPM.
fn CountTable(comptime n: usize, comptime scale: f64) type {
    return struct {
        counts: [n]i32,

        const Self = @This();

        fn bucket(interval_ms: f32) i32 {
            return @divTrunc(truncF64((600000.0 / @as(f64, interval_ms)) * scale + 5.0), 10);
        }

        fn add(t: *Self, interval_ms: f32) void {
            const b = bucket(interval_ms);
            // The binary's range check of the first event of a count is
            // an `||` that always holds, so there it writes outside the
            // table; the bucket is dropped here instead.
            if (b >= 0 and b < n) t.counts[@intCast(b)] += 1;
        }

        /// `FUN_1416e72e0`: counts the event at `start` and the ones
        /// after it that are no more than `window` samples later.
        fn count(t: *Self, events: []const Event, start: usize, window: i32) void {
            @memset(&t.counts, 0);
            t.add(events[start].interval_ms);
            const origin = events[start].pos;
            for (events[start + 1 ..]) |e| {
                if (window < e.pos -% origin) break;
                t.add(e.interval_ms);
            }
        }

        /// First fullest bucket of `[lo, hi)`, -1 when all are empty
        /// (`FUN_1416e7290`, and the loop of `FUN_1416e71a0`).
        fn fullest(t: *const Self, lo: i32, hi: i32) i32 {
            var best: i32 = 0;
            var at: i32 = -1;
            var i = lo;
            while (i < hi) : (i += 1) {
                const c = t.counts[@intCast(i)];
                if (c > best) {
                    best = c;
                    at = i;
                }
            }
            return at;
        }

        /// `FUN_1416e71a0` on a table with a nonzero exponent: the
        /// fullest bucket within one coarse bucket of `coarse`.
        fn fullestNear(t: *const Self, coarse: i32) i32 {
            var lo = truncF64((@as(f64, @floatFromInt(coarse)) - 1.0) * scale);
            var hi = truncF64((@as(f64, @floatFromInt(coarse)) + 1.0) * scale);
            if (lo < 1) lo = 0;
            if (n <= hi) hi = n;
            return t.fullest(lo, hi);
        }
    };
}

const CoarseTable = CountTable(400, 1.0);
const FineTable = CountTable(4000, 10.0);

/// Interval, in milliseconds, of the tempo most events from `start` on
/// agree on, to 0.1 BPM; null when the histograms are empty.
fn dominantInterval(coarse: *CoarseTable, fine: *FineTable, events: []const Event, start: usize, window: i32) ?f32 {
    coarse.count(events, start, window);
    const c = coarse.fullest(0, 400);
    if (c < 0) return null;
    fine.count(events, start, window);
    const f = fine.fullestNear(c);
    if (f < 0) return null;
    return @floatCast(600000.0 / @as(f64, @floatFromInt(f)));
}

/// Whether `x`, its double or its half lies strictly inside
/// `(center - tol, center + tol)`; `tol` is 4 % of `tol_of`, 20 at most.
fn nearInterval(x: f32, center: f32, tol_of: f32) bool {
    @setFloatMode(.strict);
    const tol: f32 = @floatCast(minsd(@as(f64, tol_of) * 0.04, 20.0));
    const lo = center - tol;
    const hi = tol + center;
    const twice = x + x;
    const half = x * 0.5;
    return (hi > x and x > lo) or (hi > twice and twice > lo) or (hi > half and half > lo);
}

/// The single segment of a fixed-tempo track: where the grid starts, its
/// interval, and what the phase search found for the walk.
const Segment = struct {
    pos: i32,
    interval_ms: f32,
    /// Quarter beats between two snaps to an event.
    period: i32,
    /// Beats between the start of the track and `pos`.
    lead_beats: i32,
};

/// `FUN_1416e5cf0`: walks from `start` to `end` in steps of `step`,
/// jumping onto the event nearest to each stop, and sums how close those
/// events were. `first` is the first event met, or -1.
fn combScore(events: []const Event, start: f64, end: f64, step: f64, tol: i32) struct { score: f64, first: f64 } {
    @setFloatMode(.strict);
    var score: f64 = 0.0;
    var first: f64 = -1.0;
    var x = start;
    if (!below(x, end)) return .{ .score = score, .first = first };
    while (true) {
        const xi = truncF64(x);
        const i = nearestIndex(events, xi, tol);
        if (i >= 0) {
            const p = events[@intCast(i)].pos;
            if (p >= 0) {
                x = @floatFromInt(p);
                score += @as(f64, @floatFromInt(tol -% absDiff(p, xi)));
                if (below(first, 0.0)) first = x;
            }
        }
        x += step;
        if (!below(x, end)) break;
    }
    return .{ .score = score, .first = first };
}

/// `FUN_1416e5eb0` for a single segment: tries the segment's interval,
/// then 1 and 2 ms either side, and combs of 4, 2 and 1 beats starting
/// every 96 samples of the first comb period; keeps the best start.
fn findPhase(events: []const Event, seg: *Segment, rate: i32, total: i32) void {
    @setFloatMode(.strict);
    const ms_to_samples = @as(f64, @floatFromInt(rate)) * 0.001;
    const min_tol = @divTrunc(rate, 20);
    const lo: f64 = 0.0;
    const hi: f64 = @floatFromInt(total);

    var best: f64 = 0.0;
    var best_pos: f64 = -1.0;
    var best_interval: f64 = 0.0;
    var best_mult: f64 = 0.0;
    var best_count: f64 = 0.0;
    var delta: f64 = 0.0;
    var first_try = true;
    var settled = false;

    while (true) {
        const interval = @as(f64, seg.interval_ms) + delta;
        const step = interval * ms_to_samples;
        var mult: f64 = 4.0;
        while (true) {
            const stride = mult * step;
            const limit = minsd(stride + lo, hi);
            if (below(lo, limit)) {
                var tol = truncF64(step * 0.125);
                if (tol <= min_tol) tol = min_tol;
                var x = lo;
                while (true) {
                    const r = combScore(events, x, hi, stride, tol);
                    if (r.score > best) {
                        const inv = 1.0 / step;
                        best_mult = mult * 4.0;
                        const p = if (below(r.first, 0.0)) x else r.first;
                        best_count = @floatFromInt(truncF64((p - lo) * inv));
                        best = r.score;
                        best_pos = p - best_count * step;
                        best_interval = interval;
                    }
                    x += 96.0;
                    if (!below(x, limit)) break;
                }
            }
            if (first_try and !below(best_pos, 0.0)) {
                var tol = truncF64(step * 0.125);
                if (tol <= min_tol) tol = min_tol;
                const need = @as(f64, @floatFromInt(tol)) * ((hi - lo) / step) * 0.5;
                if (mult * best > need) {
                    settled = true;
                    break;
                }
            }
            best += best;
            mult *= 0.5;
            if (!(mult >= 1.0)) break;
        }
        first_try = false;
        if (settled) break;
        while (below(mult, 4.0)) {
            mult += mult;
            best *= 0.5;
        }
        if (delta != 0.0) delta = -delta;
        if (!below(delta, 0.0)) delta += 1.0;
        if (!below(delta, 3.0)) break;
    }

    if (!below(best_pos, 0.0)) {
        seg.pos = truncF64(best_pos);
        seg.interval_ms = @floatCast(best_interval);
        seg.period = truncF64(best_mult);
        seg.lead_beats = truncF64(best_count);
    }
}

/// A beat of the walk: only its position and the band of the event it
/// sits on (-1 for none) outlive the walk.
const Mark = struct { pos: i32, band: i32 };

/// State of the walk (the main loop of `FUN_1416e8230`).
const Walk = struct {
    alloc: std.mem.Allocator,
    list: std.ArrayList(Mark) = .empty,
    /// Band of the event at each quarter beat of the window, -1 for none.
    bands: []i32,
    /// Quarter beats between two snaps to an event.
    period: i32,
    end: f64,
    /// Index of the first beat on an event, -1 for none (`local_208`).
    first: i32 = -1,
    /// Index of the last one after it, -1 for none (`local_198`).
    last: i32 = -1,

    fn len(w: *const Walk) i32 {
        return @intCast(w.list.items.len);
    }

    fn push(w: *Walk, pos: f64, band: i32) Error!void {
        try w.list.append(w.alloc, .{ .pos = truncF64(pos), .band = band });
    }

    /// Pushes the beat at `anchor`, with the band found `quarter` quarter
    /// beats into the window when a snap happened there, and tracks the
    /// first and last beat on an event.
    fn pushWindowBeat(w: *Walk, anchor: f64, quarter: i32) Error!void {
        var band: i32 = -1;
        const on_snap = @rem(quarter, w.period) == 0;
        if (on_snap) band = w.bands[@intCast(quarter)];
        try w.push(anchor, band);
        if (on_snap and isBand(band)) {
            const idx = w.len() - 1;
            if (w.first < 0) w.first = idx else w.last = idx;
        }
    }

    /// Lays the beats before the anchor back to the start of the track,
    /// then the anchor itself. Returns the adjusted base index.
    fn pushOpening(w: *Walk, anchor: f64, step: f64, lead_beats: i32, base_in: i32) Error!i32 {
        @setFloatMode(.strict);
        var base = base_in;
        if (lead_beats > -1) {
            var i: i32 = -1;
            while (true) {
                const p = truncF64(anchor - @as(f64, @floatFromInt(lead_beats -% i)) * step);
                // Beats before the last beat of the previous segment are
                // skipped; a single segment has none before it (0).
                if (p < 0) {
                    if (i >= 0) base -%= 1;
                } else {
                    try w.list.append(w.alloc, .{ .pos = p, .band = -1 });
                    if (i < 0) base +%= 1;
                }
                i += 1;
                if (!(i < lead_beats)) break;
            }
        }
        try w.push(anchor, w.bands[0]);
        if (w.first < 0 and isBand(w.bands[0])) w.first = w.len() - 1;
        return base;
    }
};

/// The binary's unsigned `< 6` test of a band.
fn isBand(band: i32) bool {
    return @as(u32, @bitCast(band)) <= 5;
}

fn bandOffset(band: i32) Error!f64 {
    if (!isBand(band)) return error.DegenerateInput;
    return band_offset_ms[@intCast(band)];
}

/// The walk over the track; fills `w.list`, `w.first` and `w.last`.
fn walk(w: *Walk, events: []const Event, seg: Segment, rate: i32, opt: Options) Error!void {
    @setFloatMode(.strict);
    const rate_d: f64 = @floatFromInt(rate);
    const ms_to_samples = rate_d * 0.001;
    const min_tol = @divTrunc(rate, 20);
    const unit = opt.tail +% 4 +% opt.lead;
    const window = unit *% 4;
    const lead = opt.lead;
    const bands = w.bands;
    const end = w.end;

    var max_off: f64 = band_offset_ms[0];
    max_off = maxsd(max_off, -std.math.floatMax(f64));
    for (band_offset_ms[1..]) |o| max_off = maxsd(max_off, o);

    var pos: f64 = @floatFromInt(seg.pos);
    var step = @as(f64, seg.interval_ms) * ms_to_samples;
    var anchor = pos;
    const lead_beats = seg.lead_beats;

    // Up to the beat the phase search started on.
    var k: i32 = 0;
    while (k < lead_beats) : (k += 1) {
        pos += step;
        anchor += step;
        if (pos >= end) break;
    }

    var base: i32 = 0;
    bands[0] = -1;
    const win0 = truncF64(step * 0.125);
    const tol = if (win0 <= min_tol) min_tol else win0;

    var max_off_s: f64 = undefined;
    if (snap(events, truncF64(pos), tol)) |hit| {
        pos = @floatFromInt(events[hit].pos);
        const band = events[hit].band;
        bands[0] = band;
        anchor = ms_to_samples * (try bandOffset(band)) + pos;
        max_off_s = max_off * ms_to_samples;
    } else {
        max_off_s = max_off * ms_to_samples;
        anchor += max_off_s;
    }

    if (pos >= end) return;

    const quarter = step * 0.25;
    var n: i32 = 0;
    while (true) {
        for (0..4) |_| {
            pos += quarter;
            n += 1;
            bands[@intCast(n)] = -1;
            if (@rem(n, w.period) == 0) {
                if (snap(events, truncF64(pos), tol)) |hit| {
                    pos = @floatFromInt(events[hit].pos);
                    bands[@intCast(n)] = events[hit].band;
                }
            }
        }
        if (@rem(n, window) == 0) {
            // A full window: measure its interval, lay out its beats.
            const inv = 0.25 / @as(f64, @floatFromInt(unit));
            const drift = ((pos - anchor) * inv) * 4.0;
            const band = bands[@intCast(n)];
            const corr = if (isBand(band))
                (rate_d * 0.004) * band_offset_ms[@intCast(band)]
            else
                max_off_s * 4.0;
            step = corr * inv + drift;

            if (w.len() < base +% 1 +% lead_beats) {
                base = try w.pushOpening(anchor, step, lead_beats, base);
            }
            if (w.len() < lead +% 1 +% lead_beats +% base and lead > 0) {
                var t: i32 = 4;
                var l: i32 = 0;
                while (l < lead) : (l += 1) {
                    anchor += step;
                    if (anchor >= end) break;
                    try w.pushWindowBeat(anchor, t);
                    t += 4;
                }
            }
            if (w.len() < 1) return error.DegenerateInput;
            anchor = @floatFromInt(w.list.items[@intCast(w.len() - 1)].pos);
            {
                var t: i32 = lead *% 4 +% 4;
                for (0..4) |_| {
                    anchor += step;
                    if (anchor >= end) break;
                    try w.pushWindowBeat(anchor, t);
                    t += 4;
                }
            }
            const back = w.len() - lead - 1;
            if (back < 0 or back >= w.len()) return error.DegenerateInput;
            anchor = @floatFromInt(w.list.items[@intCast(back)].pos);

            n -= 16;
            var x: i32 = lead *% 4;
            while (x <= n) : (x += 1) bands[@intCast(x)] = bands[@intCast(x + 16)];
        }
        if (!below(pos, end)) break;
    }

    if (@rem(n, window) != 0 and @divTrunc(n, 4) != 0) {
        // What is left of the last, partial window.
        const beats_left = @divTrunc(n, 4);
        const n_d: f64 = @floatFromInt(n);
        if (w.len() < lead_beats +% 1 +% base) {
            const band = bands[@intCast(n)];
            const corr = if (isBand(band)) ms_to_samples * band_offset_ms[@intCast(band)] else max_off_s;
            const s = ((corr + (pos - anchor)) * 4.0) / n_d;
            base = try w.pushOpening(anchor, s, lead_beats, base);
            step = s;
        }
        if (w.len() < lead +% 1 +% lead_beats +% base) {
            const drift = (pos - anchor) * 4.0;
            const band = bands[@intCast(n)];
            const corr = if (isBand(band))
                (rate_d * 0.004) * band_offset_ms[@intCast(band)]
            else
                max_off_s * 4.0;
            step = (corr + drift) / n_d;
            var t: i32 = 4;
            var l: i32 = 0;
            while (l < lead) : (l += 1) {
                anchor += step;
                if (anchor >= end) break;
                try w.pushWindowBeat(anchor, t);
                t += 4;
            }
        }
        if (w.len() < 1) return error.DegenerateInput;
        anchor = @floatFromInt(w.list.items[@intCast(w.len() - 1)].pos);
        const more = beats_left -% lead;
        var t: i32 = lead *% 4 +% 4;
        var l: i32 = 0;
        while (l < more) : (l += 1) {
            anchor += step;
            if (anchor >= end) break;
            try w.pushWindowBeat(anchor, t);
            t += 4;
        }
    }

    if (below(anchor, end)) {
        while (true) {
            anchor += step;
            if (!below(anchor, end)) break;
            try w.push(anchor, -1);
        }
    }
}

/// Upper bound on the beats of a grid; beyond it the input is taken for
/// degenerate rather than allocated for.
const max_beats = 1 << 24;

/// `FUN_1416e6670`, `FUN_1416e5c70` and `FUN_1416e65f0`: the uniform grid
/// through the first and last beat on an event, numbered and clipped to
/// the track.
fn regrid(alloc: std.mem.Allocator, w: *const Walk, rate: i32, total: i32) Error!Result {
    @setFloatMode(.strict);
    const list = w.list.items;
    if (list.len == 0) return error.DegenerateInput;
    const size: i32 = @intCast(list.len);
    const first: i32 = if (w.first > -1) w.first else 0;
    const last: i32 = if (w.last < 0) size - 1 else w.last;
    if (first >= size or last >= size) return error.DegenerateInput;
    const ref_pos: i32 = if (w.first < 0) 0 else list[@intCast(w.first)].pos;

    const band_a = list[@intCast(first)].band;
    const band_b = list[@intCast(last)].band;
    const between = last -% first;
    var x: f64 = @floatFromInt(list[@intCast(first)].pos);
    const b: f64 = @floatFromInt(list[@intCast(last)].pos);
    const step = (b - x) / @as(f64, @floatFromInt(between));
    const inv = 1.0 / step;
    const before = truncF64(inv * x);
    const after = truncF64((@as(f64, @floatFromInt(total)) - b) * inv);
    x = x - @as(f64, @floatFromInt(before)) * step;
    const interval: f32 = @floatCast((1000.0 / @as(f64, @floatFromInt(rate))) * step);

    // The binary writes the two marked beats at indices it does not
    // check; a grid they would fall outside of is refused here.
    if (before < 0 or between < 0) return error.DegenerateInput;
    const count = @as(i64, before) + 1 + between + @max(after, 0);
    if (count > max_beats) return error.DegenerateInput;

    var out: std.ArrayList(Beat) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, @intCast(count));
    const runs = [3]i32{ before + 1, between, after };
    for (runs, 0..) |run, r| {
        var i: i32 = 0;
        while (i < run) : (i += 1) {
            out.appendAssumeCapacity(.{
                .pos = truncF64(x),
                .f4 = 0.0,
                .interval_ms = interval,
                .number = 0,
                .w10 = 0xffffffff,
                .w14 = 0,
            });
            x += step;
        }
        if (r == 0) {
            out.items[@intCast(before)].w14 = 1;
            out.items[@intCast(before)].w10 = @bitCast(band_a);
        } else if (r == 1) {
            out.items[@intCast(before + between)].w10 = @bitCast(band_b);
        }
    }

    const tempo: f32 = 60000.0 / out.items[0].interval_ms;

    // Bar numbers: the beat at or before the first marked one is a 1.
    const at = lastAtOrBefore(Beat, out.items, ref_pos);
    var v: i32 = 4 - @rem(at, 4);
    for (out.items) |*beat| {
        beat.number = @rem(v, 4) + 1;
        v += 1;
    }

    var kept: usize = 0;
    for (out.items) |beat| {
        if (beat.pos < 0 or total < beat.pos) continue;
        out.items[kept] = beat;
        kept += 1;
    }
    out.shrinkRetainingCapacity(kept);

    return .{ .tempo = tempo, .beats = try out.toOwnedSlice(alloc) };
}

/// Estimates tempo and beat list from the detector's `events` (sorted by
/// position) for a track sampled at `rate` whose last analyzed frame is
/// `total` (frame count minus one), the way
/// `FUN_1416e8230(&{0x400, rate, 0}, &{6, &events}, &beats, total, _, 16, 12, 0)`
/// does. Without events, or when no tempo stands out, the result is
/// tempo 0 and no beats. The caller owns the beats.
pub fn estimate(alloc: std.mem.Allocator, events: []const Event, rate: u32, total: i32) Error!Result {
    return estimateWith(alloc, events, rate, total, .{});
}

/// [estimate](#rekordlib.beatgrid.tempo.estimate) with the window
/// arguments spelled out.
pub fn estimateWith(alloc: std.mem.Allocator, events: []const Event, rate: u32, total: i32, opt: Options) Error!Result {
    @setFloatMode(.strict);
    const none: Result = .{ .tempo = 0.0, .beats = &.{} };
    if (events.len == 0) return none;
    if (rate == 0 or rate > std.math.maxInt(i32)) return error.DegenerateInput;
    const rate_i: i32 = @intCast(rate);

    var ev: std.ArrayList(Event) = .empty;
    defer ev.deinit(alloc);
    try ev.appendSlice(alloc, events);

    const tables = try alloc.create(struct { coarse: CoarseTable, fine: FineTable });
    defer alloc.destroy(tables);

    const guess = dominantInterval(&tables.coarse, &tables.fine, ev.items, 0, total) orelse return none;
    {
        // The interval "before" the first event is the tolerance itself.
        var prev: f32 = @floatCast(minsd(@as(f64, guess) * 0.04, 20.0));
        var kept: usize = 0;
        for (ev.items) |e| {
            const x = e.interval_ms;
            if (nearInterval(x, guess, guess) or nearInterval(x, prev, prev)) {
                ev.items[kept] = e;
                kept += 1;
            }
            prev = x;
        }
        ev.shrinkRetainingCapacity(kept);
    }
    if (ev.items.len == 0) return none;

    var seg: Segment = .{
        .pos = ev.items[0].pos,
        .interval_ms = guess,
        .period = ev.items[0].id,
        .lead_beats = ev.items[0].band,
    };
    if (dominantInterval(&tables.coarse, &tables.fine, ev.items, 0, total)) |interval| {
        seg.interval_ms = interval;
        seg.period = 4;
    }

    // Events closer than an eighth of a beat: the stronger group stays.
    {
        var strength: std.ArrayList(i32) = .empty;
        defer strength.deinit(alloc);
        for (ev.items) |e| {
            const group = e.id >> 8;
            if (group < 0) return error.DegenerateInput;
            const g: usize = @intCast(group);
            if (g >= strength.items.len) try strength.appendNTimes(alloc, 0, g + 1 - strength.items.len);
            if (strength.items[g] == 0) strength.items[g] = e.id & 0xff;
        }
        const s = strength.items;
        const limit = truncF32(@as(f32, @floatFromInt(rate_i)) * seg.interval_ms * 0.0001250000059371814);
        var cur = ev.items[0];
        var it: usize = 1;
        while (it < ev.items.len) {
            const e = ev.items[it];
            if (e.pos >= total) break;
            if (absDiff(cur.pos, e.pos) < limit) {
                if (s[@intCast(cur.id >> 8)] < s[@intCast(e.id >> 8)]) {
                    _ = ev.orderedRemove(it - 1);
                    cur = e;
                } else {
                    _ = ev.orderedRemove(it);
                }
            } else {
                cur = e;
                it += 1;
            }
        }
    }

    findPhase(ev.items, &seg, rate_i, total);
    if (seg.period == 0) return error.DegenerateInput;

    const unit = opt.tail +% 4 +% opt.lead;
    if (opt.lead < 0 or opt.tail < 0 or unit > 1 << 20) return error.DegenerateInput;
    const bands = try alloc.alloc(i32, @intCast(unit * 4 + 1));
    defer alloc.free(bands);
    // The binary does not initialise this buffer and can read entries of
    // it the walk has not written yet; zero is what a fresh heap gives.
    @memset(bands, 0);
    var w: Walk = .{ .alloc = alloc, .bands = bands, .period = seg.period, .end = @floatFromInt(total) };
    defer w.list.deinit(alloc);
    try walk(&w, ev.items, seg, rate_i, opt);

    return regrid(alloc, &w, rate_i, total);
}
