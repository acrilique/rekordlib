// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

//! The C API, called the way a C program calls it: through the declarations
//! of `include/rekordlib.h` (translated, imported as `rekordlib_h`), linked
//! against the `rekordlib` static library.

const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const h = @import("rekordlib_h");

const sample_rate = 44_100;
const some_path = "/Contents/Some artist/01 Some track.mp3";

fn str(s: []const u8) h.rl_str {
    return .{ .ptr = s.ptr, .len = s.len };
}

fn text(s: h.rl_str) []const u8 {
    return s.ptr[0..s.len];
}

fn ok(status: h.rl_status) !void {
    if (status == h.RL_OK) return;
    std.debug.print("{s}: {s}\n", .{ h.rl_status_name(status), h.rl_last_error_message() });
    return error.Status;
}

fn expectStatus(expected: c_int, status: h.rl_status) !void {
    try testing.expectEqual(@as(h.rl_status, @intCast(expected)), status);
}

fn tmpRoot(tmp: *testing.TmpDir, alloc: std.mem.Allocator) ![]u8 {
    return std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
}

/// Four seconds of a 220 Hz tone.
fn makeTone(alloc: std.mem.Allocator) ![]f32 {
    const samples = try alloc.alloc(f32, 4 * sample_rate);
    for (samples, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / sample_rate;
        s.* = 0.5 * @sin(2.0 * std.math.pi * 220.0 * t);
    }
    return samples;
}

fn buildAnalysis(alloc: std.mem.Allocator) !*h.rl_analysis {
    const tone = try makeTone(alloc);
    defer alloc.free(tone);
    const beatgrid = [_]h.rl_beat_marker{
        .{ .index = -4, .sample_offset = 0 },
        .{ .index = 1, .sample_offset = 2 * sample_rate },
    };
    var cue = std.mem.zeroes(h.rl_cue_input);
    cue.hot_cue = 1;
    cue.sample_offset = sample_rate;
    cue.label = str("Drop");
    cue.r = 0x4D;
    cue.g = 0x80;
    cue.b = 0xFF;
    var pd = std.mem.zeroes(h.rl_performance_data);
    pd.sample_rate = sample_rate;
    pd.sample_count = tone.len;
    pd.tempo = 126.0;
    pd.has_tempo = true;
    pd.beatgrid = &beatgrid;
    pd.len_beatgrid = beatgrid.len;
    pd.cues = &cue;
    pd.len_cues = 1;
    var pcm = std.mem.zeroes(h.rl_pcm);
    pcm.layout = h.RL_PCM_MONO;
    pcm.samples = tone.ptr;
    pcm.len_samples = tone.len;

    var analysis: ?*h.rl_analysis = null;
    try ok(h.rl_analysis_build(&pd, &pcm, &analysis));
    return analysis.?;
}

/// Saves an export under `tmp` and returns its root: "Some track" at
/// `some_path`, analysed, in the playlist "Chill af" of the folder "Sets",
/// and an unanalysed "Other track".
fn makeExport(tmp: *testing.TmpDir, alloc: std.mem.Allocator) ![]u8 {
    const root = try tmpRoot(tmp, alloc);
    errdefer alloc.free(root);

    var options = std.mem.zeroes(h.rl_create_options);
    options.created_date = str("2026-11-29");
    var ex: ?*h.rl_export = null;
    try ok(h.rl_export_create(str(root), &options, &ex));
    defer h.rl_export_close(ex);

    const analysis = try buildAnalysis(alloc);
    defer h.rl_analysis_free(analysis);

    var input: h.rl_track_input = undefined;
    h.rl_track_input_init(&input);
    input.title = str("Some track");
    input.artist = str("Some artist");
    input.tempo = 126.0;
    input.file_path = str(some_path);
    input.analysis = analysis;
    var track: u32 = 0;
    var is_new = false;
    try ok(h.rl_export_add_track(ex, &input, &track, &is_new));
    try testing.expect(is_new);

    // The same path again is the same track.
    var again: u32 = 0;
    try ok(h.rl_export_add_track(ex, &input, &again, &is_new));
    try testing.expectEqual(track, again);
    try testing.expect(!is_new);

    h.rl_track_input_init(&input);
    input.title = str("Other track");
    input.file_path = str("/Contents/other.mp3");
    try ok(h.rl_export_add_track(ex, &input, null, null));

    var folder: u32 = 0;
    try ok(h.rl_export_create_playlist_folder(ex, str("Sets"), h.RL_PLAYLIST_ROOT, &folder));
    var playlist: u32 = 0;
    try ok(h.rl_export_create_playlist(ex, str("Chill af"), folder, &playlist));
    try ok(h.rl_export_add_track_to_playlist(ex, playlist, track));

    try ok(h.rl_export_save(ex));
    return root;
}

test "an export built through the C API reads back" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try makeExport(&tmp, alloc);
    defer alloc.free(root);

    var ex: ?*h.rl_export = null;
    try ok(h.rl_export_open(str(root), &ex));
    defer h.rl_export_close(ex);
    try testing.expectEqualStrings(root, text(h.rl_export_root(ex)));

    // The iterator sees both tracks.
    var iter: ?*h.rl_track_iter = null;
    try ok(h.rl_export_tracks(ex, &iter));
    var len_tracks: usize = 0;
    while (true) {
        var track: ?*const h.rl_track = null;
        try ok(h.rl_track_iter_next(iter, &track));
        const t = track orelse break;
        try testing.expect(t.title.len > 0);
        len_tracks += 1;
    }
    h.rl_track_iter_free(iter);
    try testing.expectEqual(2, len_tracks);

    // The three lookups agree, and each keeps its own result alive.
    var by_path: ?*const h.rl_track = null;
    try ok(h.rl_export_track_by_path(ex, str(some_path), &by_path));
    var by_title: ?*const h.rl_track = null;
    try ok(h.rl_export_track_by_title(ex, str("Other track"), &by_title));
    var by_id: ?*const h.rl_track = null;
    try ok(h.rl_export_track_by_id(ex, by_path.?.id, &by_id));
    try testing.expectEqualStrings("Some track", text(by_path.?.title));
    try testing.expectEqualStrings("Some artist", text(by_id.?.artist));
    try testing.expectEqualStrings("Other track", text(by_title.?.title));
    try testing.expectEqual(@as(f32, 126.0), by_path.?.tempo);
    try testing.expect(by_path.?.has_analysis);
    try testing.expect(!by_title.?.has_analysis);
    try testing.expect(by_path.?.publish_track_information);

    var missing: ?*const h.rl_track = null;
    try ok(h.rl_export_track_by_path(ex, str("/Contents/nothing.mp3"), &missing));
    try testing.expect(missing == null);

    // The playlist tree is flat, folders before what they hold.
    var nodes: [*c]const h.rl_playlist_node = null;
    var len_nodes: usize = 0;
    try ok(h.rl_export_playlists(ex, &nodes, &len_nodes));
    try testing.expectEqual(2, len_nodes);
    try testing.expectEqualStrings("Sets", text(nodes[0].name));
    try testing.expect(nodes[0].is_folder);
    try testing.expectEqual(0, nodes[0].depth);
    try testing.expectEqual(@as(u32, h.RL_PLAYLIST_ROOT), nodes[0].parent_id);
    try testing.expectEqualStrings("Chill af", text(nodes[1].name));
    try testing.expect(!nodes[1].is_folder);
    try testing.expectEqual(1, nodes[1].depth);
    try testing.expectEqual(nodes[0].id, nodes[1].parent_id);

    // Another read leaves the tree's memory alone.
    var ids: [*c]const u32 = null;
    var len_ids: usize = 0;
    try ok(h.rl_export_playlist_track_ids(ex, nodes[1].id, &ids, &len_ids));
    try testing.expectEqual(1, len_ids);
    try testing.expectEqual(by_path.?.id, ids[0]);
    try testing.expectEqualStrings("Chill af", text(nodes[1].name));

    try expectStatus(h.RL_NOT_A_PLAYLIST, h.rl_export_playlist_track_ids(ex, nodes[0].id, &ids, &len_ids));
    try testing.expect(ids == null and len_ids == 0);
}

test "the analysis of a track reads back" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try makeExport(&tmp, alloc);
    defer alloc.free(root);

    var ex: ?*h.rl_export = null;
    try ok(h.rl_export_open(str(root), &ex));
    defer h.rl_export_close(ex);

    var track: ?*const h.rl_track = null;
    try ok(h.rl_export_track_by_path(ex, str(some_path), &track));
    var analysis: ?*h.rl_analysis = null;
    try ok(h.rl_export_track_analysis(ex, track.?.id, &analysis));
    defer h.rl_analysis_free(analysis);
    try testing.expect(analysis != null);

    var beats: [*c]const h.rl_beat = null;
    var len_beats: usize = 0;
    try ok(h.rl_analysis_beats(analysis, &beats, &len_beats));
    try testing.expect(len_beats > 0);
    try testing.expectEqual(12_600, beats[0].tempo_centi_bpm);
    try testing.expectEqual(0, beats[0].time_ms);

    var cues: [*c]const h.rl_cue = null;
    var len_cues: usize = 0;
    try ok(h.rl_analysis_cues(analysis, &cues, &len_cues));
    try testing.expectEqual(1, len_cues);
    try testing.expectEqual(1, cues[0].hot_cue);
    try testing.expectEqual(1000, cues[0].time_ms);
    try testing.expect(!cues[0].is_loop);
    try testing.expectEqualStrings("Drop", text(cues[0].comment));
    try testing.expectEqual([3]u8{ 0x4D, 0x80, 0xFF }, [3]u8{ cues[0].r, cues[0].g, cues[0].b });

    // Four seconds at 150 columns a second, in every detail waveform.
    const details = [_]c_uint{
        h.RL_WAVEFORM_KIND_DETAIL_MONO,
        h.RL_WAVEFORM_KIND_COLOR_DETAIL,
        h.RL_WAVEFORM_KIND_BAND3_DETAIL,
    };
    for (details) |kind| {
        var columns: [*c]const u8 = null;
        var len_columns: usize = 0;
        try ok(h.rl_analysis_waveform(analysis, kind, &columns, &len_columns));
        try testing.expect(columns != null);
        try testing.expectEqual(600, len_columns);
    }
    try testing.expectEqual(1, h.rl_waveform_column_size(h.RL_WAVEFORM_KIND_DETAIL_MONO));
    try testing.expectEqual(2, h.rl_waveform_column_size(h.RL_WAVEFORM_KIND_COLOR_DETAIL));
    try testing.expectEqual(6, h.rl_waveform_column_size(h.RL_WAVEFORM_KIND_COLOR_PREVIEW));
    try testing.expectEqual(3, h.rl_waveform_column_size(h.RL_WAVEFORM_KIND_BAND3_DETAIL));

    var scales: [3]u16 = undefined;
    try testing.expect(h.rl_analysis_band3_scales(analysis, &scales));

    // The other track has no analysis: no error, no object.
    try ok(h.rl_export_track_by_title(ex, str("Other track"), &track));
    var none: ?*h.rl_analysis = null;
    try ok(h.rl_export_track_analysis(ex, track.?.id, &none));
    try testing.expect(none == null);
}

test "an analysis built from bands carries waveforms and no cues" {
    var bands: [300]h.rl_band = undefined;
    for (&bands, 0..) |*band, i| {
        band.* = .{ .low = @intCast(i % 256), .mid = 40, .high = 10, .peak = 0 };
    }
    var pd = std.mem.zeroes(h.rl_performance_data);
    pd.sample_rate = sample_rate;
    pd.sample_count = 2 * sample_rate;
    var analysis: ?*h.rl_analysis = null;
    try ok(h.rl_analysis_build_from_bands(&pd, &bands, bands.len, &analysis));
    defer h.rl_analysis_free(analysis);

    var columns: [*c]const u8 = null;
    var len_columns: usize = 0;
    try ok(h.rl_analysis_waveform(analysis, h.RL_WAVEFORM_KIND_BAND3_DETAIL, &columns, &len_columns));
    try testing.expectEqual(300, len_columns);

    var cues: [*c]const h.rl_cue = null;
    var len_cues: usize = 0;
    try ok(h.rl_analysis_cues(analysis, &cues, &len_cues));
    try testing.expectEqual(0, len_cues);
}

test "edits made through the C API land at save" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try makeExport(&tmp, alloc);
    defer alloc.free(root);

    var history: u32 = 0;
    var category: u32 = 0;
    {
        var ex: ?*h.rl_export = null;
        try ok(h.rl_export_open(str(root), &ex));
        defer h.rl_export_close(ex);

        var found: ?*const h.rl_track = null;
        try ok(h.rl_export_track_by_path(ex, str(some_path), &found));
        const some = found.?.id;
        try ok(h.rl_export_track_by_title(ex, str("Other track"), &found));
        const other = found.?.id;

        // Only the fields named in `set` change: `artist` is ignored.
        var patch = std.mem.zeroes(h.rl_track_patch);
        patch.set = h.RL_PATCH_TITLE | h.RL_PATCH_RATING | h.RL_PATCH_COLOR;
        patch.title = str("New title");
        patch.artist = str("Ignored");
        patch.rating = 4;
        patch.color = h.RL_COLOR_AQUA;
        try ok(h.rl_export_update_track(ex, some, &patch));

        var playlist: u32 = 0;
        try ok(h.rl_export_create_playlist(ex, str("Warm up"), h.RL_PLAYLIST_ROOT, &playlist));
        const order = [_]u32{ other, some, other };
        try ok(h.rl_export_set_playlist_tracks(ex, playlist, &order, order.len));
        try ok(h.rl_export_rename_playlist_node(ex, playlist, str("Warm-up")));
        try ok(h.rl_export_move_playlist_node(ex, playlist, h.RL_PLAYLIST_ROOT, 0));

        try ok(h.rl_export_create_history_session(ex, str("HISTORY 001"), &history));
        try ok(h.rl_export_add_track_to_history(ex, history, some));
        try ok(h.rl_export_add_track_to_history(ex, history, some));

        try ok(h.rl_export_get_or_create_tag_category(ex, str("Mood"), &category));
        var dark: u32 = 0;
        try ok(h.rl_export_get_or_create_tag(ex, category, str("Dark"), &dark));
        var deep: u32 = 0;
        try ok(h.rl_export_get_or_create_tag(ex, category, str("Deep"), &deep));
        const tags = [_]u32{ dark, deep };
        try ok(h.rl_export_add_tags_to_track(ex, some, &tags, tags.len));
        try ok(h.rl_export_remove_tags_from_track(ex, some, &dark, 1));
        try ok(h.rl_export_rename_tag(ex, dark, str("Darker")));

        // The same three calls take a category.
        try ok(h.rl_export_rename_tag(ex, category, str("Feel")));
        var energy: u32 = 0;
        try ok(h.rl_export_get_or_create_tag_category(ex, str("Energy"), &energy));
        try ok(h.rl_export_move_tag(ex, energy, 0));
        var gone: u32 = 0;
        try ok(h.rl_export_get_or_create_tag_category(ex, str("Gone"), &gone));
        try ok(h.rl_export_remove_tag(ex, gone));
        try expectStatus(h.RL_UNKNOWN_TAG, h.rl_export_remove_tag(ex, gone));

        try ok(h.rl_export_set_setting(ex, h.RL_SETTING_MY_QUANTIZE, h.RL_QUANTIZE_OFF));
        try ok(h.rl_export_set_setting(ex, h.RL_SETTING_DEV_WAVEFORM_COLOR, h.RL_WAVEFORM_COLOR_RGB));
        try expectStatus(h.RL_INVALID_ARGUMENT, h.rl_export_set_setting(ex, 0xFFFF, 0));

        try ok(h.rl_export_remove_track(ex, other, false));
        try expectStatus(h.RL_UNKNOWN_TRACK, h.rl_export_remove_track(ex, other, false));
        try testing.expectEqualStrings("UnknownTrack", std.mem.span(h.rl_last_error_message()));

        try ok(h.rl_export_save(ex));
    }

    var ex: ?*h.rl_export = null;
    try ok(h.rl_export_open(str(root), &ex));
    defer h.rl_export_close(ex);

    var track: ?*const h.rl_track = null;
    try ok(h.rl_export_track_by_path(ex, str(some_path), &track));
    try testing.expectEqualStrings("New title", text(track.?.title));
    try testing.expectEqualStrings("Some artist", text(track.?.artist));
    try testing.expectEqual(4, track.?.rating);
    try testing.expectEqual(h.RL_COLOR_AQUA, track.?.color);
    const some = track.?.id;

    try ok(h.rl_export_track_by_title(ex, str("Other track"), &track));
    try testing.expect(track == null);

    // "Warm-up" moved to the front; the removed track left it.
    var nodes: [*c]const h.rl_playlist_node = null;
    var len_nodes: usize = 0;
    try ok(h.rl_export_playlists(ex, &nodes, &len_nodes));
    try testing.expectEqual(3, len_nodes);
    try testing.expectEqualStrings("Warm-up", text(nodes[0].name));
    var ids: [*c]const u32 = null;
    var len_ids: usize = 0;
    try ok(h.rl_export_playlist_track_ids(ex, nodes[0].id, &ids, &len_ids));
    try testing.expectEqual(1, len_ids);
    try testing.expectEqual(some, ids[0]);

    var sessions: [*c]const h.rl_history_session = null;
    var len_sessions: usize = 0;
    try ok(h.rl_export_history_sessions(ex, &sessions, &len_sessions));
    try testing.expectEqual(1, len_sessions);
    try testing.expectEqualStrings("HISTORY 001", text(sessions[0].name));
    try testing.expectEqual(history, sessions[0].id);
    try ok(h.rl_export_history_track_ids(ex, history, &ids, &len_ids));
    try testing.expectEqual(2, len_ids);

    // The category moved first, then the renamed one and its two tags.
    var tags: [*c]const h.rl_tag = null;
    var len_tags: usize = 0;
    try ok(h.rl_export_tags(ex, &tags, &len_tags));
    try testing.expectEqual(4, len_tags);
    try testing.expect(tags[0].is_category);
    try testing.expectEqualStrings("Energy", text(tags[0].name));
    try testing.expect(tags[1].is_category);
    try testing.expectEqualStrings("Feel", text(tags[1].name));
    try testing.expectEqual(category, tags[1].id);
    try testing.expectEqualStrings("Darker", text(tags[2].name));
    try testing.expectEqualStrings("Deep", text(tags[3].name));
    try testing.expectEqual(category, tags[3].category_id);
    try ok(h.rl_export_track_tag_ids(ex, some, &ids, &len_ids));
    try testing.expectEqual(1, len_ids);
    try testing.expectEqual(tags[3].id, ids[0]);

    var value: u8 = 0;
    var present = false;
    try ok(h.rl_export_get_setting(ex, h.RL_SETTING_MY_QUANTIZE, &value, &present));
    try testing.expect(present);
    try testing.expectEqual(h.RL_QUANTIZE_OFF, value);
    try ok(h.rl_export_get_setting(ex, h.RL_SETTING_DEV_WAVEFORM_COLOR, &value, &present));
    try testing.expectEqual(h.RL_WAVEFORM_COLOR_RGB, value);
    // A setting nothing touched keeps Rekordbox's default.
    try ok(h.rl_export_get_setting(ex, h.RL_SETTING_MY_SYNC, &value, &present));
    try testing.expectEqual(h.RL_SYNC_OFF, value);
}

test "failures report a status and a message" {
    // A root that does not exist, or that is no export, is not an export.
    var ex: ?*h.rl_export = null;
    try expectStatus(h.RL_NOT_AN_EXPORT, h.rl_export_open(str(".zig-cache/tmp/no-such-directory"), &ex));
    try testing.expect(ex == null);
    try testing.expectEqualStrings("NotAnExport", std.mem.span(h.rl_last_error_message()));
    try expectStatus(h.RL_NOT_AN_EXPORT, h.rl_export_open(str("src"), &ex));

    // A root that is a file fails in the file system, which names the
    // cause. Windows reports the path under it as missing instead.
    if (builtin.os.tag != .windows) {
        try expectStatus(h.RL_IO, h.rl_export_open(str("build.zig"), &ex));
        try testing.expect(ex == null);
        try testing.expectEqualStrings("NotDir", std.mem.span(h.rl_last_error_message()));
    }

    try expectStatus(h.RL_INVALID_ARGUMENT, h.rl_export_open(str("src"), null));
    try expectStatus(h.RL_INVALID_ARGUMENT, h.rl_export_save(null));
    try testing.expectEqualStrings(
        "InvalidArgument: export is NULL",
        std.mem.span(h.rl_last_error_message()),
    );
    try testing.expectEqualStrings("not_a_folder", std.mem.span(h.rl_status_name(h.RL_NOT_A_FOLDER)));

    // The frees take NULL.
    h.rl_export_close(null);
    h.rl_track_iter_free(null);
    h.rl_analysis_free(null);
}

test "a real export reads through the C API" {
    var ex: ?*h.rl_export = null;
    try ok(h.rl_export_open(str("testdata/complete_export/demo_tracks"), &ex));
    defer h.rl_export_close(ex);

    var iter: ?*h.rl_track_iter = null;
    try ok(h.rl_export_tracks(ex, &iter));
    defer h.rl_track_iter_free(iter);
    var len_analysed: usize = 0;
    while (true) {
        var track: ?*const h.rl_track = null;
        try ok(h.rl_track_iter_next(iter, &track));
        const t = track orelse break;
        if (!t.has_analysis) continue;
        var analysis: ?*h.rl_analysis = null;
        try ok(h.rl_export_track_analysis(ex, t.id, &analysis));
        defer h.rl_analysis_free(analysis);
        if (analysis == null) continue;
        var beats: [*c]const h.rl_beat = null;
        var len_beats: usize = 0;
        try ok(h.rl_analysis_beats(analysis, &beats, &len_beats));
        try testing.expect(len_beats > 0);
        len_analysed += 1;
    }
    try testing.expect(len_analysed > 0);
}

test "an artwork id names its four files" {
    var spec: h.rl_artwork_spec = undefined;
    try ok(h.rl_artwork_spec_for(21, &spec));
    try testing.expectEqualStrings("/PIONEER/Artwork/00002/a21.jpg", std.mem.sliceTo(&spec.thumbnail_path, 0));
    try testing.expectEqualStrings("/PIONEER/Artwork/00002/a21_m.jpg", std.mem.sliceTo(&spec.medium_path, 0));
    try testing.expectEqualStrings("/PIONEER/Artwork/00002/b21.jpg", std.mem.sliceTo(&spec.ol_thumbnail_path, 0));
    try testing.expectEqualStrings("/PIONEER/Artwork/00002/b21_m.jpg", std.mem.sliceTo(&spec.ol_medium_path, 0));
    try testing.expectEqual(80, spec.thumbnail_width);
    try testing.expectEqual(240, spec.medium_height);
}

test "an analysis is built with its beat grid analysed from the audio" {
    const alloc = testing.allocator;

    // Six seconds of 150 BPM clicks: a decaying square burst every 17640
    // frames, the track `beatgrid/kick150.grid` was analysed from.
    const clicks = try alloc.alloc(f32, 6 * 44_100);
    defer alloc.free(clicks);
    @memset(clicks, 0);
    var at: usize = 6_000;
    while (at < clicks.len) : (at += 17_640) {
        for (0..@min(4_410, clicks.len - at)) |j| {
            const level: i32 = @divTrunc(24_000 * @as(i32, @intCast(4_410 - j)), 4_410);
            clicks[at + j] = @as(f32, @floatFromInt(if ((j / 368) % 2 == 0) level else -level)) / 32768.0;
        }
    }

    var pd = std.mem.zeroes(h.rl_performance_data);
    pd.sample_rate = 44_100;
    pd.sample_count = clicks.len;
    var pcm = std.mem.zeroes(h.rl_pcm);
    pcm.layout = h.RL_PCM_MONO;
    pcm.samples = clicks.ptr;
    pcm.len_samples = clicks.len;

    var tempo: f64 = -1;
    var analysis: ?*h.rl_analysis = null;
    try ok(h.rl_analysis_build_with_beatgrid(&pd, &pcm, h.RL_TEMPO_RANGE_70_180, &tempo, &analysis));
    defer h.rl_analysis_free(analysis);
    try testing.expectEqual(@as(f64, 149.31), tempo);

    var beats: [*c]const h.rl_beat = null;
    var len: usize = 0;
    try ok(h.rl_analysis_beats(analysis, &beats, &len));
    try testing.expectEqual(@as(usize, 15), len);
    try testing.expectEqual(@as(u32, 139), beats[0].time_ms);
    try testing.expectEqual(@as(u32, 5765), beats[14].time_ms);

    // The waveforms come from the same audio.
    var columns: [*c]const u8 = null;
    var len_columns: usize = 0;
    try ok(h.rl_analysis_waveform(analysis, h.RL_WAVEFORM_KIND_PREVIEW_MONO, &columns, &len_columns));
    try testing.expectEqual(@as(usize, 400), len_columns);

    // Halved into a range it lies above; no tempo wanted back.
    var halved: ?*h.rl_analysis = null;
    try ok(h.rl_analysis_build_with_beatgrid(&pd, &pcm, h.RL_TEMPO_RANGE_48_95, null, &halved));
    defer h.rl_analysis_free(halved);
    try ok(h.rl_analysis_beats(halved, &beats, &len));
    try testing.expectEqual(@as(usize, 8), len);

    // Silence has no grid.
    @memset(clicks, 0);
    var silent: ?*h.rl_analysis = null;
    try ok(h.rl_analysis_build_with_beatgrid(&pd, &pcm, h.RL_TEMPO_RANGE_70_180, &tempo, &silent));
    defer h.rl_analysis_free(silent);
    try testing.expectEqual(@as(f64, 0), tempo);
    try ok(h.rl_analysis_beats(silent, &beats, &len));
    try testing.expectEqual(@as(usize, 0), len);

    try testing.expectEqual(@as(c_uint, h.RL_INVALID_ARGUMENT), h.rl_analysis_build_with_beatgrid(&pd, null, h.RL_TEMPO_RANGE_70_180, null, &silent));
    try testing.expectEqual(@as(c_uint, h.RL_INVALID_ARGUMENT), h.rl_analysis_build_with_beatgrid(&pd, &pcm, 0, null, &silent));
}
