// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

//! Rekordbox's beat analysis, from decoded audio to the wire grid.
//!
//! The analyzer of rekordbox 6.8.6 runs four units over the track in
//! 1/75 s chunks and settles the grid once the audio ends:
//!
//! * the *detector* filters the mono mix into six bands, follows the
//!   peaks of each and emits an event whenever the spacing of a band's
//!   peaks matches a beat length;
//! * the *tempo estimator* turns the events into one tempo and a first
//!   list of beats;
//! * the *envelope maker* tests that list against a low-frequency
//!   envelope and may move it by half a beat;
//! * the *beat adjuster* slides the list onto the attacks of a second
//!   envelope, fixes the tempo and lays the final, evenly spaced beats.
//!
//! [grid](#rekordlib.beatgrid.grid) then writes the beats as wire
//! entries, and a *second pass* over the audio
//! ([phrase](#rekordlib.beatgrid.phrase)) looks at where the bars and
//! the first beat fall: it may move the whole grid by a number of
//! milliseconds — half a beat, or some beats when the track opens with
//! silence — and renumber the bars.
//!
//! Every unit is a transcription of the binary, checked against the
//! binary's own output; the units' files name the functions they mirror.
//! Not covered: the Dynamic analysis mode, where the tempo may vary.

const std = @import("std");
const builtin = @import("builtin");

pub const adjust = @import("beatgrid/adjust.zig");
pub const detector = @import("beatgrid/detector.zig");
pub const envelope = @import("beatgrid/envelope.zig");
pub const grid = @import("beatgrid/grid.zig");
pub const phrase = @import("beatgrid/phrase.zig");
pub const tempo = @import("beatgrid/tempo.zig");

pub const Beat = grid.Beat;
pub const Entry = grid.Entry;
pub const Grid = grid.Grid;
pub const TempoRange = grid.TempoRange;

/// The only sample rate the analysis is transcribed and verified for.
pub const sample_rate: u32 = 44_100;

/// Frames per analyzer chunk: 1/75 s.
const chunk_frames = sample_rate / 75;

comptime {
    // The detector and the estimator each declare the binary's 24-byte
    // event record; the pipeline hands the list over by pointer.
    std.debug.assert(@sizeOf(detector.Event) == @sizeOf(tempo.Event));
    for (.{ "pos", "interval_ms", "band" }) |name| {
        std.debug.assert(@offsetOf(detector.Event, name) == @offsetOf(tempo.Event, name));
    }
}

/// The analyzer's beat list before it becomes the wire grid.
pub const BeatList = struct {
    /// Track tempo in BPM; zero without beats.
    tempo: f32 = 0,
    /// The beats; the caller owns them.
    beats: []Beat = &.{},
    /// Analyzed length in samples: the frame count minus one.
    total: i32 = 0,
};

/// The analyzer runs with the SSE flush-to-zero mode on (its init sets
/// `MXCSR` bit 15): a result too small for a normal float becomes zero.
/// Its filters ring down through that range on every silent passage, so
/// the mode decides both their exact output there and whether the
/// analysis crawls through subnormal arithmetic. The guard sets the mode
/// for the calling thread and puts the old one back. Where there is no
/// such mode to set, the analysis runs without it.
const FlushToZero = struct {
    saved: u64 = 0,

    fn enter() FlushToZero {
        switch (builtin.cpu.arch) {
            .x86_64 => {
                const csr = readMxcsr();
                writeMxcsr(csr | 0x8000);
                return .{ .saved = csr };
            },
            .aarch64 => {
                const fpcr = asm volatile ("mrs %[r], fpcr"
                    : [r] "=r" (-> u64),
                );
                asm volatile ("msr fpcr, %[r]"
                    :
                    : [r] "r" (fpcr | (1 << 24)),
                );
                return .{ .saved = fpcr };
            },
            else => return .{},
        }
    }

    fn leave(mode: FlushToZero) void {
        switch (builtin.cpu.arch) {
            .x86_64 => writeMxcsr(@truncate(mode.saved)),
            .aarch64 => asm volatile ("msr fpcr, %[r]"
                :
                : [r] "r" (mode.saved),
            ),
            else => {},
        }
    }
};

// `MXCSR` only moves through memory. The address goes in a named register:
// the LLVM backend miscompiles an `"m"` input operand, and the self-hosted
// one takes no `(%[ptr])` operand.
fn readMxcsr() u32 {
    var csr: u32 = 0;
    asm volatile ("stmxcsr (%%rax)"
        :
        : [ptr] "{rax}" (&csr),
        : .{ .memory = true });
    return csr;
}

fn writeMxcsr(value: u32) void {
    asm volatile ("ldmxcsr (%%rax)"
        :
        : [ptr] "{rax}" (&value),
        : .{ .memory = true });
}

/// The driver's hand-off: the analyzer takes its samples as `i16`-ranged
/// floats. The inverted lower test sends a NaN to the bottom of the range.
fn toS16(x: f32) f32 {
    @setFloatMode(.strict);
    const scaled = x * 32768.0;
    const clamped: f32 = if (!(scaled >= -32768.0)) -32768.0 else if (scaled > 32767.0) 32767.0 else scaled;
    return @trunc(clamped);
}

/// Runs the four analyzer units over a track. `src` is a stereo frame
/// source at [sample_rate](#rekordlib.beatgrid.sample_rate) — `frameCount`,
/// `leftAt`, `rightAt`, samples in [−1, 1).
pub fn analyzeBeats(alloc: std.mem.Allocator, src: anytype) error{OutOfMemory}!BeatList {
    @setFloatMode(.strict);
    const n = src.frameCount();
    // The analyzer takes the last sample index as its length and refuses
    // a length of zero; lengths past `i32` are not something it handles.
    if (n < 2 or n - 1 > std.math.maxInt(i32)) return .{};
    const total: i32 = @intCast(n - 1);

    const float_mode = FlushToZero.enter();
    defer float_mode.leave();

    var det = detector.Detector.init(alloc, sample_rate, total) catch return error.OutOfMemory;
    defer det.deinit();
    var env = try envelope.EnvelopeMaker.init(alloc, sample_rate, total);
    defer env.deinit(alloc);
    var adj = (try adjust.BeatAdjust.init(alloc, sample_rate, total)) orelse return .{ .total = total };
    defer adj.deinit(alloc);

    var mono: [chunk_frames]f32 = undefined;
    var s16: [2 * chunk_frames]i16 = undefined;
    const frames: usize = @intCast(total);
    var at: usize = 0;
    while (at < frames) {
        const len: usize = @min(chunk_frames, frames - at);
        for (0..len) |i| {
            const l = toS16(src.leftAt(at + i));
            const r = toS16(src.rightAt(at + i));
            mono[i] = (l + r) * @as(f32, 1.0 / 65536.0);
            s16[2 * i] = @intFromFloat(l);
            s16[2 * i + 1] = @intFromFloat(r);
        }
        _ = det.feed(mono[0..len]) catch return error.OutOfMemory;
        env.feed(s16[0 .. 2 * len]);
        try adj.feed(alloc, s16[0 .. 2 * len]);
        at += len;
    }

    const events: []const tempo.Event = @ptrCast(det.events());
    // Where the binary would fault on its input, there is no grid.
    const first = tempo.estimate(alloc, events, sample_rate, total) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.DegenerateInput => return .{ .total = total },
    };
    var bpm = first.tempo;
    var beats: std.ArrayList(Beat) = .fromOwnedSlice(first.beats);
    errdefer beats.deinit(alloc);

    env.finalize(alloc, bpm, &beats) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // The binary reads memory it does not own here; the list stays
        // as the estimator left it.
        error.UndefinedInBinary => {},
    };
    adj.finalize(alloc, &bpm, &beats) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.DegenerateInterval => {
            beats.deinit(alloc);
            return .{ .total = total };
        },
    };
    return .{ .tempo = bpm, .beats = try beats.toOwnedSlice(alloc), .total = total };
}

/// Runs the second pass over the track and applies what it decides to
/// `entries`: all beat times moved by one amount, the bars renumbered.
/// The grid stays as it is where the analyzer skips the pass (a grid of
/// under eight beats, a first beat later than one beat into the track, a
/// track over two hours) and where the pass gives up.
fn secondPass(alloc: std.mem.Allocator, src: anytype, total: i32, tempo_centi: u32, entries: []Entry) error{OutOfMemory}!void {
    if (entries.len < 8 or tempo_centi > std.math.maxInt(i32)) return;
    const centi: i32 = @intCast(tempo_centi);
    const start = phrase.startOf(entries, centi);
    if (!phrase.wanted(@intCast(total), sample_rate, centi, start, 2, entries.len)) return;
    const first_ms = std.math.cast(i32, start.first_ms) orelse return;
    var pass = (try phrase.SecondPass.init(alloc, total, sample_rate, centi, first_ms, start.number_code, 0)) orelse return;
    defer pass.deinit();

    const block = phrase.SecondPass.blockFrames(sample_rate);
    const left = try alloc.alloc(f32, block);
    defer alloc.free(left);
    const right = try alloc.alloc(f32, block);
    defer alloc.free(right);
    const frames: usize = @intCast(total);
    var at: usize = 0;
    while (!pass.finished() and at < frames) {
        const len = @min(block, frames - at);
        for (0..len) |i| {
            left[i] = toS16(src.leftAt(at + i));
            right[i] = toS16(src.rightAt(at + i));
        }
        pass.feed(left[0..len], right[0..len]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // The binary reads outside its buffers or reports failure.
            error.OutOfRange, error.AnalysisFailed, error.TooManyFrames => return,
        };
        at += len;
    }
    if (pass.result()) |result| _ = phrase.apply(entries, start, result);
}

/// Analyzes a track into its wire grid; the caller owns `entries`. See
/// [analyzeBeats](#rekordlib.beatgrid.analyzeBeats) for `src`.
pub fn analyze(alloc: std.mem.Allocator, src: anytype, range: TempoRange) error{OutOfMemory}!Grid {
    const float_mode = FlushToZero.enter();
    defer float_mode.leave();

    const list = try analyzeBeats(alloc, src);
    defer alloc.free(list.beats);
    const result = grid.build(alloc, list.beats, list.tempo, sample_rate, list.total, range) catch return error.OutOfMemory;
    errdefer alloc.free(result.entries);
    try secondPass(alloc, src, list.total, result.tempo, result.entries);
    return result;
}

test {
    _ = grid;
    _ = phrase;
}
