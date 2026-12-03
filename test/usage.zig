// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

//! The snippets of `docs/USAGE.md`, compiled and run. Each sits between a
//! `// usage: begin` and a `// usage: end` line, in the order the document
//! shows them; the last test fails when a snippet here and its block there
//! differ, so neither can change alone.

const zig_std = @import("std");
const testing = zig_std.testing;
const rekordlib = @import("rekordlib");

/// What the snippets reach through `std`, with a `debug.print` that
/// formats its arguments and writes nowhere, so running them prints
/// nothing.
const std = struct {
    pub const Io = zig_std.Io;
    pub const mem = zig_std.mem;
    pub const debug = struct {
        pub fn print(comptime fmt: []const u8, args: anytype) void {
            _ = zig_std.fmt.count(fmt, args);
        }
    };
};

const some_path = "/Contents/Some artist/01 Some track.mp3";
const sample_rate = 44_100;

/// What the snippets call `track` or `other`: anything with an `id`.
const TrackRef = struct { id: rekordlib.device_export.TrackId };

fn trackRef(ex: *rekordlib.DeviceExport, title: []const u8) !TrackRef {
    var rec = (try ex.trackByTitle(title)).?;
    defer rec.deinit();
    return .{ .id = rec.view.id };
}

/// Four seconds of a 220 Hz tone, the PCM the snippets analyse.
fn makeTone(alloc: zig_std.mem.Allocator) ![]f32 {
    const samples = try alloc.alloc(f32, 4 * sample_rate);
    for (samples, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / sample_rate;
        s.* = 0.5 * @sin(2.0 * zig_std.math.pi * 220.0 * t);
    }
    return samples;
}

fn tmpRoot(tmp: *testing.TmpDir, alloc: zig_std.mem.Allocator) ![]u8 {
    return zig_std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
}

/// Saves an export under `tmp` and returns its root: "Some track" at
/// `some_path`, analysed and carrying a hot cue, in the playlist
/// "Chill af", and an unanalysed "Other track".
fn makeExport(tmp: *testing.TmpDir, alloc: zig_std.mem.Allocator) ![]u8 {
    const io = testing.io;
    const root = try tmpRoot(tmp, alloc);
    errdefer alloc.free(root);

    var ex = try rekordlib.DeviceExport.create(alloc, io, zig_std.Io.Dir.cwd(), root, .{});
    defer ex.deinit();

    const tone = try makeTone(alloc);
    defer alloc.free(tone);
    var columns = try rekordlib.anlz.buildColumnsFromPcm(alloc, .{ .mono = tone });
    defer columns.deinit(alloc);
    var input = try rekordlib.anlz.buildAnalysis(alloc, .{
        .sample_rate = sample_rate,
        .sample_count = tone.len,
        .tempo = 126.0,
        .beatgrid = &.{
            .{ .index = -4, .sample_offset = 0 },
            .{ .index = 1, .sample_offset = 2 * sample_rate },
        },
        .cues = &.{.{ .hot_cue = 1, .sample_offset = sample_rate, .label = "Drop" }},
    }, &columns);
    defer input.deinit();

    const track = try ex.addTrack(.{
        .title = "Some track",
        .tempo = 126.0,
        .file_path = some_path,
        .analysis = &input.analysis,
    });
    _ = try ex.addTrack(.{ .title = "Other track", .file_path = "/Contents/other.mp3" });
    const playlist = try ex.createPlaylist("Chill af", .root);
    try ex.addTrackToPlaylist(playlist, track.id);
    try ex.save();
    return root;
}

test "usage: update a track" {
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try makeExport(&tmp, alloc);
    defer alloc.free(root);

    {
        // usage: begin
        var ex = try rekordlib.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
        defer ex.deinit();

        // Titles are not unique (file_path is the dedup key — trackByPath
        // resolves it); trackByTitle returns the first one, as a record that
        // owns its strings.
        var rec = (try ex.trackByTitle("Some track")) orelse return error.TrackNotFound;
        defer rec.deinit();

        // TrackPatch fields left null stay untouched; only `title` changes here.
        try ex.updateTrack(rec.view.id, .{ .title = "New title" });

        // save() is the only call that writes to disk.
        try ex.save();
        // usage: end
    }

    var ex = try rekordlib.DeviceExport.open(alloc, io, zig_std.Io.Dir.cwd(), root);
    defer ex.deinit();
    var rec = (try ex.trackByPath(some_path)).?;
    defer rec.deinit();
    try testing.expectEqualStrings("New title", rec.view.title);
}

fn readAndEditAnalysis(
    ex: *rekordlib.DeviceExport,
    track: TrackRef,
    reached_end: *bool,
) !void {
    // usage: begin
    var parsed = (try ex.trackAnalysis(track.id)) orelse return; // null: no analysis
    defer parsed.deinit();
    const analysis = &parsed.analysis;

    for (analysis.hot_cues orelse &.{}) |cue|
        std.debug.print("hot cue {d} at {d} ms\n", .{ cue.hot_cue, cue.time });

    // Add a memory cue. The result's arena owns the new slice too.
    const old = analysis.memory_cues orelse &.{};
    const cues = try parsed.arena.allocator().alloc(rekordlib.anlz.Cue, old.len + 1);
    @memcpy(cues[0..old.len], old);
    cues[old.len] = .{ .time = 61_500 };
    analysis.memory_cues = cues;

    try ex.updateTrack(track.id, .{ .analysis = analysis });
    try ex.save();
    // usage: end
    reached_end.* = true;
}

test "usage: read and edit a track's analysis" {
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try makeExport(&tmp, alloc);
    defer alloc.free(root);

    var ex = try rekordlib.DeviceExport.open(alloc, io, zig_std.Io.Dir.cwd(), root);
    defer ex.deinit();
    const track = try trackRef(&ex, "Some track");

    var reached_end = false;
    try readAndEditAnalysis(&ex, track, &reached_end);
    try testing.expect(reached_end);

    var after = (try ex.trackAnalysis(track.id)).?;
    defer after.deinit();
    try testing.expectEqual(1, after.analysis.hot_cues.?.len);
    const memory = after.analysis.memory_cues.?;
    try testing.expectEqual(61_500, memory[memory.len - 1].time);
}

test "usage: remove a track" {
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try makeExport(&tmp, alloc);
    defer alloc.free(root);

    var ex = try rekordlib.DeviceExport.open(alloc, io, zig_std.Io.Dir.cwd(), root);
    defer ex.deinit();
    const id = (try trackRef(&ex, "Some track")).id;

    // usage: begin
    // The analysis directory is kept by default — another track's path may
    // hash onto it; pass .{ .delete_analysis_files = true } to delete it too.
    try ex.removeTrack(id, .{});
    // usage: end

    try testing.expect((try ex.trackByPath(some_path)) == null);
}

test "usage: create an export" {
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp, alloc);
    defer alloc.free(root);

    const left = try makeTone(alloc);
    defer alloc.free(left);
    const right = left;
    const sample_count = left.len;

    {
        // usage: begin
        // created_date is stamped into the OneLibrary db; the library reads no clock.
        var ex = try rekordlib.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), root, .{ .created_date = "2026-11-28" });
        defer ex.deinit();

        // Waveform columns from decoded PCM: f32 in [-1, 1) at 44 100 Hz — the
        // only rate Rekordbox's analysis supports. `.mono` is duplicated to both
        // channels on the fly; `.interleaved` can also be passed.
        var columns = try rekordlib.anlz.buildColumnsFromPcm(
            alloc,
            .{ .planar = .{ .left = left, .right = right } },
        );
        defer columns.deinit(alloc);

        const period = 60.0 / 126.0 * 44_100.0;
        const drop = 5.0 * period;
        // Beat numbers may go negative — Rekordbox grids start at -4.
        const beatgrid = [_]rekordlib.anlz.BeatMarker{
            .{ .index = -4, .sample_offset = 0 },
            .{ .index = 1, .sample_offset = drop },
        };

        var input = try rekordlib.anlz.buildAnalysis(alloc, .{
            .sample_rate = 44_100,
            .sample_count = sample_count,
            .tempo = 126.0, // null derives the tempo per grid segment
            .beatgrid = &beatgrid,
            .main_cue = drop,
            .cues = &.{.{ .hot_cue = 1, .sample_offset = drop, .label = "Drop" }},
        }, &columns);
        defer input.deinit();

        const track = try ex.addTrack(.{
            .title = "Some track",
            .artist = "Some artist",
            .key = "Am",
            .tempo = 126.0,
            // filename defaults to the basename of file_path.
            .file_path = "/Contents/Some artist/01 Some track.mp3",
            // Borrowed for the call only: the ANLZ files are serialized right
            // away, so `input` may be freed once addTrack returns.
            .analysis = &input.analysis,
        });

        const folder = try ex.createPlaylistFolder("Warmup", .root);
        const playlist = try ex.createPlaylist("Chill af", folder);
        try ex.addTrackToPlaylist(playlist, track.id);

        try ex.save();
        // usage: end
    }

    var ex = try rekordlib.DeviceExport.open(alloc, io, zig_std.Io.Dir.cwd(), root);
    defer ex.deinit();
    var rec = (try ex.trackByPath(some_path)).?;
    defer rec.deinit();
    try testing.expectEqualStrings("Some artist", rec.view.artist);
    var analysis = (try ex.trackAnalysis(rec.view.id)).?;
    defer analysis.deinit();
    try testing.expectEqual(1, analysis.analysis.hot_cues.?.len);
}

test "usage: columns from your own bands" {
    const alloc = testing.allocator;

    // usage: begin
    const bands = [_]rekordlib.anlz.Band{
        .{ .low = 96, .mid = 160, .high = 20, .peak = 190 },
        .{ .low = 88, .mid = 171, .high = 24, .peak = 195 },
        // ...
    };

    var columns = try rekordlib.anlz.buildColumnsFromBands(alloc, &bands);
    defer columns.deinit(alloc);
    // usage: end

    const detail_len = columns.detail_mono.len;
    try testing.expect(detail_len > 0);
    var built = try rekordlib.anlz.buildAnalysis(alloc, .{
        .sample_rate = 44_100,
        .sample_count = 44_100,
    }, &columns);
    defer built.deinit();
    try testing.expectEqual(detail_len, built.analysis.detail_mono.?.len);
}

test "usage: a beat grid from the audio" {
    const alloc = testing.allocator;

    const left = try makeTone(alloc);
    defer alloc.free(left);
    const right = left;
    const sample_count = left.len;
    var columns: rekordlib.anlz.WaveformColumns = .{};

    // usage: begin
    // The same PCM as buildColumnsFromPcm takes. `.tempo_range` is Rekordbox's
    // BPM Range preference, 70-180 unless you say otherwise.
    var grid = try rekordlib.anlz.buildBeatgridFromPcm(
        alloc,
        .{ .planar = .{ .left = left, .right = right } },
        .{},
    );
    defer grid.deinit(alloc);

    var input = try rekordlib.anlz.buildAnalysis(alloc, .{
        .sample_rate = 44_100,
        .sample_count = sample_count,
        // Written as it is; `beatgrid` and `tempo` are not read.
        .analyzed_beatgrid = &grid,
    }, &columns);
    defer input.deinit();

    // The track's BPM, for TrackInput.tempo. Zero: no beat was found.
    const tempo = grid.tempo;
    // usage: end

    // The tempo and the grid come together or not at all.
    try testing.expectEqual(tempo > 0, input.analysis.beats != null);
    try testing.expectEqual(tempo > 0, input.analysis.beats_extended != null);
}

test "usage: change a playlist's entries" {
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try makeExport(&tmp, alloc);
    defer alloc.free(root);

    var ex = try rekordlib.DeviceExport.open(alloc, io, zig_std.Io.Dir.cwd(), root);
    defer ex.deinit();
    const track = try trackRef(&ex, "Some track");
    const other = try trackRef(&ex, "Other track");
    var tree = try ex.playlists();
    defer tree.deinit();
    const playlist = tree.roots[0].playlist.id;

    // usage: begin
    try ex.removeTrackFromPlaylist(playlist, track.id);
    try ex.setPlaylistTracks(playlist, &.{ track.id, other.id });
    // usage: end

    const ids = try ex.playlistTrackIds(alloc, playlist);
    defer alloc.free(ids);
    try testing.expectEqualSlices(rekordlib.device_export.TrackId, &.{ track.id, other.id }, ids);
}

test "usage: tag a track and read the tags back" {
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try makeExport(&tmp, alloc);
    defer alloc.free(root);

    var ex = try rekordlib.DeviceExport.open(alloc, io, zig_std.Io.Dir.cwd(), root);
    defer ex.deinit();
    const track = try trackRef(&ex, "Some track");

    // usage: begin
    const category = try ex.getOrCreateTagCategory("Mood");
    const warm_up = try ex.getOrCreateTag(category, "Warm-up");
    const vocal = try ex.getOrCreateTag(category, "Vocal");
    try ex.addTagsToTrack(track.id, &.{ warm_up, vocal });
    // usage: end

    // usage: begin
    var tree = try ex.tags();
    defer tree.deinit();
    for (tree.categories) |c| {
        std.debug.print("{s}: {d} tags\n", .{ c.name, c.tags.len });
    }
    const tag_ids = try ex.trackTagIds(alloc, track.id);
    defer alloc.free(tag_ids);
    // usage: end

    try testing.expectEqual(1, tree.categories.len);
    try testing.expectEqual(2, tag_ids.len);
}

test "usage: log and read play history" {
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try makeExport(&tmp, alloc);
    defer alloc.free(root);

    var ex = try rekordlib.DeviceExport.open(alloc, io, zig_std.Io.Dir.cwd(), root);
    defer ex.deinit();
    const track = try trackRef(&ex, "Some track");

    // usage: begin
    // Log a session: create it, then append tracks in play order. Entry
    // positions are assigned for you — dense from 1, continuing across
    // save and reopen.
    const session = try ex.createHistorySession("HISTORY 001");
    try ex.addTrackToHistory(session, track.id);

    // Read it back: the sessions, then each one's tracks in play order.
    var list = try ex.historySessions();
    defer list.deinit();
    for (list.sessions) |s| {
        const played = try ex.historyTrackIds(alloc, s.id);
        defer alloc.free(played);
        std.debug.print("{s}: {d} tracks\n", .{ s.name, played.len });
    }
    // usage: end

    try testing.expectEqual(1, list.sessions.len);
}

fn readOneLibrary(
    alloc: zig_std.mem.Allocator,
    io: zig_std.Io,
    root: []const u8,
    reached_end: *bool,
) !void {
    // usage: begin
    var ex = try rekordlib.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();

    const lib = (try ex.oneLibrary()) orelse return;

    // The join to the pdb side is by device file path: content.path holds
    // the same values as the pdb Track rows' file_path.
    const content = lib.contentByPath("/Contents/Some artist/01 Some track.mp3") orelse return;

    std.debug.print("played {d} times\n", .{content.djPlayCount orelse 0});
    // usage: end
    reached_end.* = true;
}

test "usage: read the OneLibrary db" {
    if (rekordlib.onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try makeExport(&tmp, alloc);
    defer alloc.free(root);

    var reached_end = false;
    try readOneLibrary(alloc, testing.io, root, &reached_end);
    try testing.expect(reached_end);
}

test "usage: load and update settings" {
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try makeExport(&tmp, alloc);
    defer alloc.free(root);

    // usage: begin
    var ex = try rekordlib.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();

    const settings = try ex.settings();

    if (settings.my_setting) |s| {
        std.debug.print("quantize {s}, jog mode {s}\n", .{
            @tagName(s.quantize),
            @tagName(s.jog_mode),
        });
    }
    // usage: end

    try testing.expect(settings.my_setting != null);

    // usage: begin
    try ex.updateSettings(.{ .my_setting = .{ .jog_mode = .cdj } });
    // usage: end

    try ex.save();
    try testing.expectEqual(.cdj, (try ex.settings()).my_setting.?.jog_mode);
}

test "usage: read and write the inner files directly" {
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try makeExport(&tmp, alloc);
    defer alloc.free(root);

    // usage: begin
    // Layout derives the path of every file in an export from the root.
    const layout = rekordlib.device_export.Layout{ .root = root };
    const dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer dir.close(io);

    // pdb_limit / anlz_limit: the writer's own size caps, published for
    // this manual path.
    const pdb_path = try layout.exportPdb(alloc);
    defer alloc.free(pdb_path);
    const image = try dir.readFileAlloc(io, pdb_path, alloc, rekordlib.device_export.pdb_limit);
    defer alloc.free(image);

    var db = try rekordlib.pdb.Database.parse(alloc, image, .plain);
    defer db.deinit();

    var it = try db.rows(.tracks);
    while (try it.next()) |row| {
        const track = row.track; // a raw pdb.Track: foreign-key ids, format strings...
        std.debug.print("#{d}: {d}.{d:0>2} BPM\n", .{
            track.id,
            track.tempo / 100,
            track.tempo % 100,
        });
    }
    // usage: end

    // usage: begin
    const dat_path = try layout.anlzDatFile(alloc, "/Contents/Some artist/01 Some track.mp3");
    defer alloc.free(dat_path);
    const dat = try dir.readFileAlloc(io, dat_path, alloc, rekordlib.device_export.anlz_limit);
    defer alloc.free(dat);

    var file = try rekordlib.anlz.Anlz.parse(alloc, dat);
    defer file.deinit();

    if (file.findSection(.beat_grid)) |section| {
        for (section.beats) |beat|
            std.debug.print("{d} ms, {d}.{d:0>2} BPM\n", .{
                beat.time,
                beat.tempo / 100,
                beat.tempo % 100,
            });
    }
    // usage: end

    try testing.expect(file.findSection(.beat_grid) != null);

    // usage: begin
    const ext_path = try layout.anlzExtFile(alloc, "/Contents/Some artist/01 Some track.mp3");
    defer alloc.free(ext_path);
    const ext = try dir.readFileAlloc(io, ext_path, alloc, rekordlib.device_export.anlz_limit);
    defer alloc.free(ext);

    // The siblings of one track as a single Analysis. A file the track
    // lacks is left null, here the .2EX.
    var parsed = try rekordlib.anlz.parseAnalysis(alloc, .{ .dat = dat, .ext = ext });
    defer parsed.deinit();
    parsed.analysis.hot_cues = &.{};

    // Back to one image per sibling; null where the analysis has nothing
    // for that file.
    var images = try rekordlib.anlz.serializeAnalysis(
        alloc,
        &parsed.analysis,
        "/Contents/Some artist/01 Some track.mp3",
    );
    defer images.deinit(alloc);
    if (images.dat) |bytes| try rekordlib.device_export.writeFileAtomic(io, dir, dat_path, bytes);
    // usage: end

    var ex = try rekordlib.DeviceExport.open(alloc, io, zig_std.Io.Dir.cwd(), root);
    defer ex.deinit();
    var after = (try ex.trackAnalysis((try trackRef(&ex, "Some track")).id)).?;
    defer after.deinit();
    try testing.expectEqual(0, after.analysis.hot_cues.?.len);
}

test "USAGE.md shows the snippets compiled here" {
    const begin = "// usage: begin";
    const end = "// usage: end";
    var doc = zig_std.mem.splitScalar(u8, @embedFile("usage_md"), '\n');
    var source = zig_std.mem.splitScalar(u8, @embedFile("usage.zig"), '\n');

    var blocks: usize = 0;
    while (doc.next()) |fence_line| {
        const fence = zig_std.mem.trimEnd(u8, fence_line, "\r");
        if (!zig_std.mem.eql(u8, fence, "```zig")) continue;
        blocks += 1;
        const indent = while (source.next()) |source_line| {
            const line = zig_std.mem.trimEnd(u8, source_line, "\r");
            const code = zig_std.mem.trimStart(u8, line, " ");
            if (zig_std.mem.eql(u8, code, begin)) break line.len - code.len;
        } else return error.SnippetNotCompiled;

        while (doc.next()) |shown_line| {
            // A checkout that rewrites line endings leaves a `\r` on each.
            const shown = zig_std.mem.trimEnd(u8, shown_line, "\r");
            const line = zig_std.mem.trimEnd(u8, source.next() orelse return error.SnippetCutShort, "\r");
            const code = zig_std.mem.trimStart(u8, line, " ");
            if (zig_std.mem.eql(u8, shown, "```")) {
                try testing.expectEqualStrings(end, code);
                break;
            }
            try testing.expectEqualStrings(shown, if (line.len < indent) code else line[indent..]);
        }
    }
    try testing.expect(blocks > 0);

    while (source.next()) |line| {
        const code = zig_std.mem.trim(u8, line, " \r");
        if (zig_std.mem.eql(u8, code, begin)) return error.SnippetNotInUsage;
    }
}
