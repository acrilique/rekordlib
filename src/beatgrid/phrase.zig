// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

//! The second pass of Rekordbox's beat analysis ("analyze A/B"): the
//! first 210 seconds of the track, mixed to mono and decimated to an
//! eighth of the sample rate, are searched for the bar phase, and the
//! first pass's grid is shifted and renumbered when the search disagrees
//! with it. Transcribed from `FUN_141568580` (init), `FUN_141568360`
//! (feed) and `FUN_14162fe50` (the analysis) of rekordbox 6.8.6.

const std = @import("std");
const grid = @import("grid.zig");

/// `cvttsd2si`: truncation toward zero, the "integer indefinite" value
/// when the double is out of range or not a number.
fn truncD(x: f64) i32 {
    if (!(x > -2147483649.0 and x < 2147483648.0)) return std.math.minInt(i32);
    return @intFromFloat(x);
}

fn f(x: i32) f64 {
    return @floatFromInt(x);
}

/// A second-order filter section in transposed direct form II
/// (`FUN_141630da0`), designed by bilinear transform (`FUN_141631140`).
const Biquad = struct {
    b0: f64 = 0,
    b1: f64 = 0,
    b2: f64 = 0,
    a1: f64 = 0,
    a2: f64 = 0,
    s1: f64 = 0,
    s2: f64 = 0,

    /// The analog prototype `(a s^2 + b) / (s^2 + p s + q)` at sample
    /// rate `fs`.
    fn design(a: f64, b: f64, p: f64, q: f64, fs: f64) Biquad {
        @setFloatMode(.strict);
        const t = 1.0 / fs;
        const a4 = a * 4.0;
        const p2 = p + p;
        const tq = t * q;
        const d1 = tq * t;
        const d4 = (t * b) * t;
        const g = 1.0 / ((p2 + tq) * t + 4.0);
        const lo = d4 - a4;
        return .{
            .b0 = (d4 + a4) * g,
            .b1 = (lo + lo) * g,
            .b2 = (d4 + a4) * g,
            .a1 = (((d1 - 4.0) + d1) - 4.0) * g,
            .a2 = ((d1 - p2 * t) + 4.0) * g,
        };
    }

    /// A second-order low-pass at `w = tan(omega / 2fs) * 2fs` with the
    /// damping term `p`.
    fn lowPass(w: f64, p: f64, fs: f64) Biquad {
        @setFloatMode(.strict);
        return design(0.0, w * w, p, w * w, fs);
    }

    /// Filters `in` into `out`; the two may be the same slice.
    fn run(s: *Biquad, in: []const f64, out: []f64) void {
        @setFloatMode(.strict);
        var s1 = s.s1;
        var s2 = s.s2;
        for (in, 0..) |x, i| {
            const y = x * s.b0 + s1;
            s1 = (x * s.b1 - y * s.a1) + s2;
            s2 = x * s.b2 - y * s.a2;
            out[i] = y;
        }
        s.s1 = s1;
        s.s2 = s2;
    }

    fn coefs(s: Biquad) [5]f64 {
        return .{ s.b0, s.b1, s.b2, s.a1, s.a2 };
    }
};

/// The pre-warped corner `tan(omega / 2fs) * 2fs` of every filter here.
fn warp(omega: f64, fs: f64) f64 {
    @setFloatMode(.strict);
    const fs2 = fs + fs;
    return @tan(omega / fs2) * fs2;
}

/// Sum of squares the way the binary's vectorised loop adds it: four
/// running sums over the whole groups of four, combined as
/// `(s0 + s2) + (s1 + s3)`, then the leftover samples one by one.
fn sumSquares(x: []const f64) f64 {
    @setFloatMode(.strict);
    var total: f64 = 0.0;
    var i: usize = 0;
    if (x.len > 3) {
        var s: [4]f64 = .{ 0.0, 0.0, 0.0, 0.0 };
        const whole = x.len & ~@as(usize, 3);
        while (i < whole) : (i += 4) {
            s[0] += x[i] * x[i];
            s[1] += x[i + 1] * x[i + 1];
            s[2] += x[i + 2] * x[i + 2];
            s[3] += x[i + 3] * x[i + 3];
        }
        total = (s[0] + s[2]) + (s[1] + s[3]);
    }
    while (i < x.len) : (i += 1) total += x[i] * x[i];
    return total;
}

/// Largest value of `x`, the first one on ties; zero for an empty slice.
fn maxOf(x: []const f64) f64 {
    if (x.len == 0) return 0.0;
    var best = x[0];
    for (x[1..]) |v| {
        if (best < v) best = v;
    }
    return best;
}

/// A window of `len` samples of `x` from `start`; the binary reads
/// whatever the heap holds when it runs off the buffer, which cannot be
/// reproduced.
fn window(x: []const f64, start: i64, len: i64) Error![]const f64 {
    if (len <= 0) return x[0..0];
    if (start < 0 or start + len > x.len) return error.OutOfRange;
    return x[@intCast(start)..@intCast(start + len)];
}

fn at(x: []const f64, i: i64) Error!f64 {
    if (i < 0 or i >= x.len) return error.OutOfRange;
    return x[@intCast(i)];
}

const Ranked = struct { value: f64, index: i32 };

/// `FUN_141607a10`: a stable sort of `src`, largest first, that also
/// tells where every sample stood (counted from one).
fn sortDescending(alloc: std.mem.Allocator, src: []const f64) Error!SecondPass.Segment {
    const pairs = try alloc.alloc(Ranked, src.len);
    defer alloc.free(pairs);
    for (src, pairs, 1..) |v, *p, i| p.* = .{ .value = v, .index = @intCast(i) };
    std.mem.sort(Ranked, pairs, {}, struct {
        fn before(_: void, a: Ranked, b: Ranked) bool {
            return a.value > b.value;
        }
    }.before);
    const values = try alloc.alloc(f64, src.len);
    errdefer alloc.free(values);
    const order = try alloc.alloc(i32, src.len);
    for (pairs, values, order) |p, *v, *o| {
        v.* = p.value;
        o.* = p.index;
    }
    return .{ .values = values, .order = order };
}

/// `FUN_141606d90` without the permutation it also returns.
fn sortAscending(list: []i32) void {
    std.mem.sort(i32, list, {}, std.sort.asc(i32));
}

const Keyed = struct { key: i32, weight: f64 };

/// `FUN_141606d90` followed by the permutation of the companion array:
/// a stable ascending sort of `keys` that carries `weights` along.
fn sortWith(alloc: std.mem.Allocator, keys: []i32, weights: []f64) Error!void {
    const pairs = try alloc.alloc(Keyed, keys.len);
    defer alloc.free(pairs);
    for (keys, weights, pairs) |k, w, *p| p.* = .{ .key = k, .weight = w };
    std.mem.sort(Keyed, pairs, {}, struct {
        fn before(_: void, a: Keyed, b: Keyed) bool {
            return a.key < b.key;
        }
    }.before);
    for (keys, weights, pairs) |*k, *w, p| {
        k.* = p.key;
        w.* = p.weight;
    }
}

pub const Error = error{
    /// The binary would have read outside one of its buffers.
    OutOfRange,
    /// The binary's analysis reports failure for this input.
    AnalysisFailed,
    /// More frames were fed than announced.
    TooManyFrames,
} || std.mem.Allocator.Error;

/// What the second pass decided.
pub const Result = struct {
    /// Time of the first beat in milliseconds.
    first_ms: i32,
    /// Bar position code of the first beat: 1, 2, 3, 4 stand for the bar
    /// numbers 1, 4, 3, 2.
    number_code: i32,
};

/// Bar number of a number code and back (table at `0x143bbde70`).
pub fn codeOf(number: u16) i32 {
    return switch (number) {
        2 => 4,
        3 => 3,
        4 => 2,
        else => 1,
    };
}

/// The first beat the driver hands to the second pass.
pub const Start = struct {
    first_ms: i64,
    number_code: i32,
};

/// The first beat of `entries` as the second pass takes it: when the
/// first entry's tempo differs from the track tempo and the beat lies
/// between one and two intervals in, the beat one interval earlier.
pub fn startOf(entries: []const grid.Entry, tempo_centi: i32) Start {
    @setFloatMode(.strict);
    const e = entries[0];
    var first: i64 = e.ms;
    var code: i32 = codeOf(e.number);
    if (@as(i32, e.tempo) != tempo_centi) {
        const iv = 6000000.0 / f(tempo_centi);
        const t: f64 = @floatFromInt(first);
        if (iv < t and t < iv + iv) {
            first -= @as(i64, @intFromFloat(iv));
            code = if (code == 1) 4 else code - 1;
        }
    }
    return .{ .first_ms = first, .number_code = code };
}

/// Whether the driver runs the second pass at all: at most two channels,
/// eight beats of audio after the first beat, the first beat within one
/// interval of the start, and a track of at most two hours.
pub fn wanted(total_frames: u32, rate: u32, tempo_centi: i32, start: Start, channels: u16, entries: usize) bool {
    @setFloatMode(.strict);
    if (entries < 8) return false;
    const first: f64 = @floatFromInt(start.first_ms);
    const r: f64 = @floatFromInt(rate);
    const beats = truncD((((@as(f64, @floatFromInt(total_frames)) - r * first * 0.001) - 32.0) * f(tempo_centi) * 0.00016666666666666666) / r);
    if (channels > 2 or beats < 8 or total_frames == 0 or rate == 0) return false;
    if (tempo_centi <= 0 or start.first_ms < 0 or start.number_code <= 0) return false;
    if (first > 6000000.0 / f(tempo_centi)) return false;
    return total_frames / rate <= 0x1c20;
}

/// Applies the second pass's `result` to the grid the way the driver
/// does: every beat time moves by the difference of the first-beat
/// times, and the bars are renumbered from the new first number.
/// Returns whether anything changed.
pub fn apply(entries: []grid.Entry, start: Start, result: Result) bool {
    if (entries.len == 0) return false;
    const shift = start.first_ms != result.first_ms;
    const renumber = start.number_code != result.number_code and result.number_code >= 1 and result.number_code <= 4;
    if (!shift and !renumber) return false;
    const first: u32 = @intCast(codeOf(@intCast(result.number_code)) - 1);
    const delta: u32 = @bitCast(result.first_ms -% @as(i32, @truncate(start.first_ms)));
    for (entries, 0..) |*e, i| {
        if (shift) e.ms +%= delta;
        if (renumber) e.number = @intCast(((first +% @as(u32, @truncate(i))) & 3) + 1);
    }
    return true;
}

/// The bar patterns the rhythm classifier looks for, one flag per
/// quarter beat (tables at `0x143bd7e20`..`0x143bd7f5f`).
const patterns = struct {
    const four_a: [16]u8 = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0 };
    const four_b: [16]u8 = .{ 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0 };
    const c: [16]u8 = .{ 1, 0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0, 0, 0, 0 };
    const d: [16]u8 = .{ 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0 };
    const e: [16]u8 = .{ 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0, 0 };
};

/// What `FUN_141705fd0` makes of the onset flags.
const Rhythm = enum { none, four, c, d, e };

/// `FUN_141705fd0`: from the first bar louder than the mean (past the
/// sixteenth when there are that many), up to eight groups of eight
/// bars are searched for bars whose flags equal one of the patterns.
fn rhythmOf(flags: []const u8, bpm: f64, bars: []const f64) Error!Rhythm {
    @setFloatMode(.strict);
    var sum: f64 = 0.0;
    for (bars) |v| sum += v;
    const len: i64 = @intCast(bars.len);
    const mean = if (len == 0) 0.0 else sum / @as(f64, @floatFromInt(len));
    const from: i64 = if (len < 0x11) 1 else 0x11;
    var start = from;
    var b = from;
    while (b <= len - 3) : (b += 1) {
        if (mean < bars[@intCast(b - 1)]) {
            start = b;
            break;
        }
    }
    const reach: i64 = -@as(i64, truncD(f(@intCast(flags.len)) * -0.063)) - start;
    var groups: [4][8]u32 = @splat(@splat(0));
    if (reach > 0) {
        const count: i64 = if (reach > 0x3f) 8 else @divTrunc(reach, 8);
        var bar = start - 1;
        for (0..@intCast(count)) |g| {
            var hits: [4]u32 = @splat(0);
            var k: u32 = 1;
            while (k < 9) : (k += 1) {
                const cur = bar;
                bar += 1;
                if (((k -% 2) & 0xfffffffa) != 0 or bar <= 1) continue;
                if (cur < 0 or (cur + 1) * 16 > flags.len) return error.OutOfRange;
                const x = flags[@intCast(cur * 16)..][0..16];
                if (std.mem.eql(u8, x, &patterns.four_a) or std.mem.eql(u8, x, &patterns.four_b)) hits[0] += 1;
                if (std.mem.eql(u8, x, &patterns.c)) hits[1] += 1;
                if (std.mem.eql(u8, x, &patterns.d)) hits[2] += 1;
                if (std.mem.eql(u8, x, &patterns.e)) hits[3] += 1;
            }
            for (hits, 0..) |h, i| {
                if (h > 0) groups[i][g] = 1;
            }
        }
    }
    var total: [4]u32 = @splat(0);
    for (groups, 0..) |g, i| {
        for (g) |v| total[i] += v;
    }
    if (total[0] >= 2) return .four;
    const big: u32 = @intFromBool(reach > 0x3f);
    if (big < total[3]) return .e;
    if (total[1] <= big or 165.0 <= bpm) return if (big < total[2]) .d else .none;
    return .c;
}

pub const SecondPass = struct {
    alloc: std.mem.Allocator,
    total: i32,
    rate: f64,
    /// Sample rate of the analysis, an eighth of the track's.
    fs: f64,
    bpm: f64,
    first_ms: i32,
    code: i32,
    block: i32,
    max_dec: i32,

    state: enum { feeding, done, failed } = .feeding,
    fed: i32 = 0,
    consumed: i32 = 0,
    queue: std.ArrayList(f64) = .empty,
    decimator: [4]Biquad,
    dec: std.ArrayList(f64) = .empty,
    scratch: std.ArrayList(f64) = .empty,
    out: ?Result = null,

    // State of the analysis proper (offsets are the binary's).
    /// +0x260: last envelope sample.
    env_last: f64 = 0.0,
    /// +0x268: the envelope stage's start offset.
    env_offset: i32 = 0,
    /// +0x270: the envelope stage's running maximum.
    env_max: f64 = 1e-4,
    /// +0x278, +0x358: the envelope band filter.
    env_lp: [4]Biquad = @splat(.{}),
    env_sections: u32 = 0,
    /// +0x360: the envelope smoother.
    env_smooth: Biquad = .{},
    /// +0x398: the energy stage's filter.
    en_lp: Biquad = .{},
    /// +0x3d0: energy of every quarter beat.
    quarters: std.ArrayList(f64) = .empty,
    /// +0x3f0: energy of every bar.
    bars: std.ArrayList(f64) = .empty,
    /// +0x410: onset signal, the differentiated envelope above 300 Hz.
    onset: std.ArrayList(f64) = .empty,

    /// Sets the pass up for a track of `total_frames` frames (the frame
    /// count minus one, as in the first pass). Null when the binary's
    /// init refuses the arguments.
    pub fn init(
        alloc: std.mem.Allocator,
        total_frames: i32,
        rate: u32,
        tempo_centi: i32,
        first_ms: i32,
        first_number: i32,
        key: u32,
    ) !?SecondPass {
        @setFloatMode(.strict);
        if (total_frames <= 0 or rate == 0 or rate > std.math.maxInt(i32)) return null;
        if (tempo_centi < 0 or first_ms < 0) return null;
        const bpm = f(tempo_centi) * 0.01;
        if (!(f(first_ms) <= 60000.0 / bpm)) return null;
        if (first_number <= 0 or key >= 0x18) return null;

        const r: f64 = @floatFromInt(rate);
        const fs = r * 0.125;
        const w = warp((fs * 0.4) * 6.283185307179586, r);
        var decimator: [4]Biquad = undefined;
        for (&decimator, 0..) |*s, i| {
            const c = @cos(f(@intCast(i)) * 0.39269908169872414 + 0.19634954084936207);
            s.* = .lowPass(w, (c + c) * w, r);
        }
        return .{
            .alloc = alloc,
            .total = total_frames,
            .rate = r,
            .fs = fs,
            .bpm = bpm,
            .first_ms = first_ms,
            .code = first_number,
            .block = truncD(r * 1.7066666666666668 + 0.5),
            .max_dec = @min(@divTrunc(total_frames, 8), truncD(fs * 210.0)),
            .decimator = decimator,
        };
    }

    pub fn deinit(self: *SecondPass) void {
        self.queue.deinit(self.alloc);
        self.dec.deinit(self.alloc);
        self.scratch.deinit(self.alloc);
        self.quarters.deinit(self.alloc);
        self.bars.deinit(self.alloc);
        self.onset.deinit(self.alloc);
        self.* = undefined;
    }

    /// Frames per block the driver reads: `rate * 128 / 75`.
    pub fn blockFrames(rate: u32) u32 {
        return (rate << 7) / 75;
    }

    pub fn finished(self: *const SecondPass) bool {
        return self.state == .done;
    }

    /// Whether the analysis gave up. The driver does not check: it reads
    /// -1 for both values then, so with the option on every beat moves
    /// by `-1 - first_ms` and the bars stay (`failure`).
    pub fn failed(self: *const SecondPass) bool {
        return self.state == .failed;
    }

    /// What the driver reads from a pass that failed or never finished.
    pub const failure: Result = .{ .first_ms = -1, .number_code = -1 };

    pub fn result(self: *const SecondPass) ?Result {
        return if (self.state == .done) self.out else null;
    }

    /// Takes one block of the track: `left` and `right` in 16-bit range,
    /// as the first pass takes them. Runs the analysis once enough audio
    /// has arrived.
    pub fn feed(self: *SecondPass, left: []const f32, right: []const f32) Error!void {
        @setFloatMode(.strict);
        if (self.state != .feeding) return;
        std.debug.assert(left.len == right.len);
        if (left.len > self.total - self.fed) return error.TooManyFrames;
        try self.queue.ensureUnusedCapacity(self.alloc, left.len);
        for (left, right) |l, r| {
            self.queue.appendAssumeCapacity(@as(f64, r) * 3.0517578125e-07 + @as(f64, l) * 3.021240234375e-05);
        }
        self.fed += @intCast(left.len);

        var pos: usize = 0;
        defer {
            if (self.state == .feeding) {
                const rest = self.queue.items.len - pos;
                std.mem.copyForwards(f64, self.queue.items[0..rest], self.queue.items[pos..]);
                self.queue.items.len = rest;
            }
        }
        errdefer self.state = .failed;
        while (true) {
            const have: i32 = @intCast(self.queue.items.len - pos);
            if (have < self.block and self.fed < self.total) return;
            const take: usize = @intCast(@min(have, self.block));
            if (take == 0) return error.AnalysisFailed;
            const in = self.queue.items[pos..][0..take];
            pos += take;
            self.consumed += @intCast(take);

            try self.scratch.resize(self.alloc, take);
            const y = self.scratch.items;
            self.decimator[0].run(in, y);
            for (self.decimator[1..]) |*s| s.run(y, y);
            const kept = take / 8;
            try self.dec.ensureUnusedCapacity(self.alloc, kept);
            for (0..kept) |i| self.dec.appendAssumeCapacity(y[i * 8 + 7]);

            if (self.dec.items.len >= self.max_dec or self.consumed >= self.total) {
                // The binary resizes to `max_dec` without clearing; the
                // decimated count never falls short of it.
                if (self.dec.items.len < self.max_dec) return error.AnalysisFailed;
                self.dec.items.len = @intCast(self.max_dec);
                self.out = try self.analyze(self.dec.items);
                self.state = .done;
                self.dec.clearAndFree(self.alloc);
                self.queue.clearAndFree(self.alloc);
                self.scratch.clearAndFree(self.alloc);
                return;
            }
        }
    }

    /// `FUN_14162fe50`.
    fn analyze(self: *SecondPass, input: []const f64) Error!Result {
        @setFloatMode(.strict);
        const alloc = self.alloc;
        const fs = self.fs;

        const n: i32 = @min(@as(i32, @intCast(input.len)), truncD(fs * 210.0));
        if (n < 0) return error.AnalysisFailed;
        const sig = input[0..@intCast(n)];
        const beat = (60.0 / self.bpm) * fs;
        const first = truncD(f(self.first_ms) * 0.001 * fs + 0.5);
        const count = truncD(f(n - first) / beat);
        if (count < 0) return error.AnalysisFailed;
        const positions = try alloc.alloc(i32, @intCast(count));
        defer alloc.free(positions);
        for (positions, 0..) |*p, i| p.* = truncD(f(@intCast(i)) * beat + f(first) + 1.5);
        // The binary also clamps the element before an empty list.
        if (count > 0 and n < positions[positions.len - 1]) positions[positions.len - 1] = n;

        var flags: std.ArrayList(u8) = .empty;
        defer flags.deinit(alloc);
        self.designEnvelope(fs);
        try self.envelope(sig, self.bpm, self.first_ms, fs, &flags);

        self.en_lp = .lowPass(warp(628.3185307179587, fs), warp(628.3185307179587, fs) * 1.4142135623730951, fs);
        try self.energy(sig, self.bpm, fs, positions);

        self.quarters.clearAndFree(alloc);
        const rhythm = try rhythmOf(flags.items, self.bpm, self.bars.items);
        self.bars.clearAndFree(alloc);

        try self.onsets(sig, fs);

        var segments: std.ArrayList(Segment) = .empty;
        defer {
            for (segments.items) |*g| g.deinit(alloc);
            segments.deinit(alloc);
        }
        var cands = try self.candidates(self.onset.items, fs, self.bpm, self.first_ms, positions, &segments);
        defer cands.deinit(alloc);

        var strong = try self.strongOnsets(fs, self.bpm, self.first_ms, positions, rhythm == .four, flags.items, segments.items);
        defer strong.deinit(alloc);

        var fine = try self.fineOnsets(fs, self.bpm, self.first_ms, positions, flags.items, segments.items);
        defer fine.deinit(alloc);
        self.onset.clearAndFree(alloc);

        const ph = try self.phase(sig, fs, self.bpm, self.first_ms, flags.items, positions.len, cands);

        // The grid again from the new first beat. The binary computes a
        // second set of flags from it (and three more intermediate
        // results, `FUN_141710fd0`, `FUN_14170fe00`, `FUN_141705df0`,
        // `FUN_14170fbf0`) that nothing reads afterwards.
        const ms = ph.first_ms;
        const first2 = truncD(f(ms) * 0.001 * fs + 0.5);
        const count2 = truncD(f(n - first2) / beat);
        if (count2 < 0) return error.AnalysisFailed;
        const positions2 = try alloc.alloc(i32, @intCast(count2));
        defer alloc.free(positions2);
        for (positions2, 0..) |*p, i| p.* = truncD(f(@intCast(i)) * beat + f(first2) + 1.5);
        if (count2 > 0 and n < positions2[positions2.len - 1]) positions2[positions2.len - 1] = n;
        self.designEnvelope(fs);
        try self.envelope(sig, self.bpm, ms, fs, &flags);

        var code = self.code;
        // With fewer than sixteen beats the binary tests a variable it
        // never set; the bar position is kept then.
        if (fine.count >= 1 and ph.steady_known and !ph.steady) {
            code = try self.barCode(sig, fs, self.bpm, self.first_ms, ms, fine, self.code, ph.kind, positions2);
        }
        return .{ .first_ms = ms, .number_code = code };
    }

    /// `FUN_14170f320`: which beat of the bar the first beat is, from
    /// whether the fine onsets sit on even or odd beats and where the
    /// low band is loud within the first bars.
    fn barCode(
        self: *SecondPass,
        sig: []const f64,
        fs: f64,
        bpm_in: f64,
        old_ms: i32,
        new_ms: i32,
        fine: Onsets,
        code_in: i32,
        kind: i32,
        positions: []const i32,
    ) Error!i32 {
        @setFloatMode(.strict);
        const alloc = self.alloc;
        const delta = f(old_ms - new_ms) * 0.001 * fs;
        const bpm = if (bpm_in == 0.0) 0.1 else bpm_in;
        const ib = truncD((60.0 / bpm) * fs + 0.5);
        const iq = truncD(f(ib) * 0.25 + 0.5);
        if (ib == 0) return error.AnalysisFailed;
        var even: i32 = 0;
        var placed: i32 = 0;
        const from: usize = @intCast(fine.first - 1);
        for (fine.list[from..][0..@intCast(fine.count)]) |pos| {
            const r = @rem(truncD((delta + f(pos)) + 0.5), ib * 2);
            if (iq < r and r <= ib * 2 - iq) {
                if (!(r < ib - iq or iq + ib < r)) placed += 1;
            } else {
                even += 1;
                placed += 1;
            }
        }
        // The binary also weighs the two groups by onset strengths that
        // are all zero at this point, so the comparison never holds.
        const ratio = if (placed > 0) f(even) / f(placed) else 1.0;
        const odd: i32 = if (placed < 7)
            @rem(code_in - 1, 2)
        else if (ratio <= 0.886)
            0
        else
            1;

        const w = warp(628.3185307179587, fs);
        var lp: Biquad = .lowPass(w, w * 1.4142135623730951, fs);
        const e = try self.beatEnergy(&lp, sig, bpm_in, fs, positions, 1);
        defer alloc.free(e);
        for (e) |*v| v.* = v.* * 4.0;

        var mean: f64 = 0.0;
        for (e) |v| mean += v;
        if (e.len > 0) mean /= f(@intCast(e.len));
        const thr = mean * 0.6 + maxOf(e) * 0.4;
        var late = false;
        const span: i32 = @as(i32, @intCast(e.len)) - 4;
        var i: i32 = 0;
        while (i < span) : (i += 1) {
            if (!(thr < e[@intCast(odd * 4 + i)])) continue;
            const c = @rem(i, 16);
            if (c <= 2 or (c >= 13 and c <= 15)) break;
            if (c >= 5 and c <= 8) {
                late = true;
                break;
            }
        }
        var out: i32 = 1 + @as(i32, @intFromBool(odd == 1)) + @as(i32, if (late) 2 else 0);
        if (kind != 1 and @rem(code_in + 1, 2) == odd) {
            out = if (kind == 2 or kind == 3) 1 else code_in;
        }
        return out;
    }

    /// The quarter-beat energies of `FUN_14170ed70` and `FUN_14173beb0`:
    /// `sig` through `lp`, three quarters of each beat by length and
    /// the fourth up to the next beat. The last `open` beats have no
    /// next beat and run one beat length.
    fn beatEnergy(self: *SecondPass, lp: *Biquad, sig: []const f64, bpm: f64, fs: f64, positions: []const i32, open: usize) Error![]f64 {
        @setFloatMode(.strict);
        const alloc = self.alloc;
        const y = try alloc.alloc(f64, sig.len);
        defer alloc.free(y);
        lp.run(sig, y);
        const beat = (60.0 / bpm) * fs;
        const tail = truncD(beat + 0.5);
        const iq = truncD(beat * 0.25 + 0.5);
        const count = positions.len;
        const e = try alloc.alloc(f64, count * 4);
        errdefer alloc.free(e);
        if (iq < 0 and count > 0) return error.AnalysisFailed;
        for (positions, 0..) |p0, k| {
            var pos = p0;
            const next = if (k + open < count) positions[k + 1] else tail - 1 + pos;
            for (0..3) |j| {
                e[k * 4 + j] = sumSquares(try window(y, @as(i64, pos) - 1, iq));
                pos += iq;
            }
            const rest = next - pos;
            if (rest < 0) return error.AnalysisFailed;
            e[k * 4 + 3] = sumSquares(try window(y, @as(i64, pos) - 1, rest));
        }
        return e;
    }

    const Phase = struct {
        /// The first beat the stage settles on, in milliseconds.
        first_ms: i32,
        /// 0 unchanged, 1 moved half a beat, 2 moved by quarter beats,
        /// 3 the quarter-beat search landed on the old time.
        kind: i32,
        /// Whether a bar of the flags opens with a lone onset.
        sparse: bool,
        /// Whether the 100 Hz band holds a steady pulse.
        steady: bool,
        /// False when the binary leaves `steady` unset (fewer than
        /// sixteen beats, or under two bars of flags).
        steady_known: bool = true,
    };

    /// `FUN_14173c380`: energy of `sig` below the corner of `lp` per
    /// quarter beat, the beats counted from `start_ms`.
    fn quarterEnergy(self: *SecondPass, lp_in: Biquad, sig: []const f64, bpm: f64, start_ms: i32, fs: f64) Error![]f64 {
        @setFloatMode(.strict);
        const alloc = self.alloc;
        var lp = lp_in;
        const y = try alloc.alloc(f64, sig.len);
        defer alloc.free(y);
        lp.run(sig, y);
        const s = truncD(f(start_ms) * 0.001 * fs + 0.5);
        const beat = (60.0 / bpm) * fs;
        const ib = truncD(beat + 0.5);
        const iq = truncD(beat * 0.25 + 0.5);
        if (ib == 0) return error.AnalysisFailed;
        const n = @divTrunc(@as(i32, @intCast(sig.len)) - s, ib);
        if (n < 0) return error.AnalysisFailed;
        const out = try alloc.alloc(f64, @intCast(n * 4));
        errdefer alloc.free(out);
        if (n > 0 and (iq < 0 or ib - iq * 3 < 0)) return error.AnalysisFailed;
        for (0..@intCast(n)) |k| {
            const base: i64 = @as(i64, s) + @as(i64, @intCast(k)) * ib;
            for (0..3) |j| out[k * 4 + j] = sumSquares(try window(y, base + @as(i64, @intCast(j)) * iq, iq));
            out[k * 4 + 3] = sumSquares(try window(y, base + @as(i64, iq) * 3, ib - iq * 3));
        }
        for (out) |*v| v.* = v.* * 4.0;
        return out;
    }

    /// A second-order low-pass at `fc` Hz (`FUN_14173c7e0`).
    fn lowPassAt(fc: f64, fs: f64) Biquad {
        @setFloatMode(.strict);
        const w = warp(fc * 6.283185307179586, fs);
        return .lowPass(w, w * 1.4142135623730951, fs);
    }

    /// `FUN_141711450`: decides whether the grid sits a quarter or half
    /// beat off, from the low-band energy per quarter beat and from how
    /// the candidate onsets fall between the beats.
    fn phase(
        self: *SecondPass,
        sig: []const f64,
        fs: f64,
        bpm: f64,
        first_ms: i32,
        flags: []const u8,
        beats: usize,
        cands: Candidates,
    ) Error!Phase {
        @setFloatMode(.strict);
        const alloc = self.alloc;
        const inv = 1.0 / bpm;
        const beat = inv * 60.0 * fs;
        const qbeat = beat * 0.25;
        const groups: i32 = @intCast(beats / 8);
        if (groups < 2 or truncD(f(@intCast(flags.len)) * 0.03125) < 2) {
            return .{ .first_ms = first_ms, .kind = 0, .sparse = false, .steady = false, .steady_known = false };
        }

        // Where the flags show each of four shapes.
        const slots: usize = @intCast(groups * 4);
        const lone = try alloc.alloc(i32, slots);
        defer alloc.free(lone);
        const pair = try alloc.alloc(i32, slots);
        defer alloc.free(pair);
        const long = try alloc.alloc(i32, slots);
        defer alloc.free(long);
        const offbeat = try alloc.alloc(i32, slots * 2);
        defer alloc.free(offbeat);
        @memset(lone, 0);
        @memset(pair, 0);
        @memset(long, 0);
        var n_lone: usize = 0;
        var n_pair: usize = 0;
        var n_long: usize = 0;
        var n_off: usize = 0;
        const Flags = struct {
            bytes: []const u8,
            fn at(x: @This(), i: usize) Error!u8 {
                if (i >= x.bytes.len) return error.OutOfRange;
                return x.bytes[i];
            }
            fn matches(x: @This(), from: usize, pattern: []const u8) Error!bool {
                for (pattern, 0..) |want, d| {
                    if (try x.at(from + d) != want) return false;
                }
                return true;
            }
        };
        const fl: Flags = .{ .bytes = flags };
        const total: usize = @intCast(groups * 16);
        for (0..total) |i| {
            if (try fl.matches(i, &.{ 1, 0, 0, 0, 0, 0, 1 })) {
                if (try fl.matches(i + 7, &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0 })) {
                    if (n_lone >= slots) return error.OutOfRange;
                    lone[n_lone] = @intCast(i);
                    n_lone += 1;
                }
                if (try fl.matches(i + 8, &.{ 0, 0 })) {
                    if (n_pair >= slots) return error.OutOfRange;
                    pair[n_pair] = @intCast(i);
                    n_pair += 1;
                }
            }
            if (try fl.matches(i, &.{ 1, 0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0, 1, 0 })) {
                if (n_long >= slots) return error.OutOfRange;
                long[n_long] = @intCast(i);
                n_long += 1;
            }
            if (try fl.at(i) == 1 and try fl.at(i + 1) == 0 and
                (try fl.at(i + 3) == 1 or try fl.at(i + 7) == 1) and
                (try fl.at(i + 6) == 1 or try fl.at(i + 10) == 1))
            {
                if (n_off >= offbeat.len) return error.OutOfRange;
                offbeat[n_off] = @intCast(i);
                n_off += 1;
            }
        }
        const sparse = n_lone > 0;

        // The list of quarter-beat positions the candidates are held
        // against, and the share of off-beat candidates that counts.
        const table: [24]i32 = .{ 128, 144, 160, 176, 192, 208, 224, 240, 256, 272, 288, 304, 320, 336, 352, 368, 384, 400, 416, 432, 448, 464, 480, 496 };
        var list: []const i32 = &.{};
        var use_list = false;
        var share: f64 = 0.5;
        var mostly_three = false;
        var settled = false;
        if (n_long > 4) {
            list = long[0..n_long];
            use_list = true;
            settled = true;
            share = 0.2;
        } else if (n_lone > 4) {
            list = lone[0..n_lone];
            use_list = true;
            settled = true;
            share = 0.4;
        } else if (n_off <= 0x10) {
            list = &table;
        } else {
            const limit: f64 = if (n_off <= 0x19) 0.6499999761581421 else if (n_off <= 0x3c) 0.4099999964237213 else 0.30000001192092896;
            const d = offbeat[0..n_off];
            for (d) |*v| v.* = @rem(v.* + 1, 4);
            var top = d[0];
            for (d[1..]) |v| {
                if (top < v) top = v;
            }
            var same: f64 = 0.0;
            for (d) |v| {
                if (v == top) same += 1.0;
            }
            same /= f(@intCast(n_off));
            if (top == 3 and same > limit) mostly_three = true;
        }
        if (n_pair > 4 and !mostly_three and !settled) {
            list = pair[0..n_pair];
            use_list = true;
            share = 0.45;
        }

        const qms: i32 = if (bpm == 0.0) 0x7d else truncD(inv * 15000.0);
        var start = first_ms;
        if (first_ms > qms) {
            start -= qms;
            while (start > qms) start -= qms;
        }
        const h1 = try self.quarterEnergy(lowPassAt(400.0, fs), sig, bpm, start, fs);
        defer alloc.free(h1);
        const h2 = try self.quarterEnergy(lowPassAt(100.0, fs), sig, bpm, first_ms, fs);
        defer alloc.free(h2);

        // The first quarter that jumps out of the 400 Hz band.
        const top1 = maxOf(h1) * 0.48;
        var lead: usize = 0;
        var silent_before = false;
        for (h1, 0..) |x, i| {
            if (!(x > top1)) continue;
            if (i >= 1 and !(@abs(h1[i - 1] - x) > x * 0.6000000000000001)) continue;
            lead = i;
            for (h1[0..i]) |v| {
                if (v != 0.0) {
                    silent_before = false;
                    break;
                }
                silent_before = true;
            }
            break;
        }

        // A steady pulse in the 100 Hz band: every fourth quarter loud.
        const top2 = maxOf(h2);
        var from: i32 = 0;
        for (h2, 0..) |x, i| {
            if (top2 * 0.5 < x) {
                from = @intCast(i + 1);
                break;
            }
        }
        const loud = top2 * 0.605;
        const n2: i32 = @intCast(h2.len);
        var steady = false;
        var three = false;
        if (from > 0) pulse: {
            var run: i32 = 0;
            var i = from;
            while (i <= n2) : (i += 4) {
                if (loud >= h2[@intCast(i - 1)]) {
                    run = 0;
                } else {
                    run += 1;
                    if (run >= 0x10) {
                        steady = true;
                        break;
                    }
                }
            }
            if (!steady) {
                var blocks: i32 = 0;
                var lo = from;
                while (lo <= n2) : (lo += 0x40) {
                    const hi = @min(lo + 0x3f, n2);
                    var j = lo;
                    while (j <= hi) : (j += 4) {
                        if (loud >= h2[@intCast(j - 1)]) {
                            run = 0;
                        } else {
                            run += 1;
                            if (run >= 0xc) {
                                blocks += 1;
                                break;
                            }
                        }
                    }
                    if (blocks >= 3) {
                        steady = true;
                        break;
                    }
                    if (run < 0xc) blocks = 0;
                    run = 0;
                }
                if (!steady) break :pulse;
            }
            three = @rem(from, 4) == 3;
        }

        var moved = false;
        var ms = start;
        if (lead < 4 or silent_before) {
            if (h1.len == 0) return error.OutOfRange;
            if (70.0 < h1[lead]) {
                ms += @as(i32, @intCast(lead)) * qms;
                moved = true;
            }
        }

        var offbeats = false;
        if (use_list) {
            var seen: std.ArrayList(i32) = .empty;
            defer seen.deinit(alloc);
            const end: usize = @intCast(groups * 8);
            for (list) |pos| {
                if (cands.count <= 0) continue;
                const edge = f(pos) * qbeat;
                if (cands.first - 1 >= end) continue;
                if (cands.first < 1 or end > cands.list.len) return error.OutOfRange;
                next: for (cands.list[@intCast(cands.first - 1)..end]) |v| {
                    if (!(f(v) > edge)) continue;
                    for (seen.items) |o| {
                        if (o == v) continue :next;
                    }
                    try seen.append(alloc, v);
                }
            }
            if (seen.items.len > 0) {
                const m = truncD(beat + 0.5);
                if (m == 0) return error.AnalysisFailed;
                var off: i32 = 0;
                for (seen.items) |v| {
                    const r = f(@rem(v, m));
                    if (r > qbeat and r < beat * 0.75) off += 1;
                }
                if (f(off) / f(@intCast(seen.items.len)) > share) offbeats = true;
            }
        }

        var kind: i32 = 0;
        if (moved) {
            kind = @as(i32, @intFromBool(ms == first_ms)) + 2;
        } else if (offbeats or three or mostly_three) {
            ms = if (first_ms - 0xfa >= 0) first_ms - 0xfa else first_ms;
            if (bpm != 0.0) {
                const beat_ms = inv * 60000.0;
                ms = first_ms - truncD((beat_ms + 1.0) * 0.5);
                if (ms < 0) ms += truncD(beat_ms + 0.5);
            }
            kind = 1;
        } else {
            ms = first_ms;
        }
        return .{ .first_ms = ms, .kind = kind, .sparse = sparse, .steady = ms == first_ms and steady };
    }

    const Onsets = struct {
        /// Positions relative to the first beat, ascending; the dropped
        /// ones are zero and come first.
        list: []i32,
        /// Onset strength of every entry of `list`.
        weights: []f64,
        /// Number of positions kept.
        count: i32,
        /// Index of the first kept one, counted from one.
        first: i32,

        fn deinit(o: *Onsets, alloc: std.mem.Allocator) void {
            alloc.free(o.list);
            alloc.free(o.weights);
        }
    };

    /// Whether the onset flags around quarter beat `qi` look like a
    /// regular pattern the onset belongs to.
    fn patterned(flags: []const u8, qi: i32) bool {
        const q: usize = @intCast(qi);
        const back = flags[q - 4] == 1;
        return (back and flags[q + 2] == 1) or (flags[q - 6] == 1 and flags[q + 5] == 1) or (back and flags[q + 4] == 1);
    }

    /// `FUN_141712f20`: the onsets standing out by 1.14 % in the first
    /// `beats / 8` bars, with their strengths, filtered by their
    /// neighbours two and four beats away and by the onset flags.
    fn strongOnsets(
        self: *SecondPass,
        fs_in: f64,
        bpm_in: f64,
        first_ms: i32,
        positions: []const i32,
        four: bool,
        flags: []const u8,
        segments: []const Segment,
    ) Error!Onsets {
        @setFloatMode(.strict);
        const alloc = self.alloc;
        const groups = positions.len / 8;
        const cap = groups * 8;
        if (cap == 0) return error.AnalysisFailed;
        const cand = try alloc.alloc(i32, cap);
        defer alloc.free(cand);
        @memset(cand, 0);
        const wts = try alloc.alloc(f64, cap);
        defer alloc.free(wts);
        @memset(wts, 0.0);
        const bpm = if (bpm_in == 0.0) 120.0 else bpm_in;
        const fs = if (fs_in == 0.0) 5512.5 else fs_in;
        const inv = 1.0 / bpm;
        const beat = inv * 60.0 * fs;
        const qb = truncD(beat * 0.25 + 0.5);
        var n: usize = 0;
        for (segments[0..groups], 0..) |seg, g| {
            const p0 = positions[g * 4];
            const len = seg.values.len;
            var j: usize = 0;
            scan: while (j + 1 < len) : (j += 1) {
                const cur = seg.order[j] + p0;
                for (cand[0..n]) |o| {
                    if (o - (qb - 0x14) <= cur and cur <= o + qb - 0x14) continue :scan;
                }
                if (n >= cap) continue;
                if (seg.values[j] * 0.9886 <= seg.values[j + 1]) {
                    if (len < j + 3 or seg.values[j + 1] * 0.9886 <= seg.values[j + 2]) break;
                } else {
                    cand[n] = seg.order[j] - 1 + p0;
                    wts[n] = seg.values[j];
                    n += 1;
                }
            }
        }

        try sortWith(alloc, cand, wts);
        const list = try alloc.dupe(i32, cand);
        errdefer alloc.free(list);
        const weights = try alloc.dupe(f64, wts);
        errdefer alloc.free(weights);

        const first = truncD(f(first_ms) * 0.001 * fs + 0.5);
        const r2 = truncD(beat + beat + 0.5);
        const r4 = truncD(inv * 240.0 * fs + 0.5);
        const r8 = truncD(inv * 7.5 * fs + 0.5);
        if (qb == 0) return error.AnalysisFailed;
        for (cand, 0..) |c, i| {
            if (c == 0) continue;
            const two = for (cand) |o| {
                if (o == 0) continue;
                if ((o - r8 <= c - r2 and c - r2 <= o + r8) or (o - r8 <= c + r2 and c + r2 <= o + r8)) break true;
            } else false;
            const fourth = for (cand) |o| {
                if (o == 0) continue;
                if ((o - qb <= c - r4 and c - r4 <= o + r8) or (o - qb <= c + r4 and c + r4 <= o + r8)) break true;
            } else false;
            if (two) {
                const qi = @divTrunc(c - first, qb);
                if (5 < qi and qi + 5 < flags.len) {
                    if (!patterned(flags, qi) or flags[@intCast(qi)] == 1) {
                        cand[i] = 0;
                        wts[i] = 0.0;
                    }
                }
            } else {
                cand[i] = 0;
                wts[i] = 0.0;
            }
            if (!fourth and !two) {
                list[i] = 0;
                weights[i] = 0.0;
            }
        }
        if (!four) {
            for (list) |*a| {
                if (a.* == 0) continue;
                const qi = @divTrunc((a.* - first) - 1, qb);
                if (0 < qi + 1 and qi + 1 < flags.len and flags[@intCast(qi)] == 1) a.* = 0;
            }
        }
        try sortWith(alloc, list, weights);
        var zeros: usize = 0;
        while (zeros < cap and list[zeros] == 0) zeros += 1;
        for (list[zeros..]) |*a| a.* -= first;
        return .{ .list = list, .weights = weights, .count = @intCast(cap - zeros), .first = @intCast(zeros + 1) };
    }

    /// `FUN_1417127a0`: like `strongOnsets` with a finer threshold
    /// (0.115 %) and twice the room; no strengths.
    fn fineOnsets(
        self: *SecondPass,
        fs_in: f64,
        bpm_in: f64,
        first_ms: i32,
        positions: []const i32,
        flags: []const u8,
        segments: []const Segment,
    ) Error!Onsets {
        @setFloatMode(.strict);
        const alloc = self.alloc;
        const groups = positions.len / 8;
        const cap = groups * 16;
        if (cap == 0) return error.AnalysisFailed;
        const list = try alloc.alloc(i32, cap);
        errdefer alloc.free(list);
        @memset(list, 0);
        const bpm = if (bpm_in == 0.0) 120.0 else bpm_in;
        const fs = if (fs_in == 0.0) 5512.5 else fs_in;
        const inv = 1.0 / bpm;
        const beat = inv * 60.0 * fs;
        const qb = truncD(beat * 0.25 + 0.5);
        var n: usize = 0;
        for (segments[0..groups], 0..) |seg, g| {
            const p0 = positions[g * 4];
            const len = seg.values.len;
            var j: usize = 0;
            scan: while (j + 1 < len) : (j += 1) {
                const cur = seg.order[j] + p0;
                for (list[0..n]) |o| {
                    if (o - (qb - 0x14) <= cur and cur <= o + qb - 0x14) continue :scan;
                }
                if (n >= cap) continue;
                if (seg.values[j] * 0.998849369936505 <= seg.values[j + 1]) {
                    if (len < j + 3 or seg.values[j + 1] * 0.998849369936505 <= seg.values[j + 2]) break;
                } else {
                    list[n] = seg.order[j] - 1 + p0;
                    n += 1;
                }
            }
        }
        sortAscending(list);

        const first = truncD(f(first_ms) * 0.001 * fs + 0.5);
        const r2 = truncD(beat + beat + 0.5);
        const r8 = truncD(inv * 7.5 * fs + 0.5);
        if (qb == 0) return error.AnalysisFailed;
        for (list) |*c| {
            if (c.* == 0) continue;
            const lo = c.* - r2;
            const hi = c.* + r2;
            const near = for (list) |o| {
                if (o == 0) continue;
                if ((o - r8 <= lo and lo <= o + r8) or (o - r8 <= hi and hi <= o + r8)) break true;
            } else false;
            if (!near) {
                c.* = 0;
                continue;
            }
            const qi = @divTrunc(c.* - first, qb);
            if (qi < 6 or flags.len <= qi + 5) continue;
            if (!patterned(flags, qi) or flags[@intCast(qi)] == 1) c.* = 0;
        }
        sortAscending(list);
        var zeros: usize = 0;
        while (zeros < cap and list[zeros] == 0) zeros += 1;
        for (list[zeros..]) |*a| a.* -= first;
        return .{ .list = list, .weights = &.{}, .count = @intCast(cap - zeros), .first = @intCast(zeros + 1) };
    }

    /// One bar of the onset signal, sorted (`FUN_141607a10`).
    const Segment = struct {
        /// The samples, largest first.
        values: []f64,
        /// Where each came from, counted from one.
        order: []i32,

        fn deinit(g: *Segment, alloc: std.mem.Allocator) void {
            alloc.free(g.values);
            alloc.free(g.order);
        }
    };

    const Candidates = struct {
        /// Onset positions relative to the first beat, ascending; the
        /// dropped ones are zero and come first.
        list: []i32,
        /// Number of positions kept.
        count: i32,
        /// Index of the first kept one, counted from one.
        first: i32,

        fn deinit(c: *Candidates, alloc: std.mem.Allocator) void {
            alloc.free(c.list);
        }
    };

    /// `FUN_141713d00`: the strongest onsets of each of the first
    /// `beats / 8` bars, kept when another candidate lies two beats away.
    fn candidates(
        self: *SecondPass,
        onset: []const f64,
        fs_in: f64,
        bpm_in: f64,
        first_ms: i32,
        positions: []const i32,
        segments: *std.ArrayList(Segment),
    ) Error!Candidates {
        @setFloatMode(.strict);
        const alloc = self.alloc;
        const groups = positions.len / 8;
        const cap = groups * 8;
        const list = try alloc.alloc(i32, cap);
        errdefer alloc.free(list);
        @memset(list, 0);
        const bpm = if (bpm_in == 0.0) 120.0 else bpm_in;
        const fs = if (fs_in == 0.0) 5512.5 else fs_in;
        const beat = (60.0 / bpm) * fs;
        const tol = truncD(beat * 0.25 + 0.5) - 0x14;
        var taken_all: usize = 0;
        try segments.ensureTotalCapacity(alloc, groups);
        for (0..groups) |g| {
            const p0 = positions[g * 4];
            const len = positions[g * 4 + 4] - p0;
            if (len < 0) return error.AnalysisFailed;
            const src = try window(onset, @as(i64, p0) - 1, len);
            const seg = try sortDescending(alloc, src);
            segments.appendAssumeCapacity(seg);
            // An empty bar makes the binary's sort report failure.
            if (len == 0) return error.AnalysisFailed;
            var taken: usize = 0;
            var j: usize = 0;
            const lim: usize = @intCast(len - 1);
            scan: while (j < lim) : (j += 1) {
                const cur = seg.order[j];
                for (seg.order[0..taken]) |o| {
                    if (o - tol <= cur and cur <= o + tol) continue :scan;
                }
                if (seg.values[j] * 0.9886 <= seg.values[j + 1] or cap <= taken_all) {
                    if (j + 3 > lim + 1 or cap <= taken_all) break;
                    if (seg.values[j + 1] * 0.9886 <= seg.values[j + 2]) break;
                } else {
                    list[taken_all] = p0 - 1 + cur;
                    taken_all += 1;
                    taken += 1;
                }
            }
        }
        if (cap == 0) return error.AnalysisFailed;

        sortAscending(list);
        const r2 = truncD(beat + beat + 0.5);
        const r32 = truncD(beat * 0.03125 + 0.5);
        for (list) |*c| {
            if (c.* == 0) continue;
            const lo = c.* - r2;
            const hi = c.* + r2;
            const keep = for (list) |o| {
                if (o == 0) continue;
                if ((o - r32 <= lo and lo <= o + r32) or (o - r32 <= hi and hi <= o + r32)) break true;
            } else false;
            if (!keep) c.* = 0;
        }
        sortAscending(list);

        var zeros: usize = 0;
        while (zeros < cap and list[zeros] == 0) zeros += 1;
        const shift = truncD(f(first_ms) * 0.001 * fs + 0.5);
        for (list[zeros..]) |*c| c.* -= shift;
        return .{ .list = list, .count = @intCast(cap - zeros), .first = @intCast(zeros + 1) };
    }

    /// `FUN_141714440`: `sig` above 300 Hz (fourth order, run twice),
    /// rectified, smoothed by a 5 Hz one-pole and differentiated.
    fn onsets(self: *SecondPass, sig: []const f64, fs_in: f64) Error!void {
        @setFloatMode(.strict);
        const fs = if (fs_in == 0.0) 5512.5 else fs_in;
        const fs2 = fs + fs;
        const inv = 1.0 / fs2;
        const w = @tan(inv * 1884.9555921538758) * fs2;
        const t = 1.0 / fs;
        const d5 = t * (w * w);
        const d3 = d5 * t;
        const num = ((d3 - 4.0) + d3) - 4.0;
        var hp: [4]Biquad = undefined;
        for (0..2) |i| {
            const c = @cos(f(@intCast(i)) * 0.7853981633974483 + 0.39269908169872414);
            const c2 = c + c;
            const p = (c2 + c2) * w;
            const g = 1.0 / ((d5 + p) * t + 4.0);
            hp[i] = .{ .b0 = g * 4.0, .b1 = g * -8.0, .b2 = g * 4.0, .a1 = num * g, .a2 = ((d3 - p * t) + 4.0) * g };
            hp[i + 2] = hp[i];
        }
        const k = t * (@tan(inv * 31.41592653589793) * fs2);
        const b = k / (k + 2.0);
        const a = (k - 2.0) / (k + 2.0);

        try self.onset.resize(self.alloc, sig.len);
        const y = self.onset.items;
        hp[0].run(sig, y);
        for (hp[1..]) |*s| s.run(y, y);
        for (y) |*v| v.* = @abs(v.*);
        // One-pole smoother (`FUN_141630f90`).
        var st: f64 = 0.0;
        for (y) |*v| {
            const x = v.*;
            const o = x * b + st;
            st = x * b - o * a;
            v.* = o;
        }
        var i: usize = y.len;
        while (i > 1) {
            i -= 1;
            y[i] = y[i] - y[i - 1];
        }
        if (y.len > 0) y[0] = 0.0;
    }

    /// `FUN_141715970`: resets the envelope stage and designs its
    /// filters, a 200 Hz low-pass (fourth order, run twice, at the
    /// rates the binary knows) and a 10 Hz smoother.
    fn designEnvelope(self: *SecondPass, fs: f64) void {
        @setFloatMode(.strict);
        self.env_last = 0.0;
        self.env_offset = 0;
        self.env_max = 1e-4;
        // Here the binary multiplies by the reciprocal instead of dividing.
        const fs2 = fs + fs;
        const inv = 1.0 / fs2;
        const w = @tan(inv * 1256.6370614359173) * fs2;
        self.env_sections = 0;
        const near = struct {
            fn near(x: f64, lo: f64, hi: f64) bool {
                return lo < x and x < hi;
            }
        }.near;
        if (near(fs, 5512.49, 5512.51) or near(fs, 5999.99, 6000.01) or near(fs, 3999.99, 4000.01)) {
            self.env_sections = 4;
            for (0..2) |i| {
                const c = @cos(f(@intCast(i)) * 0.7853981633974483 + 0.39269908169872414);
                self.env_lp[i] = .lowPass(w, (c + c) * w, fs);
                self.env_lp[i + 2] = self.env_lp[i];
            }
        } else if (near(fs, 1378.115, 1378.135) or near(fs, 1499.99, 1500.01) or near(fs, 999.99, 1000.01)) {
            self.env_sections = 2;
            self.env_lp[0] = .lowPass(w, w * 1.4142135623730951, fs);
        }
        const w2 = @tan(inv * 62.83185307179586) * fs2;
        self.env_smooth = .lowPass(w2, w2 * 1.4142135623730951, if (fs == 0.0) 5512.5 else fs);
    }

    /// `FUN_141714890`: the rectified, smoothed 200 Hz band of `sig` is
    /// differentiated and aligned to the grid, then every bar gets
    /// sixteen flags, one per quarter beat, marking its strongest
    /// onsets. `flags` receives them.
    fn envelope(self: *SecondPass, sig: []const f64, bpm: f64, first_ms: i32, fs: f64, flags: *std.ArrayList(u8)) Error!void {
        @setFloatMode(.strict);
        const alloc = self.alloc;
        const kept_offset = self.env_offset;
        const n: i32 = @intCast(sig.len);
        const first = truncD(f(first_ms) * 0.001 * fs + 0.5);
        const beat = truncD((60.0 / bpm) * fs + 0.5);
        const dbeat = f(beat);
        const q = dbeat * 0.25;
        const iq = truncD(q + 0.5);
        const bar = dbeat * 4.0;
        const ibar = truncD(bar);
        if (beat == 0) return error.AnalysisFailed;
        const s1 = first + 1;
        const nb = @divTrunc(n - s1 + 1, beat);
        const nbar = @divTrunc(nb, 4);
        const end = first + nb * beat;

        const y = try alloc.alloc(f64, sig.len);
        defer alloc.free(y);
        if (self.env_sections == 4) {
            self.env_lp[0].run(sig, y);
            for (self.env_lp[1..]) |*s| s.run(y, y);
        } else if (self.env_sections == 2) {
            self.env_lp[0].run(sig, y);
        } else {
            // The binary filters an uninitialised buffer here.
            @memset(y, 0.0);
        }
        for (y) |*v| v.* = @abs(v.*);
        self.env_smooth.run(y, y);

        const span = end - s1;
        const nbars = if (s1 - 1 + ibar * nbar <= n) nbar else nbar - 1;
        if (nbars < 1) {
            try flags.resize(alloc, 1);
            flags.items[0] = 0;
            self.env_last = try at(y, n - 1);
            self.env_offset = kept_offset;
            self.env_max = 1e-4;
            return;
        }
        try flags.resize(alloc, @intCast(nbars * 16));
        @memset(flags.items, 0);

        var offset: i32 = 0;
        if (nbars >= 2) search: {
            var v: f64 = 0.0;
            var d8: i32 = 0;
            var e4: i32 = 0;
            var idx: [8]i32 = @splat(0);
            const m = (nbars - 1) * ibar;
            const tmp = try alloc.alloc(f64, @intCast(@max(m, 0)));
            defer alloc.free(tmp);
            @memcpy(tmp, try window(y, @as(i64, ibar) - 1 + s1, m));
            var k: usize = 0;
            while (k < 8) : (k += 1) {
                if (k > 0 and idx[k - 1] <= m and idx[k - 1] >= 1) tmp[@intCast(idx[k - 1] - 1)] = 0.0;
                var peak: f64 = 0.0;
                if (m != 0) {
                    var best: usize = 0;
                    for (tmp, 0..) |t, i| {
                        if (tmp[best] < t) best = i;
                    }
                    idx[k] = @intCast(best + 1);
                    peak = tmp[best];
                }
                const bars_in = if (bar != 0.0) truncD(f(idx[k]) / bar) else 0xffff;
                const off = (bars_in + 1) * ibar;
                var ref = try at(y, n - 1);
                if (s1 - 1 + off <= n) ref = try at(y, @as(i64, s1) + off - 2);
                if (!(peak * 0.2 < ref and off < m - ibar)) continue;

                const l: i64 = @as(i64, s1) + off;
                const d1 = try at(y, l - 1);
                const d2 = try at(y, l);
                const d3 = try at(y, l + 1);
                var rising: bool = undefined;
                if (ref <= d1) {
                    if (!(d1 <= d2 and d2 <= d3)) continue;
                    rising = true;
                } else {
                    if (!(d2 < d1 and d3 < d2)) continue;
                    rising = false;
                }

                var j: i32 = 0;
                while (j < iq) : (j += 1) {
                    const diff = if (rising)
                        try at(y, l + j) - try at(y, l + j - 1)
                    else
                        try at(y, l - 4 - j) - try at(y, l - 3 - j);
                    if (diff < 0.0) {
                        d8 = (if (rising) j + 1 else -(j + 1)) + off;
                        v = try at(y, @as(i64, s1) + d8 - 2);
                        break;
                    }
                }
                if (!(peak * 0.595662 < v)) continue;

                const w = try window(y, @as(i64, first) + off - 1, @as(i64, ibar) + 1);
                var low = w[0];
                for (w[1..]) |t| {
                    if (t < low) low = t;
                }
                const thr = peak + low;
                var found = false;
                var held: i32 = 0;
                const lim = @divTrunc(beat * 5, 4);
                var p: i64 = @as(i64, s1) + d8 - 2;
                var back = d8;
                var c: i32 = 0;
                while (c < lim) : (c += 1) {
                    back -= 1;
                    const cur = try at(y, p - 1);
                    if (found) {
                        if (cur <= peak * 1.12) {
                            held += 1;
                            if (truncD(q * 0.25) <= held) {
                                if (peak == 0.0) {
                                    offset = 0;
                                    break :search;
                                }
                                if (peak * 2.11 < v) {
                                    offset = truncD((f(off) - f(e4)) + 0.5);
                                    if (s1 <= offset) offset = s1;
                                    break :search;
                                }
                                break;
                            }
                        } else {
                            found = false;
                            held = 0;
                        }
                    } else if (cur <= try at(y, p - 2) and cur < thr * 0.5) {
                        found = true;
                        peak = cur;
                        e4 = back;
                    }
                    p -= 1;
                }
            }
        }
        self.env_offset = offset;

        var i: usize = y.len;
        while (i > 1) {
            i -= 1;
            y[i] = y[i] - y[i - 1];
        }
        if (y.len > 0) y[0] = y[0] - self.env_last;

        if (offset < s1 and end - offset <= n) {
            const cnt = span + 1;
            if (cnt < 0) return error.AnalysisFailed;
            const src = try window(y, @as(i64, s1) - offset - 1, cnt);
            std.mem.copyForwards(f64, y[0..src.len], src);
        }

        var first_max: f64 = 0.0;
        var running: f64 = 1e-4;
        var b: i32 = 0;
        while (b < nbars) : (b += 1) {
            var vals: [16]f64 = undefined;
            const base = f(b) * bar + 1.0;
            for (0..4) |bi| {
                for (0..4) |qi| {
                    const start = truncD((f(@intCast(qi)) * q + f(@intCast(bi)) * dbeat) + base);
                    if (iq < 0) return error.AnalysisFailed;
                    vals[bi * 4 + qi] = maxOf(try window(y, @as(i64, start) - 1, iq));
                }
            }
            for (0..6) |pass| {
                var best: usize = 0;
                var mx = vals[0];
                for (vals[1..], 1..) |t, ti| {
                    if (!(t <= mx)) best = ti;
                    if (mx <= t) mx = t;
                }
                if (pass == 0) first_max = mx;
                if (1e-4 < mx and first_max * 0.596 < mx and running * 0.178 < mx) {
                    flags.items[@intCast(b * 16 + @as(i32, @intCast(best)))] = 1;
                    vals[best] = 0.0;
                }
            }
            if (running <= first_max) running = first_max;
        }
        self.env_max = running;
    }

    /// `FUN_14170ed70`: energy of the 100 Hz low band per quarter beat
    /// (the last quarter runs to the next beat) and per bar.
    fn energy(self: *SecondPass, sig: []const f64, bpm: f64, fs: f64, positions: []const i32) Error!void {
        @setFloatMode(.strict);
        const alloc = self.alloc;
        const count = positions.len;
        const e = try self.beatEnergy(&self.en_lp, sig, bpm, fs, positions, 2);
        self.quarters.deinit(alloc);
        self.quarters = .fromOwnedSlice(e);
        if (fs <= 5512.45 or 5512.55 <= fs) {
            for (e) |*v| v.* = v.* * 4.0;
        }
        const nbar = count / 4;
        try self.bars.resize(alloc, nbar);
        for (self.bars.items, 0..) |*s, bi| {
            var acc: f64 = 0.0;
            for (e[bi * 16 ..][0..16]) |v| acc += v;
            s.* = acc;
        }
    }
};

test "apply shifts and renumbers" {
    var entries = [_]grid.Entry{
        .{ .number = 1, .tempo = 15009, .ms = 54, .us = 693 },
        .{ .number = 2, .tempo = 15009, .ms = 454, .us = 421 },
        .{ .number = 3, .tempo = 15009, .ms = 854, .us = 149 },
    };
    const start = startOf(&entries, 15009);
    try std.testing.expectEqual(@as(i64, 54), start.first_ms);
    try std.testing.expectEqual(@as(i32, 1), start.number_code);
    try std.testing.expect(!apply(&entries, start, .{ .first_ms = 54, .number_code = 1 }));
    try std.testing.expect(apply(&entries, start, .{ .first_ms = 254, .number_code = 2 }));
    try std.testing.expectEqual(@as(u32, 254), entries[0].ms);
    try std.testing.expectEqual(@as(u16, 693), entries[0].us);
    try std.testing.expectEqual(@as(u32, 1054), entries[2].ms);
    try std.testing.expectEqual(@as(u16, 4), entries[0].number);
    try std.testing.expectEqual(@as(u16, 1), entries[1].number);
    try std.testing.expectEqual(@as(u16, 2), entries[2].number);
}

test "the first beat steps back when its tempo is not the track's" {
    const entries = [_]grid.Entry{.{ .number = 1, .tempo = 12000, .ms = 700, .us = 0 }};
    const start = startOf(&entries, 12050);
    try std.testing.expectEqual(@as(i64, 700 - 497), start.first_ms);
    try std.testing.expectEqual(@as(i32, 4), start.number_code);
}

test "init derives the block and the analysed length" {
    var sp = (try SecondPass.init(std.testing.allocator, 441000, 44100, 12000, 0, 1, 0)).?;
    defer sp.deinit();
    try std.testing.expectEqual(@as(i32, 75264), sp.block);
    try std.testing.expectEqual(@as(i32, 55125), sp.max_dec);
    try std.testing.expect((try SecondPass.init(std.testing.allocator, 441000, 44100, 12000, 501, 1, 0)) == null);
}
