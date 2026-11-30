// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

const std = @import("std");
const builtin = @import("builtin");
const anlz = @import("rekordlib").anlz;
const device_export = @import("rekordlib").device_export;
const onelibrary = @import("rekordlib").onelibrary;
const pdb = @import("rekordlib").pdb;
const setting = @import("rekordlib").setting;
const testutil = @import("util.zig");

const testing = std.testing;

// The two tracks of the `with_anlz` export: the audio `file_path` values
// stored in `export.pdb`, each with the analysis directory Rekordbox
// actually created under `PIONEER/USBANLZ`.
const with_anlz_tracks = [_]struct {
    audio_path: []const u8,
    anlz_dir: []const u8,
    analyze_path: []const u8,
}{
    .{
        .audio_path = "/Contents/Reboot/www.electronicfresh.com/01. Reboot - Bako (Original Mix).mp3",
        .anlz_dir = "PIONEER/USBANLZ/P01F/00004BC5",
        .analyze_path = "/PIONEER/USBANLZ/P01F/00004BC5/ANLZ0000.DAT",
    },
    .{
        .audio_path = "/Contents/Reboot/www.electronicfresh.com/03. Reboot - Assign The Source (Remaster).mp3",
        .anlz_dir = "PIONEER/USBANLZ/P002/0000D534",
        .analyze_path = "/PIONEER/USBANLZ/P002/0000D534/ANLZ0000.DAT",
    },
};

// Checks `pathHash` against an expected `P{XXX}` folder and `{HHHHHHHH}`
// leaf, formatted the way the on-disk directory names are.
fn expectPathHash(audio_path: []const u8, want_folder: []const u8, want_leaf: []const u8) !void {
    const h = try device_export.pathHash(audio_path);
    const folder = try std.fmt.allocPrint(testing.allocator, "P{X:0>3}", .{h.p_value});
    defer testing.allocator.free(folder);
    const leaf = try std.fmt.allocPrint(testing.allocator, "{X:0>8}", .{h.hash});
    defer testing.allocator.free(leaf);
    try testing.expectEqualStrings(want_folder, folder);
    try testing.expectEqualStrings(want_leaf, leaf);
}

// Real rekordbox exports store both the audio `file_path` and the resulting
// `analyze_path`. Pioneer hardware recomputes the latter from the former,
// so `pathHash` must reproduce it exactly. Each case is
// `(file_path, P-folder, hash-leaf)`.
test "path hash matches real rekordbox exports" {
    const cases = [_]struct { audio_path: []const u8, folder: []const u8, leaf: []const u8 }{
        .{
            .audio_path = "/Contents/Loopmasters/UnknownAlbum/Demo Track 1.mp3",
            .folder = "P016",
            .leaf = "0000875E",
        },
        .{
            .audio_path = "/Contents/UnknownArtist/UnknownAlbum/NOISE.wav",
            .folder = "P019",
            .leaf = "00020AA9",
        },
        .{
            .audio_path = "/Contents/UnknownArtist/UnknownAlbum/SINEWAVE.wav",
            .folder = "P043",
            .leaf = "00011517",
        },
        .{
            .audio_path = "/Contents/UnknownArtist/UnknownAlbum/SIREN.wav",
            .folder = "P017",
            .leaf = "00009B77",
        },
        .{
            .audio_path = "/Contents/UnknownArtist/UnknownAlbum/HORN.wav",
            .folder = "P021",
            .leaf = "00006D2B",
        },
    };
    for (cases) |case| try expectPathHash(case.audio_path, case.folder, case.leaf);
}

test "path hash matches the with_anlz analysis directories" {
    for (with_anlz_tracks) |track| {
        const h = try device_export.pathHash(track.audio_path);
        const dir = try std.fmt.allocPrint(testing.allocator, "PIONEER/USBANLZ/P{X:0>3}/{X:0>8}", .{ h.p_value, h.hash });
        defer testing.allocator.free(dir);
        try testing.expectEqualStrings(track.anlz_dir, dir);
    }
}

test "anlz device path matches the stored analyze_path" {
    for (with_anlz_tracks) |track| {
        const path = try device_export.anlzDevicePath(testing.allocator, track.audio_path);
        defer testing.allocator.free(path);
        try testing.expectEqualStrings(track.analyze_path, path);
    }
}

/// Compares a host path [Layout](#rekordlib.device_export.Layout) built
/// against `want`, written with `/`: the layout joins with the platform's
/// separator.
fn expectHostPath(want: []const u8, got: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const portable = buf[0..got.len];
    _ = std.mem.replace(u8, got, std.fs.path.sep_str, "/", portable);
    try testing.expectEqualStrings(want, portable);
}

test "layout paths match the with_anlz export" {
    const alloc = testing.allocator;
    const io = testing.io;
    const dir = std.Io.Dir.cwd();
    const layout = device_export.Layout{ .root = "testdata/complete_export/with_anlz" };

    // Every derived host path must exist in the fixture, exactly where the
    // fixture has it.
    const path = try layout.exportPdb(alloc);
    defer alloc.free(path);
    try expectHostPath("testdata/complete_export/with_anlz/PIONEER/rekordbox/export.pdb", path);
    _ = try dir.statFile(io, path, .{});

    const ext_path = try layout.exportExtPdb(alloc);
    defer alloc.free(ext_path);
    try expectHostPath("testdata/complete_export/with_anlz/PIONEER/rekordbox/exportExt.pdb", ext_path);
    _ = try dir.statFile(io, ext_path, .{});

    for (device_export.dat_files) |dat| {
        const dat_path = try layout.datPath(alloc, dat.name);
        defer alloc.free(dat_path);
        _ = try dir.statFile(io, dat_path, .{});
    }

    // The fixture carries all three ANLZ files for both tracks.
    for (with_anlz_tracks) |track| {
        const dat = try layout.anlzDatFile(alloc, track.audio_path);
        defer alloc.free(dat);
        const want_dat = try std.fmt.allocPrint(alloc, "testdata/complete_export/with_anlz/{s}/ANLZ0000.DAT", .{track.anlz_dir});
        defer alloc.free(want_dat);
        try expectHostPath(want_dat, dat);
        _ = try dir.statFile(io, dat, .{});

        const ext = try layout.anlzExtFile(alloc, track.audio_path);
        defer alloc.free(ext);
        _ = try dir.statFile(io, ext, .{});

        const two_ex = try layout.anlz2exFile(alloc, track.audio_path);
        defer alloc.free(two_ex);
        _ = try dir.statFile(io, two_ex, .{});
    }

    // `Contents` is absent from the fixture (no audio files), so only the
    // derivation is pinned here.
    const contents = try layout.contentsDir(alloc);
    defer alloc.free(contents);
    try expectHostPath("testdata/complete_export/with_anlz/Contents", contents);
}

test "dat files are in the order rekordbox writes them" {
    try testing.expectEqualSlices(
        device_export.DatFile,
        &.{
            .{ .name = "DEVSETTING.DAT", .kind = .dev_setting },
            .{ .name = "DJMMYSETTING.DAT", .kind = .djm_my_setting },
            .{ .name = "MYSETTING.DAT", .kind = .my_setting },
            .{ .name = "MYSETTING2.DAT", .kind = .my_setting2 },
        },
        &device_export.dat_files,
    );
}

test "artwork spec pins shard folders, file names, and resolutions" {
    const alloc = testing.allocator;

    // The with_anlz export stores id 1 and 2 under shard folder 00001; the
    // Artwork rows carry the thumbnail paths.
    var spec = try device_export.artworkSpec(alloc, 1);
    defer spec.deinit(alloc);
    try testing.expectEqualStrings("/PIONEER/Artwork/00001/a1.jpg", spec.thumbnail_path);
    try testing.expectEqualStrings("/PIONEER/Artwork/00001/a1_m.jpg", spec.medium_path);

    // Shard folders: id/20 + 1, five digits.
    const shard_bounds = [_]struct { id: u32, folder: []const u8 }{
        .{ .id = 0, .folder = "00001" },
        .{ .id = 19, .folder = "00001" },
        .{ .id = 20, .folder = "00002" },
        .{ .id = 39, .folder = "00002" },
    };
    for (shard_bounds) |case| {
        const folder = try device_export.artworkFolder(alloc, case.id);
        defer alloc.free(folder);
        try testing.expectEqualStrings(case.folder, folder);
    }

    var spec2 = try device_export.artworkSpec(alloc, 20);
    defer spec2.deinit(alloc);
    try testing.expectEqualStrings("/PIONEER/Artwork/00002/a20.jpg", spec2.thumbnail_path);
    try testing.expectEqualStrings("/PIONEER/Artwork/00002/a20_m.jpg", spec2.medium_path);

    try testing.expectEqual(device_export.ArtworkCodec.jpeg, spec.codec);
    try testing.expectEqual(@as(u16, 80), spec.thumbnail_resolution.width);
    try testing.expectEqual(@as(u16, 80), spec.thumbnail_resolution.height);
    try testing.expectEqual(@as(u16, 240), spec.medium_resolution.width);
    try testing.expectEqual(@as(u16, 240), spec.medium_resolution.height);
}

test "artwork spec carries the OneLibrary b-variant" {
    const alloc = testing.allocator;
    const io = testing.io;

    // Rekordbox writes both the a* and b* sets; the with_anlz export
    // carries all four files for artwork ids 1 and 2 under shard 00001.
    var spec = try device_export.artworkSpec(alloc, 1);
    defer spec.deinit(alloc);
    try testing.expectEqualStrings("/PIONEER/Artwork/00001/b1.jpg", spec.ol_thumbnail_path);
    try testing.expectEqualStrings("/PIONEER/Artwork/00001/b1_m.jpg", spec.ol_medium_path);

    const files = [_][]const u8{
        spec.thumbnail_path,
        spec.medium_path,
        spec.ol_thumbnail_path,
        spec.ol_medium_path,
    };
    for (files) |file| {
        const host = try std.fmt.allocPrint(
            alloc,
            "testdata/complete_export/with_anlz{s}",
            .{file},
        );
        defer alloc.free(host);
        _ = try std.Io.Dir.cwd().statFile(io, host, .{});
    }

    var spec2 = try device_export.artworkSpec(alloc, 20);
    defer spec2.deinit(alloc);
    try testing.expectEqualStrings("/PIONEER/Artwork/00002/b20.jpg", spec2.ol_thumbnail_path);
    try testing.expectEqualStrings("/PIONEER/Artwork/00002/b20_m.jpg", spec2.ol_medium_path);
}

test "layout derives the exportLibrary.db path" {
    const alloc = testing.allocator;
    const io = testing.io;

    const layout = device_export.Layout{ .root = "testdata/complete_export/with_anlz" };
    const path = try layout.exportLibraryDb(alloc);
    defer alloc.free(path);
    try expectHostPath(
        "testdata/complete_export/with_anlz/PIONEER/rekordbox/exportLibrary.db",
        path,
    );
    // Newer exports carry the OneLibrary db; the two older fixtures don't.
    _ = try std.Io.Dir.cwd().statFile(io, path, .{});
    for ([_][]const u8{ "empty", "demo_tracks" }) |name| {
        const other = try std.fmt.allocPrint(
            alloc,
            "testdata/complete_export/{s}/PIONEER/rekordbox/exportLibrary.db",
            .{name},
        );
        defer alloc.free(other);
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, other, .{}));
    }
}

// --- device reader -----------------------------------------------------------------

/// Fixture roots under `testdata`, with hand-checked track counts (the
/// pdb's own rows) and playlist trees.
const fixtures = [_]struct {
    name: []const u8,
    tracks: usize,
    playlists: []const PlaylistExpectation,
}{
    .{ .name = "empty", .tracks = 0, .playlists = &.{} },
    .{ .name = "demo_tracks", .tracks = 2, .playlists = &.{} },
    .{
        .name = "with_anlz",
        .tracks = 2,
        .playlists = &.{.{ .id = .fromInt(1), .name = "aaaaa" }},
    },
};

/// One expected top-level playlist leaf.
const PlaylistExpectation = struct {
    id: device_export.PlaylistNodeId,
    name: []const u8,
};

test "reader loads all four settings of every fixture" {
    const alloc = testing.allocator;
    const io = testing.io;
    for (fixtures) |fixture| {
        const path = try std.fmt.allocPrint(alloc, "testdata/complete_export/{s}", .{fixture.name});
        defer alloc.free(path);
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), path);
        defer ex.deinit();
        const settings = try ex.settings();
        try testing.expect(settings.dev_setting != null);
        try testing.expect(settings.djm_my_setting != null);
        try testing.expect(settings.my_setting != null);
        try testing.expect(settings.my_setting2 != null);
    }
}

test "settings loading tolerates missing and invalid files" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    // One intact settings file, one corrupted, two absent.
    const good = try testutil.readFixture(
        alloc,
        "complete_export/with_anlz/PIONEER/MYSETTING.DAT",
        .limited(1 << 16),
    );
    defer alloc.free(good);
    try tmp.dir.createDirPath(io, "PIONEER");
    try tmp.dir.writeFile(io, .{ .sub_path = "PIONEER/MYSETTING.DAT", .data = good });
    try tmp.dir.writeFile(io, .{ .sub_path = "PIONEER/DJMMYSETTING.DAT", .data = "garbage" });

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex.deinit();
    const settings = try ex.settings();
    try testing.expect(settings.my_setting != null);
    try testing.expect(settings.djm_my_setting == null);
    try testing.expect(settings.dev_setting == null);
    try testing.expect(settings.my_setting2 == null);

    // A root without any export content at all fails classification.
    try testing.expectError(
        error.NotAnExport,
        device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), ".zig-cache/definitely-not-here"),
    );
}

test "settings propagates a file that is not absence-shaped" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    // A DEVSETTING.DAT over the read cap is present but unexaminable;
    // it must surface, not silently read as a null field.
    try tmp.dir.createDirPath(io, "PIONEER");
    const big = try alloc.alloc(u8, (1 << 16) + 1);
    defer alloc.free(big);
    @memset(big, 0);
    try tmp.dir.writeFile(io, .{ .sub_path = "PIONEER/DEVSETTING.DAT", .data = big });

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex.deinit();
    try testing.expectError(error.StreamTooLong, ex.settings());
}

test "updateSettings lands exactly the patched files at save" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);

    // A settings-only root: PIONEER, one intact settings file, no
    // database at all — save must still land the patch.
    const good = try testutil.readFixture(
        alloc,
        "complete_export/with_anlz/PIONEER/MYSETTING.DAT",
        .limited(1 << 16),
    );
    defer alloc.free(good);
    try tmp.dir.createDirPath(io, "PIONEER");
    try tmp.dir.writeFile(io, .{ .sub_path = "PIONEER/MYSETTING.DAT", .data = good });

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    var my_setting = (try ex.settings()).my_setting.?;
    my_setting.quantize = .off;
    try ex.updateSettings(.{ .my_setting = device_export.wholeSetting(my_setting) });
    try ex.save();

    // The patched file changed; the unpatched absences stayed absent.
    var reopened = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer reopened.deinit();
    const reread = try reopened.settings();
    try testing.expect(reread.my_setting.?.quantize == .off);
    try testing.expect(reread.dev_setting == null);
    try testing.expect(reread.djm_my_setting == null);
    try testing.expect(reread.my_setting2 == null);
}

test "updateSettings patches fields without resetting the file" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);

    // Same settings-only root shape: one intact MYSETTING.DAT, nothing
    // else. The field patch must overlay onto what the file carries, not
    // replace it with defaults.
    const good = try testutil.readFixture(
        alloc,
        "complete_export/with_anlz/PIONEER/MYSETTING.DAT",
        .limited(1 << 16),
    );
    defer alloc.free(good);
    try tmp.dir.createDirPath(io, "PIONEER");
    try tmp.dir.writeFile(io, .{ .sub_path = "PIONEER/MYSETTING.DAT", .data = good });

    // What the disk carries, read through an independent handle.
    var probe = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer probe.deinit();
    const orig = (try probe.settings()).my_setting.?;

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    try ex.updateSettings(.{ .my_setting = .{ .quantize = .off } });
    // The queued patch reads back before it lands.
    try testing.expect((try ex.settings()).my_setting.?.quantize == .off);
    try ex.save();

    var reopened = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer reopened.deinit();
    const reread = try reopened.settings();
    try testing.expect(reread.my_setting.?.quantize == .off);
    // Everything the patch left null kept the file's value, not the
    // payload default.
    try testing.expect(reread.my_setting.?.jog_mode == orig.jog_mode);
    try testing.expect(reread.my_setting.?.language == orig.language);
    try testing.expectEqualSlices(u8, &orig.unknown1, &reread.my_setting.?.unknown1);
}

test "successive updateSettings patches to one file overlay" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), root, .{});
    defer ex.deinit();
    try ex.updateSettings(.{ .my_setting = .{ .quantize = .off } });
    try ex.updateSettings(.{ .my_setting = .{ .jog_mode = .cdj } });
    try ex.save();

    var reopened = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer reopened.deinit();
    const settings = try reopened.settings();
    // The second patch applied on top of the first, not over it.
    try testing.expect(settings.my_setting.?.quantize == .off);
    try testing.expect(settings.my_setting.?.jog_mode == .cdj);
}

test "updateSettings patches a missing file onto its default" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try tmp.dir.createDirPath(io, "PIONEER");

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    // No settings round-trip needed on a file the export does not
    // carry — the patch seeds from the default.
    try ex.updateSettings(.{ .my_setting = .{ .quantize = .off } });
    try ex.save();

    var reopened = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer reopened.deinit();
    const settings = try reopened.settings();
    try testing.expect(settings.my_setting.?.quantize == .off);
    try testing.expect(settings.my_setting.?.jog_mode == .vinyl);
    try testing.expect(settings.dev_setting == null);
}

test "updateSettings overrides a created export's default" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), root, .{});
    defer ex.deinit();
    try ex.updateSettings(.{ .my_setting = .{ .quantize = .off } });
    try ex.save();

    var reopened = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer reopened.deinit();
    const settings = try reopened.settings();
    // All four defaults landed; the patch won where it named a file.
    try testing.expect(settings.dev_setting != null);
    try testing.expect(settings.djm_my_setting != null);
    try testing.expect(settings.my_setting.?.quantize == .off);
    try testing.expect(settings.my_setting2 != null);
}

test "reader opens each fixture pdb and counts its tracks" {
    const alloc = testing.allocator;
    const io = testing.io;
    for (fixtures) |fixture| {
        const path = try std.fmt.allocPrint(alloc, "testdata/complete_export/{s}", .{fixture.name});
        defer alloc.free(path);

        var db = try parseExportPdb(alloc, io, path);
        defer db.deinit();

        var tracks: usize = 0;
        var it = try db.rowsOf(pdb.Track);
        while (try it.next()) |_| tracks += 1;
        try testing.expectEqual(fixture.tracks, tracks);
    }
}

test "playlist trees match the fixtures" {
    const alloc = testing.allocator;
    const io = testing.io;
    for (fixtures) |fixture| {
        const path = try std.fmt.allocPrint(alloc, "testdata/complete_export/{s}", .{fixture.name});
        defer alloc.free(path);
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), path);
        defer ex.deinit();

        var playlists = try ex.playlists();
        defer playlists.deinit();
        try testing.expectEqual(fixture.playlists.len, playlists.roots.len);
        for (fixture.playlists, playlists.roots) |want, *node| switch (node.*) {
            .playlist => |playlist| {
                try testing.expectEqual(want.id, playlist.id);
                try testing.expectEqualStrings(want.name, playlist.name);
            },
            .folder => try testing.expect(false),
        };
    }
}

// --- OneLibrary reader hook -------------------------------------------------------

test "OL reader hook loads with_anlz and joins tracks by path" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), "testdata/complete_export/with_anlz");
    defer ex.deinit();

    const lib = (try ex.oneLibrary()).?;
    // The join: each pdb track's file_path names its OL content row,
    // carrying the fields the pdb lacks.
    const bako = lib.contentByPath(
        "/Contents/Reboot/www.electronicfresh.com/01. Reboot - Bako (Original Mix).mp3",
    ).?;
    try testing.expectEqual(@as(i64, 2), bako.content_id);
    try testing.expectEqualStrings("Bako (Original Mix)", bako.title.?);
    try testing.expectEqual(@as(i64, 16), bako.bitDepth.?);
    try testing.expectEqual(@as(i64, 44100), bako.samplingRate.?);
    try testing.expectEqual(@as(i64, 0), bako.djPlayCount.?);
    try testing.expect(lib.hot_cue_bank_lists.len == 0);

    // Cached: the second call returns the same models without re-reading.
    try testing.expectEqual(lib, (try ex.oneLibrary()).?);
}

test "OL reader hook is null without an exportLibrary.db" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), "testdata/complete_export/demo_tracks");
    defer ex.deinit();
    try testing.expect((try ex.oneLibrary()) == null);
    // The absent verdict is cached too.
    try testing.expect((try ex.oneLibrary()) == null);
}

test "reading the OL db works on a write-protected export and writes nothing" {
    if (onelibrary.mode == .off) return;
    if (builtin.os.tag == .windows) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try copyFixtureFile(&tmp, io, alloc, "with_anlz", "PIONEER/rekordbox/export.pdb");
    try copyFixtureOlDb(&tmp, io, alloc);
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var db_dir = try tmp.dir.openDir(io, "PIONEER/rekordbox", .{ .iterate = true });
    defer db_dir.close(io);
    const before = try db_dir.stat(io);
    try db_dir.setPermissions(io, .fromMode(0o555));
    defer db_dir.setPermissions(io, .fromMode(0o755)) catch {};

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex.deinit();
    try testing.expectEqual(@as(usize, 2), (try ex.oneLibrary()).?.contents.len);
    var it = try ex.tracks();
    defer it.deinit();
    try testing.expect((try it.next()) != null);
    // The mutation path loads the same db before anything is saved.
    var rec = (try ex.trackByTitle("Bako (Original Mix)")).?;
    defer rec.deinit();
    try ex.updateTrack(rec.view.id, .{ .title = "Bako" });

    // Sidecars created and removed again would still move the mtime.
    try testing.expectEqual(before.mtime, (try db_dir.stat(io)).mtime);
}

test "reading the OL db recovers a non-empty WAL left beside it" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try copyFixtureFile(&tmp, io, alloc, "with_anlz", "PIONEER/rekordbox/export.pdb");
    try copyFixtureOlDb(&tmp, io, alloc);
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);
    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);

    // A writer that has committed but not checkpointed: the change
    // lives only in the WAL.
    var writer = try onelibrary.Db.open(io, db_path);
    defer writer.close();
    try writer.exec("UPDATE content SET title = 'from the wal' WHERE content_id = 2;");
    try testing.expect((try tmp.dir.statFile(io, "PIONEER/rekordbox/exportLibrary.db-wal", .{})).size != 0);

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex.deinit();
    const lib = (try ex.oneLibrary()).?;
    try testing.expectEqualStrings("from the wal", lib.byId(onelibrary.Content, 2).?.title.?);
}

test "lastSqliteError says why an OL read failed" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try copyFixtureFile(&tmp, io, alloc, "with_anlz", "PIONEER/rekordbox/export.pdb");
    const junk: [8192]u8 = @splat('x');
    try tmp.dir.writeFile(io, .{ .sub_path = "PIONEER/rekordbox/exportLibrary.db", .data = &junk });
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex.deinit();
    try testing.expect(ex.lastSqliteError() == null);
    try testing.expectError(error.Sqlite, ex.oneLibrary());
    try testing.expect(std.mem.indexOf(u8, ex.lastSqliteError().?, "not a database") != null);

    // A read that succeeds starts it over.
    try copyFixtureOlDb(&tmp, io, alloc);
    _ = (try ex.oneLibrary()).?;
    try testing.expect(ex.lastSqliteError() == null);
}

test "lastSqliteError covers a failure partway through an OL read" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try copyFixtureFile(&tmp, io, alloc, "with_anlz", "PIONEER/rekordbox/export.pdb");
    // The first pages are intact, so the open and the schema read
    // succeed; a table's rows further in do not decrypt.
    const image = try testutil.readFixture(
        alloc,
        "complete_export/with_anlz/PIONEER/rekordbox/exportLibrary.db",
        .limited(1 << 22),
    );
    defer alloc.free(image);
    @memset(image[image.len / 2 ..], 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = "PIONEER/rekordbox/exportLibrary.db", .data = image });
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex.deinit();
    try testing.expectError(error.Sqlite, ex.oneLibrary());
    try testing.expect(ex.lastSqliteError() != null);
}

test "lastSqliteError says why an OL write failed" {
    if (onelibrary.mode == .off) return;
    if (builtin.os.tag == .windows) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try copyFixtureFile(&tmp, io, alloc, "with_anlz", "PIONEER/rekordbox/export.pdb");
    try copyFixtureOlDb(&tmp, io, alloc);
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex.deinit();
    _ = try ex.addTrack(.{ .title = "new", .file_path = "/Contents/new.mp3" });

    // The directory stays writable, so only the db itself refuses.
    var db_file = try tmp.dir.openFile(io, "PIONEER/rekordbox/exportLibrary.db", .{});
    defer db_file.close(io);
    try db_file.setPermissions(io, .fromMode(0o444));
    defer db_file.setPermissions(io, .fromMode(0o644)) catch {};

    try testing.expectError(error.Sqlite, ex.save());
    try testing.expect(std.mem.indexOf(u8, ex.lastSqliteError().?, "readonly") != null);
}

// --- OneLibrary writer mirror --------------------------------------------------------

/// Copies one file of a fixture export into the same place under a
/// temp-dir export root.
fn copyFixtureFile(
    tmp: *testing.TmpDir,
    io: std.Io,
    alloc: std.mem.Allocator,
    fixture: []const u8,
    sub_path: []const u8,
) !void {
    const src = try std.fmt.allocPrint(
        alloc,
        "complete_export/{s}/{s}",
        .{ fixture, sub_path },
    );
    defer alloc.free(src);
    const image = try testutil.readFixture(alloc, src, .limited(1 << 22));
    defer alloc.free(image);
    try tmp.dir.createDirPath(io, std.fs.path.dirname(sub_path) orelse ".");
    try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = image });
}

/// Copies a fixture's `exportLibrary.db` into a temp-dir export root.
fn copyFixtureOlDb(
    tmp: *testing.TmpDir,
    io: std.Io,
    alloc: std.mem.Allocator,
) !void {
    try copyFixtureFile(
        tmp,
        io,
        alloc,
        "with_anlz",
        "PIONEER/rekordbox/exportLibrary.db",
    );
}

/// The absolute, NUL-terminated path of the temp dir's OL db.
fn tmpOlDbPath(tmp: *testing.TmpDir, alloc: std.mem.Allocator) ![:0]u8 {
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);
    return std.fmt.allocPrintSentinel(
        alloc,
        "{s}/PIONEER/rekordbox/exportLibrary.db",
        .{tmp_path},
        0,
    );
}

test "create saves an OL db with defaults and zero contents" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    try ex.save();

    // The db is keyed (salt, not the SQLite magic) and leaves no sidecars.
    const raw = try tmp.dir.readFileAlloc(
        io,
        "PIONEER/rekordbox/exportLibrary.db",
        alloc,
        .limited(1 << 20),
    );
    defer alloc.free(raw);
    try testing.expect(!std.mem.eql(u8, raw[0..16], "SQLite format 3\x00"));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "PIONEER/rekordbox/exportLibrary.db-wal", .{}));

    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();

    // The same seeded shape as a fresh rb export, and nothing else.
    try testing.expectEqual(@as(usize, 8), lib.colors.len);
    try testing.expectEqual(@as(usize, 27), lib.menu_items.len);
    try testing.expectEqual(@as(usize, 22), lib.categories.len);
    try testing.expectEqual(@as(usize, 17), lib.sorts.len);
    try testing.expectEqual(@as(usize, 0), lib.contents.len);
    try testing.expectEqual(@as(usize, 0), lib.artists.len);
    try testing.expectEqual(@as(usize, 0), lib.my_tags.len);
    try testing.expectEqualStrings("10000", lib.property.?.dbVersion.?);
    try testing.expectEqual(@as(i64, 0), lib.property.?.numberOfContents.?);
    // The library reads no clock; without a CreateOptions date it is empty.
    try testing.expectEqualStrings("", lib.property.?.createdDate.?);

    var check = try db.prepare("PRAGMA integrity_check;");
    defer check.finalize();
    try testing.expectEqual(.row, try check.step());
    try testing.expectEqualStrings("ok", check.readText(0));

    // A second save with nothing pending does not rewrite the db.
    try ex.save();
    const again = try tmp.dir.readFileAlloc(
        io,
        "PIONEER/rekordbox/exportLibrary.db",
        alloc,
        .limited(1 << 20),
    );
    defer alloc.free(again);
    try testing.expectEqualSlices(u8, raw, again);
}

test "create stamps the given createdDate into the OL db" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    {
        // The date is copied: the caller's buffer may go away before save.
        const date = try alloc.dupe(u8, "2026-07-16");
        var ex = blk: {
            defer alloc.free(date);
            break :blk try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{ .created_date = date });
        };
        defer ex.deinit();
        try ex.save();
    }

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex.deinit();
    const lib = (try ex.oneLibrary()).?;
    try testing.expectEqualStrings("2026-07-16", lib.property.?.createdDate.?);
}

test "off builds write no exportLibrary.db" {
    if (onelibrary.mode != .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    _ = try ex.addTrack(.{ .title = "song", .file_path = "/Contents/song.mp3" });
    try ex.save();

    try testing.expectError(
        error.FileNotFound,
        tmp.dir.access(io, "PIONEER/rekordbox/exportLibrary.db", .{}),
    );
}

test "addTrack mirrors a content row and its dimensions" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    const first = try ex.addTrack(.{
        .title = "Bako",
        .artist = "Reboot",
        .album = " www.electronicfresh.com",
        .genre = "Tech House",
        .key = "Am",
        .label = "Cecille",
        .comment = "nice one",
        .release_date = "2022-03-04",
        .date_added = "2026-08-24",
        .file_path = "/Contents/Reboot/01. Bako.mp3",
        .filename = "01. Bako.mp3",
        .artwork_device_path = "/PIONEER/Artwork/00001/a1.jpg",
        .tempo = 129.0,
        .bitrate = 320,
        .sample_rate = 44_100,
        .sample_depth = 16,
        .duration_secs = 398,
        .file_size = 16_009_841,
        .track_number = 1,
        .year = 2022,
        .rating = 4,
        .play_count = 2,
        .color = .aqua,
        .file_type = .mp3,
        .autoload_hotcues = true,
    });
    // A second track sharing the artist, genre, label, key, and artwork:
    // the mirrored dimensions dedup, exactly like the pdb side.
    _ = try ex.addTrack(.{
        .title = "Assign",
        .artist = "Reboot",
        .genre = "Tech House",
        .key = "A Minor",
        .label = "Cecille",
        .remixer = "Reboot",
        .file_path = "/Contents/Reboot/02. Assign.mp3",
        .filename = "02. Assign.mp3",
        .artwork_device_path = "/PIONEER/Artwork/00001/a1.jpg",
    });
    try ex.save();

    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();

    try testing.expectEqual(@as(usize, 2), lib.contents.len);
    try testing.expectEqual(@as(i64, 2), lib.property.?.numberOfContents.?);

    // The content row: bridged id, mirrored facts, the fixture's NULL
    // versus empty-string conventions, and the cross-format constants.
    const content = lib.byId(onelibrary.Content, first.id.int()).?;
    try testing.expectEqualStrings("Bako", content.title.?);
    try testing.expectEqual(@as(i64, 12_900), content.bpmx100.?);
    try testing.expectEqual(@as(i64, 398), content.length.?);
    try testing.expectEqual(@as(i64, 1), content.trackNo.?);
    try testing.expectEqual(@as(i64, 1), content.artist_id_artist.?);
    try testing.expectEqual(@as(i64, 1), content.album_id.?);
    try testing.expectEqual(@as(i64, 1), content.genre_id.?);
    try testing.expectEqual(@as(i64, 1), content.label_id.?);
    try testing.expectEqual(@as(i64, 1), content.key_id.?);
    try testing.expectEqual(@as(i64, 6), content.color_id.?);
    try testing.expectEqual(@as(i64, 1), content.image_id.?);
    try testing.expectEqualStrings("nice one", content.djComment.?);
    try testing.expectEqual(@as(i64, 4), content.rating.?);
    try testing.expectEqual(@as(i64, 2022), content.releaseYear.?);
    try testing.expectEqualStrings("2022-03-04", content.releaseDate.?);
    try testing.expectEqualStrings("2026-08-24", content.dateCreated.?);
    try testing.expectEqualStrings("2026-08-24", content.dateAdded.?);
    try testing.expectEqualStrings("/Contents/Reboot/01. Bako.mp3", content.path.?);
    try testing.expectEqual(@as(i64, 320), content.bitrate.?);
    try testing.expectEqual(@as(i64, 16), content.bitDepth.?);
    try testing.expectEqual(@as(i64, 44_100), content.samplingRate.?);
    try testing.expectEqual(@as(i64, 1), content.fileType.?);
    try testing.expectEqual(@as(i64, 41), content.analysedBits.?);
    try testing.expectEqual(@as(i64, 788_224), content.contentLink.?);
    try testing.expectEqual(@as(i64, 1), content.isHotCueAutoLoadOn.?);
    try testing.expect(content.titleForSearch == null);
    try testing.expect(content.subtitle != null and content.subtitle.?.len == 0);
    try testing.expect(content.isrc != null and content.isrc.?.len == 0);
    try testing.expect(content.artist_id_remixer == null);
    try testing.expect(content.masterDbId == null);
    try testing.expect(content.analysisDataFilePath == null);
    try testing.expect(content.cueUpdateCount == null);

    // The second track: dimensions reused (both point at id 1), the
    // remixer resolved as its own artist role, and no new rows.
    const second = lib.contentByPath("/Contents/Reboot/02. Assign.mp3").?;
    try testing.expectEqual(@as(i64, 1), second.artist_id_artist.?);
    try testing.expectEqual(@as(i64, 1), second.artist_id_remixer.?);
    try testing.expectEqual(@as(i64, 1), second.genre_id.?);
    try testing.expectEqual(@as(i64, 1), second.label_id.?);
    try testing.expectEqual(@as(i64, 1), second.key_id.?);
    try testing.expectEqual(@as(i64, 0), second.album_id.?);
    try testing.expectEqual(@as(i64, 0), second.color_id.?);

    try testing.expectEqual(@as(usize, 1), lib.artists.len);
    try testing.expectEqual(@as(usize, 1), lib.genres.len);
    try testing.expectEqual(@as(usize, 1), lib.labels.len);
    try testing.expectEqual(@as(usize, 1), lib.keys.len);
    try testing.expectEqual(@as(usize, 1), lib.albums.len);
    try testing.expectEqual(@as(usize, 1), lib.images.len);
    try testing.expectEqualStrings("/PIONEER/Artwork/00001/b1.jpg", lib.images[0].path.?);
    // "Am" and "A Minor" folded to one canonical key row.
    try testing.expectEqualStrings("Amin", lib.keys[0].name.?);
}

test "addTrack authors OL-only columns and mints a lyricist artist" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    _ = try ex.addTrack(.{
        .title = "Cirrus",
        .artist = "Ninja",
        .lyricist = "Kuro",
        .date_added = "2026-01-02",
        .date_created = "2025-12-31",
        .subtitle = "Original Mix",
        .title_for_search = "cirrus",
        .kuvo_delivery_on = false,
        .kuvo_delivery_comment = "hold",
        .cue_update_count = 1,
        .analysis_data_update_count = 2,
        .information_update_count = 3,
        .file_path = "/Contents/Ninja/01. Cirrus.mp3",
        .filename = "01. Cirrus.mp3",
    });
    // The dedup path ignores OL extras: the same file_path returns the
    // existing track (append-only, no update), so none of this lands.
    const dup = try ex.addTrack(.{
        .title = "Cirrus",
        .file_path = "/Contents/Ninja/01. Cirrus.mp3",
        .subtitle = "ignored",
    });
    try testing.expect(!dup.is_new);
    try ex.save();

    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();

    try testing.expectEqual(@as(usize, 1), lib.contents.len);
    const content = lib.contents[0];
    try testing.expectEqualStrings("Original Mix", content.subtitle.?);
    try testing.expectEqualStrings("cirrus", content.titleForSearch.?);
    try testing.expectEqual(@as(i64, 0), content.isKuvoDeliverStatusOn.?);
    try testing.expectEqualStrings("hold", content.kuvoDeliveryComment.?);
    try testing.expectEqualStrings("2025-12-31", content.dateCreated.?);
    try testing.expectEqualStrings("2026-01-02", content.dateAdded.?);
    try testing.expectEqual(@as(i64, 1), content.cueUpdateCount.?);
    try testing.expectEqual(@as(i64, 2), content.analysisDataUpdateCount.?);
    try testing.expectEqual(@as(i64, 3), content.informationUpdateCount.?);

    // Two artist rows: the bridged performer and the minted lyricist —
    // the only mirrored row without a pdb id, so its id starts above
    // every possible bridged u32.
    try testing.expectEqual(@as(usize, 2), lib.artists.len);
    try testing.expectEqualStrings("Ninja", lib.artists[0].name.?);
    try testing.expectEqual(@as(i64, 1), lib.artists[0].artist_id);
    const lyricist = lib.byId(onelibrary.Artist, content.artist_id_lyricist.?).?;
    try testing.expectEqualStrings("Kuro", lyricist.name.?);
    try testing.expect(lyricist.artist_id >= 0x1_0000_0000);
}

test "a lyricist sharing the track artist resolves, never mints" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    _ = try ex.addTrack(.{
        .title = "Kite",
        .artist = "Yuki",
        .lyricist = "Yuki",
        .file_path = "/Contents/Yuki/01. Kite.flac",
        .filename = "01. Kite.flac",
    });
    try ex.save();

    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();

    try testing.expectEqual(@as(usize, 1), lib.artists.len);
    const content = lib.contents[0];
    try testing.expectEqual(content.artist_id_artist, content.artist_id_lyricist);
}

test "a failed OL batch rolls back whole and stays pending" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    _ = try ex.addTrack(.{ .title = "a", .artist = "Ar", .file_path = "/Contents/a.mp3" });
    try ex.save();

    // Break the lockstep id bridge by hand: an artist row under the id
    // the next mirror will bridge (1 "Ar", then 2, 3...), named NULL so
    // no dedup key collides with it either.
    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    {
        var w = try onelibrary.Writer.open(io, db_path, null);
        try w.insert(onelibrary.Artist{ .artist_id = 3 });
        try w.close();
    }

    _ = try ex.addTrack(.{ .title = "b", .artist = "Br", .file_path = "/Contents/b.mp3" });
    _ = try ex.addTrack(.{ .title = "c", .artist = "Cr", .file_path = "/Contents/c.mp3" });

    // The artists batch dies on the poisoned id and rolls back whole —
    // "Br", the row before the poison, stays out of the db too (the
    // table keeps just "Ar" and the poison itself) — and the pending
    // rows survive the failure, failing a retry the same way without
    // ever duplicating a landed row.
    try testing.expectError(error.Sqlite, ex.save());
    {
        var db = try onelibrary.Db.open(io, db_path);
        defer db.close();
        var lib = try onelibrary.Library.load(alloc, db);
        defer lib.deinit();
        try testing.expectEqual(@as(usize, 2), lib.artists.len);
        try testing.expectEqual(@as(usize, 1), lib.contents.len);
        try testing.expect(lib.byId(onelibrary.Artist, 2) == null);
    }
    try testing.expectError(error.Sqlite, ex.save());
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();
    try testing.expectEqual(@as(usize, 2), lib.artists.len);
    try testing.expectEqual(@as(usize, 1), lib.contents.len);
    try testing.expect(lib.byId(onelibrary.Artist, 2) == null);
}

test "a save blocked at the first OL batch recovers whole on retry" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    const first = try ex.addTrack(.{
        .title = "first",
        .artist = "Ar",
        .file_path = "/Contents/first.mp3",
    });
    const pl = try ex.createPlaylist("pl", .root);
    try ex.addTrackToPlaylist(pl, first.id);
    const cat = try ex.getOrCreateTagCategory("Cats");
    try tagTrack(&ex, first.id, cat, &.{"fav"});
    try ex.save();

    const second = try ex.addTrack(.{
        .title = "second",
        .artist = "Br",
        .file_path = "/Contents/second.mp3",
    });
    try ex.addTrackToPlaylist(pl, second.id);
    try tagTrack(&ex, second.id, cat, &.{"go"});

    // A second connection holding the write lock fails the first drain's
    // BEGIN IMMEDIATE — nothing lands.
    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    var blocker = try onelibrary.Db.open(io, db_path);
    try blocker.exec("BEGIN IMMEDIATE;");
    try testing.expectError(error.Sqlite, ex.save());
    try blocker.exec("ROLLBACK;");
    blocker.close();

    // The still-pending rows land whole on the retry, exactly once, with
    // the playlist ordinals continuing past the rows already on disk.
    try ex.save();
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();
    try testing.expectEqual(@as(usize, 2), lib.artists.len);
    try testing.expectEqual(@as(usize, 2), lib.contents.len);
    try testing.expectEqual(@as(i64, 2), lib.property.?.numberOfContents.?);
    try testing.expectEqual(@as(usize, 2), lib.playlist_contents.len);
    const entries = lib.playlist_contents_by_playlist.get(pl.int()).?;
    try testing.expectEqual(@as(i64, 1), lib.playlist_contents[entries[0]].sequenceNo.?);
    try testing.expectEqual(@as(i64, 2), lib.playlist_contents[entries[1]].sequenceNo.?);
    try testing.expectEqual(@as(usize, 2), lib.my_tag_contents.len);
}

test "addTrack mirrors the analysis path when analysis pends" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var beats = [1]anlz.Beat{.{ .beat_number = 1, .tempo = 12_800, .time = 0 }};
    const input = anlz.Analysis{ .beats = &beats };

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    _ = try ex.addTrack(.{
        .title = "analyzed",
        .file_path = "/Contents/analyzed.mp3",
        .analysis = &input,
    });
    try ex.save();

    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();

    const content = lib.contents[0];
    const want = try device_export.anlzDevicePath(alloc, "/Contents/analyzed.mp3");
    defer alloc.free(want);
    try testing.expectEqualStrings(want, content.analysisDataFilePath.?);
}

test "mirroring dedups against an existing OL db" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);
    try copyFixturePdb(&tmp, io, alloc, "with_anlz");
    try copyFixtureOlDb(&tmp, io, alloc);

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex.deinit();
    // The fixture's own artist and genre, a new path: the mirror must
    // reuse the db's rows (artist 1 "Reboot", genre 2 "Tech House")
    // instead of inserting bridged duplicates.
    const outcome = try ex.addTrack(.{
        .title = "new song",
        .artist = "Reboot",
        .genre = "Tech House",
        .file_path = "/Contents/Reboot/03. new song.mp3",
        .filename = "03. new song.mp3",
    });
    try testing.expect(outcome.is_new);
    try testing.expectEqual(device_export.TrackId.fromInt(3), outcome.id);
    try ex.save();

    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();

    try testing.expectEqual(@as(usize, 3), lib.contents.len);
    try testing.expectEqual(@as(i64, 3), lib.property.?.numberOfContents.?);
    try testing.expectEqual(@as(usize, 1), lib.artists.len);
    try testing.expectEqual(@as(usize, 2), lib.genres.len);
    const content = lib.contentByPath("/Contents/Reboot/03. new song.mp3").?;
    try testing.expectEqual(@as(i64, 3), content.content_id);
    try testing.expectEqual(@as(i64, 1), content.artist_id_artist.?);
    try testing.expectEqual(@as(i64, 2), content.genre_id.?);

    // Across the save/reopen boundary the pdb-side path dedup still
    // gates the mirror: re-adding inserts nothing anywhere.
    var reopened = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer reopened.deinit();
    const again = try reopened.addTrack(.{
        .title = "new song",
        .artist = "Reboot",
        .genre = "Tech House",
        .file_path = "/Contents/Reboot/03. new song.mp3",
        .filename = "03. new song.mp3",
    });
    try testing.expect(!again.is_new);
    try reopened.save();

    var db2 = try onelibrary.Db.open(io, db_path);
    defer db2.close();
    var lib2 = try onelibrary.Library.load(alloc, db2);
    defer lib2.deinit();
    try testing.expectEqual(@as(usize, 3), lib2.contents.len);
}

test "created playlist nodes number their siblings densely" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var folder: device_export.PlaylistNodeId = undefined;
    {
        var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
        defer ex.deinit();
        folder = try ex.createPlaylistFolder("F", .root);
        _ = try ex.createPlaylist("A", folder);
        _ = try ex.createPlaylist("B", folder);
        _ = try ex.createPlaylist("Top", .root);
        try ex.save();
    }
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
        defer ex.deinit();
        _ = try ex.createPlaylist("C", folder);
        try ex.save();
    }

    var db = try parseExportPdb(alloc, io, tmp_path);
    defer db.deinit();
    var seen: usize = 0;
    var it = try db.rowsOf(pdb.PlaylistTreeNode);
    while (try it.next()) |node| : (seen += 1) {
        const name = try node.name.utf8(alloc);
        defer alloc.free(name);
        const want: u32 = switch (name[0]) {
            'F', 'A' => 0,
            'B', 'T' => 1,
            'C' => 2,
            else => unreachable,
        };
        try testing.expectEqual(want, node.sort_order);
    }
    try testing.expectEqual(@as(usize, 5), seen);
}

/// Counts the rows of one table through its page chain.
fn countTableRows(db: *const pdb.Database, page_type: pdb.PageType) !usize {
    var it = try db.rows(page_type);
    var count: usize = 0;
    while (try it.next()) |_| count += 1;
    return count;
}

/// Parses `root`'s `export.pdb` off disk — the manual path's read half,
/// verifying the landed bytes rather than any in-handle state.
fn parseExportPdb(alloc: std.mem.Allocator, io: std.Io, root_path: []const u8) !pdb.Database {
    const layout = device_export.Layout{ .root = root_path };
    const path = try layout.exportPdb(alloc);
    defer alloc.free(path);
    const dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer dir.close(io);
    const image = try dir.readFileAlloc(io, path, alloc, .limited(1 << 26));
    defer alloc.free(image);
    return pdb.Database.parse(alloc, image, .plain);
}

/// Copies the `empty` fixture's setting files and `export.pdb` into a
/// temp-dir export root.
fn copyEmptyFixture(tmp: *testing.TmpDir, io: std.Io, alloc: std.mem.Allocator) !void {
    try tmp.dir.createDirPath(io, "PIONEER/rekordbox");
    const pdb_image = try testutil.readFixture(
        alloc,
        "complete_export/empty/PIONEER/rekordbox/export.pdb",
        .limited(1 << 22),
    );
    defer alloc.free(pdb_image);
    try tmp.dir.writeFile(io, .{
        .sub_path = "PIONEER/rekordbox/export.pdb",
        .data = pdb_image,
    });
    for (device_export.dat_files) |dat| {
        const src = try std.fmt.allocPrint(
            alloc,
            "complete_export/empty/PIONEER/{s}",
            .{dat.name},
        );
        defer alloc.free(src);
        const image = try testutil.readFixture(alloc, src, .limited(1 << 16));
        defer alloc.free(image);
        const dst = try std.fmt.allocPrint(alloc, "PIONEER/{s}", .{dat.name});
        defer alloc.free(dst);
        try tmp.dir.writeFile(io, .{ .sub_path = dst, .data = image });
    }
}

test "create saves an export shaped like the empty fixture" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    try ex.save();

    var db = try parseExportPdb(alloc, io, tmp_path);
    defer db.deinit();

    const empty_image = try testutil.readFixture(
        alloc,
        "complete_export/empty/PIONEER/rekordbox/export.pdb",
        .limited(1 << 22),
    );
    defer alloc.free(empty_image);
    var empty = try pdb.Database.parse(alloc, empty_image, .plain);
    defer empty.deinit();

    // The fixed 20-table structure, in order.
    try testing.expectEqual(empty.header.tables.len, db.header.tables.len);
    for (empty.header.tables, db.header.tables) |want, got| {
        try testing.expectEqual(want.page_type, got.page_type);
    }

    // Same rows as the real export in every content and defaults table.
    // The one difference: rb writes a History row (the sync record) when
    // it creates an export; rekordcrate's `create` — and ours — starts
    // that table empty, so it is asserted as zero instead.
    const table_types = [_]pdb.PageType{
        .tracks,           .genres,            .artists,         .albums,
        .labels,           .keys,              .colors,          .playlist_tree,
        .playlist_entries, .history_playlists, .history_entries, .artwork,
        .columns,          .menu,
    };
    inline for (table_types) |page_type| {
        try testing.expectEqual(
            try countTableRows(&empty, page_type),
            try countTableRows(&db, page_type),
        );
    }
    try testing.expectEqual(@as(usize, 1), try countTableRows(&empty, .history));
    try testing.expectEqual(@as(usize, 0), try countTableRows(&db, .history));
    try testing.expectEqual(@as(usize, 8), try countTableRows(&db, .colors));
    try testing.expectEqual(@as(usize, 27), try countTableRows(&db, .columns));
    try testing.expectEqual(@as(usize, 22), try countTableRows(&db, .menu));

    // All four settings landed, parse back, and re-serialize byte-equal —
    // the default constructors and checksums agree with a real export.
    const settings = try ex.settings();
    try testing.expect(settings.dev_setting != null);
    try testing.expect(settings.djm_my_setting != null);
    try testing.expect(settings.my_setting != null);
    try testing.expect(settings.my_setting2 != null);
    const dat = try tmp.dir.readFileAlloc(io, "PIONEER/DEVSETTING.DAT", alloc, .limited(1 << 16));
    defer alloc.free(dat);
    const reserialized = try (try setting.Setting(setting.DevSetting).parse(dat)).serialize(alloc);
    defer alloc.free(reserialized);
    try testing.expectEqualSlices(u8, dat, reserialized);

    // The scaffolding of a created export.
    try tmp.dir.access(io, "PIONEER/USBANLZ", .{});
    try tmp.dir.access(io, "Contents", .{});
}

test "create without save leaves nothing on disk" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    ex.deinit();

    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "PIONEER", .{}));
}

test "a save that fails validation writes nothing" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    // A valid export on disk.
    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    _ = try ex.addTrack(.{ .title = "Music", .file_path = "/Contents/music.mp3" });
    try ex.save();

    // Manual-path surgery: the landed row shrunk below the CDJ minimum.
    // `addRow` would reject it up front, so the box edit comes after.
    {
        var db = try parseExportPdb(alloc, io, tmp_path);
        defer db.deinit();
        var it = try db.rowsOf(pdb.Track);
        while (try it.next()) |track| {
            track.offsets.inner.comment = pdb.DeviceSQLString.empty();
        }
        const image = try db.serialize(alloc);
        defer alloc.free(image);
        try device_export.writeFileAtomic(io, tmp.dir, "PIONEER/rekordbox/export.pdb", image);
    }

    // A handle over it refuses to save, leaving the file untouched.
    const before = try tmp.dir.readFileAlloc(
        io,
        "PIONEER/rekordbox/export.pdb",
        alloc,
        .limited(1 << 26),
    );
    defer alloc.free(before);
    var reopened = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer reopened.deinit();
    try testing.expectError(error.TrackRowTooSmall, reopened.save());
    const after = try tmp.dir.readFileAlloc(
        io,
        "PIONEER/rekordbox/export.pdb",
        alloc,
        .limited(1 << 26),
    );
    defer alloc.free(after);
    try testing.expectEqualSlices(u8, before, after);
}

test "create refuses a root that already has an export" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    try copyEmptyFixture(&tmp, io, alloc);

    try testing.expectError(
        error.ExportAlreadyExists,
        device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{}),
    );
}

test "create refuses a root that only has a OneLibrary db" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyFixtureOlDb(&tmp, io, alloc);

    try testing.expectError(
        error.ExportAlreadyExists,
        device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), root, .{}),
    );
}

test "save is byte-stable" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    try ex.save();

    const first = try tmp.dir.readFileAlloc(
        io,
        "PIONEER/rekordbox/export.pdb",
        alloc,
        .limited(1 << 26),
    );
    defer alloc.free(first);

    // The second save rewrites the pdb only; the fresh-write model makes
    // it byte-identical.
    try ex.save();
    const second = try tmp.dir.readFileAlloc(
        io,
        "PIONEER/rekordbox/export.pdb",
        alloc,
        .limited(1 << 26),
    );
    defer alloc.free(second);
    try testing.expectEqualSlices(u8, first, second);

    // And the settings were not rewritten: still exactly four DATs.
    const settings = try ex.settings();
    try testing.expect(settings.my_setting != null);
}

test "opened export edits persist through save" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);
    try copyEmptyFixture(&tmp, io, alloc);

    // Manual-path surgery before the handle exists: a genre row through
    // the modification layer.
    {
        var db = try parseExportPdb(alloc, io, tmp_path);
        defer db.deinit();
        const a = db.arena.allocator();
        const genre = try a.create(pdb.Genre);
        genre.* = .{ .id = 1, .name = try pdb.DeviceSQLString.fromUtf8(a, "Techno") };
        var row = pdb.Row{ .genre = genre };
        _ = try db.addRow(&row);
        const image = try db.serialize(alloc);
        defer alloc.free(image);
        try device_export.writeFileAtomic(io, tmp.dir, "PIONEER/rekordbox/export.pdb", image);
    }

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex.deinit();

    // An opened export never rewrites its setting files.
    const dat_before = try tmp.dir.readFileAlloc(
        io,
        "PIONEER/MYSETTING.DAT",
        alloc,
        .limited(1 << 16),
    );
    defer alloc.free(dat_before);
    try ex.save();
    const dat_after = try tmp.dir.readFileAlloc(
        io,
        "PIONEER/MYSETTING.DAT",
        alloc,
        .limited(1 << 16),
    );
    defer alloc.free(dat_after);
    try testing.expectEqualSlices(u8, dat_before, dat_after);

    var db2 = try parseExportPdb(alloc, io, tmp_path);
    defer db2.deinit();
    try testing.expectEqual(@as(usize, 1), try countTableRows(&db2, .genres));
}

// --- writer: lazy scan -----------------------------------------------------------

test "a failed first save keeps the OL tables it landed" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), root, .{});
    defer ex.deinit();
    _ = try ex.addTrack(.{
        .title = "Bako",
        .artist = "Reboot",
        .genre = "Tech House",
        .file_path = "/Contents/Reboot/01. Bako.mp3",
    });

    // A duplicate key fails the genre batch, after the artist batch has
    // committed and left the pending list.
    const store = &ex.ol_state.store;
    try store.genres.append(store.arena.allocator(), store.genres.items[0]);
    try testing.expectError(error.Sqlite, ex.save());
    try testing.expectEqual(@as(usize, 0), store.artists.items.len);
    _ = store.genres.pop();
    try ex.save();

    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();
    try testing.expectEqual(@as(usize, 1), lib.artists.len);
    try testing.expectEqualStrings("Reboot", lib.artists[0].name.?);
    try testing.expectEqual(@as(usize, 1), lib.genres.len);
    try testing.expect(lib.contentByPath("/Contents/Reboot/01. Bako.mp3") != null);
}

test "open and create copy the root path" {
    const alloc = testing.allocator;
    const io = testing.io;

    const fixture = "testdata/complete_export/with_anlz";
    var path_buf: [fixture.len]u8 = fixture.*;
    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), &path_buf);
    defer ex.deinit();
    @memset(&path_buf, 'x');
    try testing.expectEqualStrings(fixture, ex.root());
    var tree = try ex.playlists();
    tree.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    var created = blk: {
        defer alloc.free(tmp_path);
        break :blk try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    };
    defer created.deinit();
    try created.save();
    try tmp.dir.access(io, "PIONEER/rekordbox/export.pdb", .{});
}

test "writer state is built by the first mutation and pre-built by create" {
    const alloc = testing.allocator;
    const io = testing.io;

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), "testdata/complete_export/with_anlz");
    defer ex.deinit();
    var tree = try ex.playlists();
    tree.deinit();
    try testing.expect(ex.writer_state == null);
    // Unsaved, so the fixture on disk stays untouched.
    _ = try ex.createPlaylist("first", .root);
    try testing.expect(ex.writer_state != null);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);
    var created = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer created.deinit();
    const fresh = &created.writer_state.?;
    // Fresh counters — id 0 is the null FK — and empty maps; the default
    // color/column/menu rows live in tables the writer doesn't track.
    try testing.expectEqual(@as(u32, 1), fresh.next_track_id.next);
    try testing.expectEqual(@as(u32, 1), fresh.next_artist_id.next);
    try testing.expectEqual(@as(u32, 1), fresh.next_tag_id.next);
    try testing.expectEqual(@as(u32, 0), fresh.next_category_position.next);
    try testing.expectEqual(@as(u32, 0), fresh.next_tag_row_index.next);
    try testing.expectEqual(@as(usize, 0), fresh.track_ids.count());
    try testing.expectEqual(@as(usize, 0), fresh.tracks_by_path.count());
}

/// Copies a fixture's `export.pdb` into a temp-dir export root — enough
/// of the export for `open` + `addTrack` + `save` sessions.
fn copyFixturePdb(
    tmp: *testing.TmpDir,
    io: std.Io,
    alloc: std.mem.Allocator,
    fixture: []const u8,
) !void {
    try tmp.dir.createDirPath(io, "PIONEER/rekordbox");
    const src = try std.fmt.allocPrint(
        alloc,
        "complete_export/{s}/PIONEER/rekordbox/export.pdb",
        .{fixture},
    );
    defer alloc.free(src);
    const image = try testutil.readFixture(alloc, src, .limited(1 << 22));
    defer alloc.free(image);
    try tmp.dir.writeFile(io, .{
        .sub_path = "PIONEER/rekordbox/export.pdb",
        .data = image,
    });
}

/// Counts Artist rows whose name decodes to exactly `name`.
fn countArtistsNamed(db: *const pdb.Database, name: []const u8) !usize {
    var count: usize = 0;
    var it = try db.rowsOf(pdb.Artist);
    while (try it.next()) |artist| {
        const got = try artist.offsets.inner.name.utf8(testing.allocator);
        defer testing.allocator.free(got);
        if (std.mem.eql(u8, got, name)) count += 1;
    }
    return count;
}

test "add track dedups on file path" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    const song = device_export.TrackInput{
        .title = "song",
        .filename = "song.mp3",
        .file_path = "/Contents/song.mp3",
    };

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    const first = try ex.addTrack(song);
    const second = try ex.addTrack(song);
    try testing.expectEqual(first.id, second.id);
    try testing.expect(first.is_new);
    try testing.expect(!second.is_new);
    try ex.save();

    // Across save/open: the scan reads the path back, so re-adding still
    // dedups instead of inserting a second row.
    var reopened = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer reopened.deinit();
    const third = try reopened.addTrack(song);
    try testing.expectEqual(first.id, third.id);
    try testing.expect(!third.is_new);
    try reopened.save();

    var db = try parseExportPdb(alloc, io, tmp_path);
    defer db.deinit();
    try testing.expectEqual(@as(usize, 1), try countTableRows(&db, .tracks));
}

test "add track auto-pads under the minimum row size" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    const outcome = try ex.addTrack(.{
        .title = "tiny",
        .file_path = "/Contents/tiny.mp3",
    });
    try testing.expect(outcome.is_new);
    try ex.save();

    var db = try parseExportPdb(alloc, io, tmp_path);
    defer db.deinit();
    var it = try db.rowsOf(pdb.Track);
    const track = (try it.next()).?;
    const comment = try track.offsets.inner.comment.utf8(alloc);
    defer alloc.free(comment);
    try testing.expect(comment.len > 0);
    for (comment) |c| try testing.expect(c == ' ');
}

test "a string that fails to encode leaves the export untouched" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();

    // One byte over the long-form body cap: encoding fails before any id
    // is taken or row inserted.
    const long_title = try alloc.alloc(u8, 32_768);
    defer alloc.free(long_title);
    @memset(long_title, 'a');
    try testing.expectError(
        error.TooLong,
        ex.addTrack(.{ .title = long_title, .artist = "X", .file_path = "/Contents/x.mp3" }),
    );
    // The export still accepts the next, valid track — with id 1 — and a
    // save then proves the failed one left no rows behind.
    const outcome = try ex.addTrack(.{ .title = "ok", .file_path = "/Contents/ok.mp3" });
    try testing.expect(outcome.is_new);
    try testing.expectEqual(device_export.TrackId.fromInt(1), outcome.id);
    try ex.save();

    var db = try parseExportPdb(alloc, io, tmp_path);
    defer db.deinit();
    try testing.expectEqual(@as(usize, 1), try countTableRows(&db, .tracks));
    try testing.expectEqual(@as(usize, 0), try countTableRows(&db, .artists));
}

test "add track stores the caller artwork path verbatim" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    const caller_path = "/PIONEER/Artwork/00007/a137.jpg";
    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    _ = try ex.addTrack(.{
        .title = "song",
        .filename = "song.mp3",
        .file_path = "/Contents/song.mp3",
        .artwork_device_path = caller_path,
    });
    // A second track sharing the artwork dedups onto the same row.
    _ = try ex.addTrack(.{
        .title = "song2",
        .filename = "song2.mp3",
        .file_path = "/Contents/song2.mp3",
        .artwork_device_path = caller_path,
    });
    try ex.save();

    // No image files are written — the caller owns them.
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "PIONEER/Artwork", .{}));

    var db = try parseExportPdb(alloc, io, tmp_path);
    defer db.deinit();
    try testing.expectEqual(@as(usize, 1), try countTableRows(&db, .artwork));
    var it = try db.rowsOf(pdb.Artwork);
    const artwork = (try it.next()).?;
    const path = try artwork.path.utf8(alloc);
    defer alloc.free(path);
    try testing.expectEqualStrings(caller_path, path);

    var tracks = try db.rowsOf(pdb.Track);
    var artwork_ids: [2]u32 = undefined;
    var i: usize = 0;
    while (try tracks.next()) |track| : (i += 1) artwork_ids[i] = track.artwork_id;
    try testing.expect(artwork_ids[0] != 0);
    try testing.expectEqual(artwork_ids[0], artwork_ids[1]);
    try testing.expectEqual(artwork.id, artwork_ids[0]);
}

test "open then add does not duplicate a named row" {
    const alloc = testing.allocator;
    const io = testing.io;

    // Created export: create → add → save, reopen → add again — the
    // artist must be deduped through the save/reopen round trip.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
        defer alloc.free(tmp_path);

        const song = device_export.TrackInput{
            .title = "song",
            .artist = "Dup Artist",
            .album = "Dup Album",
            .genre = "Dup Genre",
            .filename = "song.mp3",
            .file_path = "/Contents/song.mp3",
        };
        var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
        defer ex.deinit();
        _ = try ex.addTrack(song);
        try ex.save();

        var reopened = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
        defer reopened.deinit();
        _ = try reopened.addTrack(song);
        try reopened.save();

        var db = try parseExportPdb(alloc, io, tmp_path);
        defer db.deinit();
        try testing.expectEqual(
            @as(usize, 1),
            try countArtistsNamed(&db, "Dup Artist"),
        );
    }

    // Opened real exports: an artist the fixture already carries is
    // reused, never duplicated.
    const named = [_]struct { name: []const u8, artist: []const u8, tracks: usize }{
        .{ .name = "demo_tracks", .artist = "Loopmasters", .tracks = 2 },
        .{ .name = "with_anlz", .artist = "Reboot", .tracks = 2 },
    };
    for (named) |fixture| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
        defer alloc.free(tmp_path);
        try copyFixturePdb(&tmp, io, alloc, fixture.name);

        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
        defer ex.deinit();
        const outcome = try ex.addTrack(.{
            .title = "new song",
            .artist = fixture.artist,
            .filename = "new song.mp3",
            .file_path = "/Contents/new song.mp3",
        });
        try testing.expect(outcome.is_new);
        try ex.save();

        var db = try parseExportPdb(alloc, io, tmp_path);
        defer db.deinit();
        try testing.expectEqual(@as(usize, 1), try countArtistsNamed(&db, fixture.artist));
        try testing.expectEqual(fixture.tracks + 1, try countTableRows(&db, .tracks));

        // The new track points at the pre-existing artist row.
        var it = try db.rowsOf(pdb.Track);
        while (try it.next()) |track| {
            if (track.id == outcome.id.int()) {
                try testing.expectEqual(@as(u32, 1), track.artist_id);
            }
        }
    }
}

test "add track with analysis writes anlz files" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    // Minimal analysis vector: one beat, one mono preview column, a
    // one-column color preview — enough for `.DAT` + `.EXT`, not `.2EX`.
    // The `Analysis` slices are mutable, so the columns live in vars.
    var beats = [1]anlz.Beat{.{ .beat_number = 1, .tempo = 12_800, .time = 0 }};
    var preview_mono = [1]anlz.WaveformPreviewColumn{.{ .height = 1, .whiteness = 0 }};
    var color_preview = [1]anlz.WaveformColorPreviewColumn{.{
        .energy_low_wide = 10,
        .energy_low = 20,
        .energy_mid = 30,
        .energy_high = 40,
    }};
    const input = anlz.Analysis{
        .beats = &beats,
        .preview_mono = &preview_mono,
        .color_preview = &color_preview,
    };

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    const outcome = try ex.addTrack(.{
        .title = "test",
        .file_path = "/Contents/test.mp3",
        .analysis = &input,
    });
    try testing.expect(outcome.is_new);
    try ex.save();

    // The analysis directory is keyed by the audio path exactly the way
    // players recompute it (`pathHash`).
    const audio_path = "/Contents/test.mp3";
    const h = try device_export.pathHash(audio_path);
    const dat_sub = try std.fmt.allocPrint(
        alloc,
        "PIONEER/USBANLZ/P{X:0>3}/{X:0>8}/ANLZ0000.DAT",
        .{ h.p_value, h.hash },
    );
    defer alloc.free(dat_sub);
    const dat = try tmp.dir.readFileAlloc(io, dat_sub, alloc, .limited(1 << 24));
    defer alloc.free(dat);
    var dat_parsed = try anlz.Anlz.parse(alloc, dat);
    defer dat_parsed.deinit();
    try testing.expect(dat_parsed.findSection(.path) != null);
    try testing.expect(dat_parsed.findSection(.beat_grid) != null);
    try testing.expect(dat_parsed.findSection(.waveform_preview) != null);
    try testing.expect(dat_parsed.findSection(.cue_list) == null);

    const ext_sub = try std.fmt.allocPrint(
        alloc,
        "PIONEER/USBANLZ/P{X:0>3}/{X:0>8}/ANLZ0000.EXT",
        .{ h.p_value, h.hash },
    );
    defer alloc.free(ext_sub);
    const ext = try tmp.dir.readFileAlloc(io, ext_sub, alloc, .limited(1 << 24));
    defer alloc.free(ext);
    var ext_parsed = try anlz.Anlz.parse(alloc, ext);
    defer ext_parsed.deinit();
    try testing.expect(ext_parsed.findSection(.path) != null);
    try testing.expect(ext_parsed.findSection(.waveform_color_preview) != null);

    // No 3-band data, no `.2EX`.
    const two_ex_sub = try std.fmt.allocPrint(
        alloc,
        "PIONEER/USBANLZ/P{X:0>3}/{X:0>8}/ANLZ0000.2EX",
        .{ h.p_value, h.hash },
    );
    defer alloc.free(two_ex_sub);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, two_ex_sub, .{}));

    // The row stores the device path of its `.DAT`, derived from the
    // audio path.
    var db = try parseExportPdb(alloc, io, tmp_path);
    defer db.deinit();
    var it = try db.rowsOf(pdb.Track);
    const track = (try it.next()).?;
    const analyze_path = try track.offsets.inner.analyze_path.utf8(alloc);
    defer alloc.free(analyze_path);
    const want = try device_export.anlzDevicePath(alloc, audio_path);
    defer alloc.free(want);
    try testing.expectEqualStrings(want, analyze_path);
}

test "2EX sections follow the writer's order and carry the scales" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    // 3-band analysis vector: one preview and one detail column plus the
    // auto-gain scales — enough for a `.2EX` (the click probes' clamped
    // scales).
    var preview_mono = [1]anlz.WaveformPreviewColumn{.{ .height = 1, .whiteness = 0 }};
    var band3_preview = [1]anlz.Waveform3BandColumn{.{ .energy_low = 1 }};
    var band3_detail = [1]anlz.Waveform3BandColumn{.{ .energy_high = 2 }};
    const input = anlz.Analysis{
        .preview_mono = &preview_mono,
        .band3_preview = &band3_preview,
        .band3_detail = &band3_detail,
        .band3_scales = .{ 300, 300, 470 },
    };

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    _ = try ex.addTrack(.{
        .title = "test",
        .file_path = "/Contents/test.mp3",
        .analysis = &input,
    });
    try ex.save();

    const h = try device_export.pathHash("/Contents/test.mp3");
    const two_ex_sub = try std.fmt.allocPrint(
        alloc,
        "PIONEER/USBANLZ/P{X:0>3}/{X:0>8}/ANLZ0000.2EX",
        .{ h.p_value, h.hash },
    );
    defer alloc.free(two_ex_sub);
    const two_ex = try tmp.dir.readFileAlloc(io, two_ex_sub, alloc, .limited(1 << 24));
    defer alloc.free(two_ex);
    var parsed = try anlz.Anlz.parse(alloc, two_ex);
    defer parsed.deinit();

    // The 6.8.6 writer's order: path, detail (PWV7), preview (PWV6),
    // scales (PWVC) last.
    const kinds = [_]anlz.Kind{ .path, .waveform_3band_detail, .waveform_3band_preview, .waveform_3band_scales };
    try testing.expectEqual(@as(usize, 4), parsed.sections.len);
    for (parsed.sections, kinds) |*section, want| {
        const content_kind = anlz.sectionKind(section);
        try testing.expectEqual(want, content_kind);
    }
    try testing.expectEqual(
        [3]u16{ 300, 300, 470 },
        parsed.findSection(.waveform_3band_scales).?.scales,
    );
}

// --- writer: playlists + tags --------------------------------------------------------

test "playlist methods reject unknown foreign keys" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();

    // The root (0) is always a valid parent; a folder groups a playlist.
    // Fresh counters start at 1: id 0 is the null foreign key.
    const folder = try ex.createPlaylistFolder("Folder", .root);
    const playlist = try ex.createPlaylist("Playlist", folder);
    try testing.expectEqual(device_export.PlaylistNodeId.fromInt(1), folder);
    try testing.expectEqual(device_export.PlaylistNodeId.fromInt(2), playlist);

    // Unknown parent: 999 was never created.
    try testing.expectError(error.UnknownPlaylist, ex.createPlaylist("Orphan", .fromInt(999)));

    // A valid track so the membership check has something to find.
    const track = (try ex.addTrack(.{
        .title = "song",
        .filename = "song.mp3",
        .file_path = "/Contents/song.mp3",
    })).id;

    // Unknown playlist id, unknown track id.
    try testing.expectError(error.UnknownPlaylist, ex.addTrackToPlaylist(.fromInt(999), track));
    try testing.expectError(error.UnknownTrack, ex.addTrackToPlaylist(playlist, .fromInt(999)));
    try testing.expectError(error.UnknownPlaylist, ex.setPlaylistTracks(.fromInt(999), &.{track}));

    // The happy path still works.
    try ex.addTrackToPlaylist(playlist, track);
}

test "history and tag methods name the id that does not fit" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    const track = (try ex.addTrack(.{ .title = "song", .file_path = "/Contents/song.mp3" })).id;
    const session = try ex.createHistorySession("HISTORY 001");
    try testing.expectError(error.UnknownHistorySession, ex.addTrackToHistory(.fromInt(999), track));
    try testing.expectError(error.UnknownTrack, ex.addTrackToHistory(session, .fromInt(999)));

    // An export that carries no tag at all knows no tag id.
    try testing.expectError(error.UnknownTag, ex.renameTag(.fromInt(1), "x"));
    try testing.expectError(error.UnknownTag, ex.moveTag(.fromInt(1), 0));
    try testing.expectError(error.UnknownTag, ex.moveTagToCategory(.fromInt(1), .fromInt(2), 0));
    try testing.expectError(error.UnknownTag, ex.removeTag(.fromInt(1)));
    try testing.expectError(error.UnknownTagCategory, ex.getOrCreateTag(.fromInt(1), "x"));
}

test "playlist tree enforces folder vs playlist roles" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    const folder = try ex.createPlaylistFolder("Folder", .root);
    const playlist = try ex.createPlaylist("Playlist", folder);

    // The playlist exists, but it's a leaf, not a folder.
    try testing.expectError(error.NotAFolder, ex.createPlaylist("Child", playlist));

    // The folder exists, but tracks go into playlists only.
    const track = (try ex.addTrack(.{
        .title = "song",
        .filename = "song.mp3",
        .file_path = "/Contents/song.mp3",
    })).id;
    try testing.expectError(error.NotAPlaylist, ex.addTrackToPlaylist(folder, track));

    // End to end: the saved export reads back as a folder nesting the
    // playlist, so `node_is_folder` was written the way the reader (and
    // players) interpret it.
    try ex.save();
    var check = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer check.deinit();
    var playlists = try check.playlists();
    defer playlists.deinit();
    try testing.expectEqual(@as(usize, 1), playlists.roots.len);
    const saved_folder = &playlists.roots[0].folder;
    try testing.expectEqual(folder, saved_folder.id);
    try testing.expectEqualStrings("Folder", saved_folder.name);
    try testing.expectEqual(@as(usize, 1), saved_folder.children.len);
    const saved_playlist = &saved_folder.children[0].playlist;
    try testing.expectEqual(playlist, saved_playlist.id);
    try testing.expectEqualStrings("Playlist", saved_playlist.name);
}

test "add track to playlist auto-indexes" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    const playlist = try ex.createPlaylist("P", .root);
    const t0 = (try ex.addTrack(.{
        .title = "song0",
        .filename = "song0.mp3",
        .file_path = "/Contents/song0.mp3",
    })).id;
    const t1 = (try ex.addTrack(.{
        .title = "song1",
        .filename = "song1.mp3",
        .file_path = "/Contents/song1.mp3",
    })).id;
    const t2 = (try ex.addTrack(.{
        .title = "song2",
        .filename = "song2.mp3",
        .file_path = "/Contents/song2.mp3",
    })).id;
    try ex.addTrackToPlaylist(playlist, t0);
    try ex.addTrackToPlaylist(playlist, t1);
    try ex.addTrackToPlaylist(playlist, t2);
    try ex.save();

    // After a save/open the entry counter is rebuilt from the rows, so
    // one more append lands at index 4; real exports number entries from 1.
    var reopened = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer reopened.deinit();
    const t3 = (try reopened.addTrack(.{
        .title = "song3",
        .filename = "song3.mp3",
        .file_path = "/Contents/song3.mp3",
    })).id;
    try reopened.addTrackToPlaylist(playlist, t3);
    try reopened.save();

    var db = try parseExportPdb(alloc, io, tmp_path);
    defer db.deinit();
    var indices: [4]u32 = undefined;
    var count: usize = 0;
    var it = try db.rowsOf(pdb.PlaylistEntry);
    while (try it.next()) |entry| {
        indices[count] = entry.entry_index;
        count += 1;
    }
    try testing.expectEqual(@as(usize, 4), count);
    std.mem.sort(u32, &indices, {}, std.sort.asc(u32));
    try testing.expectEqualSlices(u32, &.{ 1, 2, 3, 4 }, &indices);
}

/// Reads and parses the `exportExt.pdb` a save wrote under `tmp`.
fn openSavedExtDb(
    tmp: *testing.TmpDir,
    io: std.Io,
    alloc: std.mem.Allocator,
) !pdb.Database {
    const image = try tmp.dir.readFileAlloc(
        io,
        "PIONEER/rekordbox/exportExt.pdb",
        alloc,
        .limited(1 << 26),
    );
    defer alloc.free(image);
    return pdb.Database.parse(alloc, image, .ext);
}

/// The Tag and TrackTag rows of a parsed ext database; the row pointers
/// stay owned by the database's arena.
const ExtRows = struct {
    tags: std.ArrayList(*pdb.TagOrCategory),
    track_tags: std.ArrayList(*pdb.TrackTag),

    fn deinit(rows: *ExtRows, alloc: std.mem.Allocator) void {
        rows.tags.deinit(alloc);
        rows.track_tags.deinit(alloc);
    }
};

fn collectExtRows(alloc: std.mem.Allocator, db: *const pdb.Database) !ExtRows {
    var rows = ExtRows{ .tags = .empty, .track_tags = .empty };
    errdefer rows.deinit(alloc);
    var tags = try db.rowsOf(pdb.TagOrCategory);
    while (try tags.next()) |tag| try rows.tags.append(alloc, tag);
    var track_tags = try db.rowsOf(pdb.TrackTag);
    while (try track_tags.next()) |tt| try rows.track_tags.append(alloc, tt);
    return rows;
}

test "tags are not written when unused" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    _ = try ex.addTrack(.{
        .title = "song",
        .filename = "song.mp3",
        .file_path = "/Contents/song.mp3",
    });
    try ex.save();

    try testing.expectError(
        error.FileNotFound,
        tmp.dir.access(io, "PIONEER/rekordbox/exportExt.pdb", .{}),
    );
}

test "add tags creates category leaves and junctions" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    const id1 = (try ex.addTrack(.{
        .title = "a",
        .filename = "a.mp3",
        .file_path = "/Contents/a.mp3",
    })).id;
    const id2 = (try ex.addTrack(.{
        .title = "b",
        .filename = "b.mp3",
        .file_path = "/Contents/b.mp3",
    })).id;

    const cat = try ex.getOrCreateTagCategory("My Tags");
    // The duplicate "Techno" within id1's call must collapse.
    try tagTrack(&ex, id1, cat, &.{ "Techno", "Dub", "Techno" });
    // The shared "Dub" must reuse one leaf row.
    try tagTrack(&ex, id2, cat, &.{ "Dub", "House" });
    try ex.save();

    var ext = try openSavedExtDb(&tmp, io, alloc);
    defer ext.deinit();
    var rows = try collectExtRows(alloc, &ext);
    defer rows.deinit(alloc);

    var categories = std.ArrayList(*pdb.TagOrCategory).empty;
    defer categories.deinit(alloc);
    var leaves = std.ArrayList(*pdb.TagOrCategory).empty;
    defer leaves.deinit(alloc);
    for (rows.tags.items) |tag| {
        if (tag.raw_is_category != 0) {
            try categories.append(alloc, tag);
        } else {
            try leaves.append(alloc, tag);
        }
    }

    // One category. The encodings here fold rekordcrate's focused
    // `tag_row_encodings` self-check: categories are `0x01000000`, not 1,
    // and `index_shift` is `row_index * 0x20` (0 for the first row, 0x60
    // for the leaf at row 3).
    try testing.expectEqual(@as(usize, 1), categories.items.len);
    const category = categories.items[0];
    try testing.expectEqual(@as(u32, 1 << 24), category.raw_is_category);
    try testing.expectEqual(@as(u16, 0), category.index_shift);
    try testing.expectEqual(cat.int(), category.id);
    try testing.expectEqual(@as(u32, 0), category.parent_id);
    const cat_name = try category.offsets.inner.name.utf8(alloc);
    defer alloc.free(cat_name);
    try testing.expectEqualStrings("My Tags", cat_name);

    try testing.expectEqual(@as(usize, 3), leaves.items.len);
    for (leaves.items) |leaf| {
        try testing.expectEqual(@as(u32, 0), leaf.raw_is_category);
        try testing.expectEqual(cat.int(), leaf.parent_id);
    }
    for ([_][]const u8{ "Techno", "Dub", "House" }) |want| {
        var found = false;
        for (leaves.items) |leaf| {
            const name = try leaf.offsets.inner.name.utf8(alloc);
            defer alloc.free(name);
            if (std.mem.eql(u8, name, want)) found = true;
        }
        try testing.expect(found);
    }
    // The category is written first (row 0); the leaves follow, one 0x20
    // step per row in write order.
    std.mem.sort(*pdb.TagOrCategory, leaves.items, {}, struct {
        fn byIndexShift(_: void, a: *pdb.TagOrCategory, b: *pdb.TagOrCategory) bool {
            return a.index_shift < b.index_shift;
        }
    }.byIndexShift);
    var shifts: [3]u16 = undefined;
    for (leaves.items, 0..) |leaf, i| shifts[i] = leaf.index_shift;
    try testing.expectEqualSlices(u16, &.{ 0x20, 0x40, 0x60 }, &shifts);

    // id1: 2 tags, id2: 2 tags — four junctions, each with the constant.
    try testing.expectEqual(@as(usize, 4), rows.track_tags.items.len);
    for (rows.track_tags.items) |tt| try testing.expectEqual(@as(u32, 3), tt.unknown_const);
}

test "repeated tag calls add no second category or junction" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var mood: device_export.TagCategoryId = undefined;
    var track: device_export.TrackId = undefined;
    {
        var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
        defer ex.deinit();
        track = (try ex.addTrack(.{ .title = "a", .file_path = "/Contents/a.mp3" })).id;

        mood = try ex.getOrCreateTagCategory("Mood");
        try testing.expectEqual(mood, try ex.getOrCreateTagCategory("Mood"));
        try testing.expect(mood != try ex.getOrCreateTagCategory("Energy"));

        try tagTrack(&ex, track, mood, &.{"Dark"});
        try tagTrack(&ex, track, mood, &.{"Dark"});
        try ex.save();
    }
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
        defer ex.deinit();
        try testing.expectEqual(mood, try ex.getOrCreateTagCategory("Mood"));
        try tagTrack(&ex, track, mood, &.{"Dark"});
        try ex.save();
    }

    var ext = try openSavedExtDb(&tmp, io, alloc);
    defer ext.deinit();
    var rows = try collectExtRows(alloc, &ext);
    defer rows.deinit(alloc);
    var categories: usize = 0;
    for (rows.tags.items) |tag| {
        if (tag.raw_is_category != 0) categories += 1;
    }
    try testing.expectEqual(@as(usize, 2), categories);
    try testing.expectEqual(@as(usize, 1), rows.track_tags.items.len);

    if (onelibrary.mode == .off) return;
    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex.deinit();
    const lib = (try ex.oneLibrary()).?;
    try testing.expectEqual(@as(usize, 1), lib.my_tag_contents.len);
    var ol_categories: usize = 0;
    for (lib.my_tags) |row| {
        if ((row.attribute orelse 0) == 1) ol_categories += 1;
    }
    try testing.expectEqual(@as(usize, 2), ol_categories);
}

test "a category cannot take another category's name" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    const mood = try ex.getOrCreateTagCategory("Mood");
    const energy = try ex.getOrCreateTagCategory("Energy");

    try testing.expectError(error.DuplicateName, ex.renameTagCategory(energy, "Mood"));
    try ex.renameTagCategory(mood, "Mood");
    try ex.renameTagCategory(energy, "Drive");
    try testing.expectEqual(energy, try ex.getOrCreateTagCategory("Drive"));
    try testing.expectEqual(mood, try ex.getOrCreateTagCategory("Mood"));
}

/// Checks the tag tree against `want`: category names in order, each
/// followed by its tag names in order.
fn expectTagOrder(
    ex: *device_export.DeviceExport,
    want: []const struct { name: []const u8, names: []const []const u8 },
) !void {
    var tree = try ex.tags();
    defer tree.deinit();
    try testing.expectEqual(want.len, tree.categories.len);
    for (want, tree.categories) |w, category| {
        try testing.expectEqualStrings(w.name, category.name);
        try testing.expectEqual(w.names.len, category.tags.len);
        for (w.names, category.tags) |name, tag_row|
            try testing.expectEqualStrings(name, tag_row.name);
    }
}

fn tagCategoryIdByName(ex: *device_export.DeviceExport, name: []const u8) !device_export.TagCategoryId {
    var tree = try ex.tags();
    defer tree.deinit();
    for (tree.categories) |category| {
        if (std.mem.eql(u8, category.name, name)) return category.id;
    }
    return error.TestUnexpectedResult;
}

test "tags and categories can be moved among their siblings" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    {
        var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
        defer ex.deinit();
        const track = (try ex.addTrack(.{ .title = "a", .file_path = "/Contents/a.mp3" })).id;
        const mood = try ex.getOrCreateTagCategory("Mood");
        const energy = try ex.getOrCreateTagCategory("Energy");
        _ = try ex.getOrCreateTagCategory("Place");
        try tagTrack(&ex, track, mood, &.{ "Dark", "Warm", "Hazy" });
        try tagTrack(&ex, track, energy, &.{ "High", "Low" });

        try ex.moveTag(try tagIdByName(&ex, "Hazy"), 0);
        try ex.moveTagCategory(mood, 99);
        try testing.expectError(error.UnknownTag, ex.moveTag(.fromInt(999), 0));
        try expectTagOrder(&ex, &.{
            .{ .name = "Energy", .names = &.{ "High", "Low" } },
            .{ .name = "Place", .names = &.{} },
            .{ .name = "Mood", .names = &.{ "Hazy", "Dark", "Warm" } },
        });

        // New rows still land at the end of their siblings.
        try tagTrack(&ex, track, mood, &.{"Late"});
        _ = try ex.getOrCreateTagCategory("Last");
        try ex.save();
    }
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
        defer ex.deinit();
        try expectTagOrder(&ex, &.{
            .{ .name = "Energy", .names = &.{ "High", "Low" } },
            .{ .name = "Place", .names = &.{} },
            .{ .name = "Mood", .names = &.{ "Hazy", "Dark", "Warm", "Late" } },
            .{ .name = "Last", .names = &.{} },
        });
        // Saved rows move too.
        try ex.moveTag(try tagIdByName(&ex, "Late"), 1);
        try ex.moveTagCategory(try tagCategoryIdByName(&ex, "Last"), 0);
        try ex.save();
    }
    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex.deinit();
    try expectTagOrder(&ex, &.{
        .{ .name = "Last", .names = &.{} },
        .{ .name = "Energy", .names = &.{ "High", "Low" } },
        .{ .name = "Place", .names = &.{} },
        .{ .name = "Mood", .names = &.{ "Hazy", "Late", "Dark", "Warm" } },
    });

    // The OneLibrary tree carries the same positions.
    var ext = try openSavedExtDb(&tmp, io, alloc);
    defer ext.deinit();
    var rows = try collectExtRows(alloc, &ext);
    defer rows.deinit(alloc);
    try testing.expectEqual(@as(usize, 10), rows.tags.items.len);
    if (onelibrary.mode == .off) return;
    const lib = (try ex.oneLibrary()).?;
    try testing.expectEqual(rows.tags.items.len, lib.my_tags.len);
    for (rows.tags.items) |tag_row| {
        const mirrored = lib.byId(onelibrary.MyTag, tag_row.id).?;
        try testing.expectEqual(@as(i64, tag_row.position), mirrored.sequenceNo.?);
    }
}

/// Expects each category's tag positions to be dense: 0..n-1, none
/// shared.
fn expectDenseTagPositions(tags: []const *pdb.TagOrCategory) !void {
    for (tags) |tag_row| {
        if (tag_row.raw_is_category != 0) continue;
        var siblings: u32 = 0;
        for (tags) |other| {
            if (other.raw_is_category != 0 or other.parent_id != tag_row.parent_id) continue;
            siblings += 1;
            if (other.id != tag_row.id) try testing.expect(other.position != tag_row.position);
        }
        try testing.expect(tag_row.position < siblings);
    }
}

test "tags can be moved to another category" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var track: device_export.TrackId = undefined;
    var warm: device_export.TagId = undefined;
    var high: device_export.TagId = undefined;
    {
        var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
        defer ex.deinit();
        track = (try ex.addTrack(.{ .title = "a", .file_path = "/Contents/a.mp3" })).id;
        const mood = try ex.getOrCreateTagCategory("Mood");
        const energy = try ex.getOrCreateTagCategory("Energy");
        try tagTrack(&ex, track, mood, &.{ "Dark", "Warm", "Hazy" });
        try tagTrack(&ex, track, energy, &.{ "High", "Low" });
        _ = try ex.getOrCreateTag(energy, "Hazy");
        warm = try tagIdByName(&ex, "Warm");
        high = try tagIdByName(&ex, "High");

        // Rows that never saved move, both categories closing ranks.
        try ex.moveTagToCategory(warm, energy, 1);
        try expectTagOrder(&ex, &.{
            .{ .name = "Mood", .names = &.{ "Dark", "Hazy" } },
            .{ .name = "Energy", .names = &.{ "High", "Warm", "Low", "Hazy" } },
        });
        // A new tag lands after the one that moved in.
        _ = try ex.getOrCreateTag(energy, "Peak");

        try testing.expectError(error.UnknownTag, ex.moveTagToCategory(.fromInt(999), mood, 0));
        try testing.expectError(error.UnknownTagCategory, ex.moveTagToCategory(warm, .fromInt(999), 0));
        // A category is not a tag, nor a tag a category.
        try testing.expectError(error.NotATag, ex.moveTagToCategory(.fromInt(mood.int()), energy, 0));
        try testing.expectError(error.NotATagCategory, ex.moveTagToCategory(warm, .fromInt(high.int()), 0));
        // Energy already has a "Hazy"; the first in tree order is Mood's.
        const mood_hazy = try tagIdByName(&ex, "Hazy");
        try testing.expectError(error.DuplicateName, ex.moveTagToCategory(mood_hazy, energy, 0));

        // The name index followed: the old category's name is free
        // again, the new one's is taken.
        try testing.expectEqual(warm, try ex.getOrCreateTag(energy, "Warm"));
        try testing.expect(warm != try ex.getOrCreateTag(mood, "Warm"));
        try ex.save();
    }
    {
        var ext = try openSavedExtDb(&tmp, io, alloc);
        defer ext.deinit();
        var rows = try collectExtRows(alloc, &ext);
        defer rows.deinit(alloc);
        try expectDenseTagPositions(rows.tags.items);
    }
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
        defer ex.deinit();
        try expectTagOrder(&ex, &.{
            .{ .name = "Mood", .names = &.{ "Dark", "Hazy", "Warm" } },
            .{ .name = "Energy", .names = &.{ "High", "Warm", "Low", "Hazy", "Peak" } },
        });
        // The tag kept its id and its track.
        const carried = try ex.trackTagIds(alloc, track);
        defer alloc.free(carried);
        try testing.expect(std.mem.indexOfScalar(device_export.TagId, carried, warm) != null);

        // Saved rows move too; the category it already has is a plain
        // reorder, and a position past the end appends.
        const mood = try ex.getOrCreateTagCategory("Mood");
        try ex.moveTagToCategory(high, mood, 99);
        try ex.moveTagToCategory(high, mood, 0);
        // New tags land at the end of either category.
        try tagTrack(&ex, track, mood, &.{"Late"});
        _ = try ex.getOrCreateTag(try ex.getOrCreateTagCategory("Energy"), "Top");
        try ex.save();
    }
    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex.deinit();
    try expectTagOrder(&ex, &.{
        .{ .name = "Mood", .names = &.{ "High", "Dark", "Hazy", "Warm", "Late" } },
        .{ .name = "Energy", .names = &.{ "Warm", "Low", "Hazy", "Peak", "Top" } },
    });

    // The OneLibrary tree carries the same parents and positions.
    var ext = try openSavedExtDb(&tmp, io, alloc);
    defer ext.deinit();
    var rows = try collectExtRows(alloc, &ext);
    defer rows.deinit(alloc);
    try expectDenseTagPositions(rows.tags.items);
    if (onelibrary.mode == .off) return;
    const lib = (try ex.oneLibrary()).?;
    try testing.expectEqual(rows.tags.items.len, lib.my_tags.len);
    for (rows.tags.items) |tag_row| {
        const mirrored = lib.byId(onelibrary.MyTag, tag_row.id).?;
        try testing.expectEqual(@as(i64, tag_row.position), mirrored.sequenceNo.?);
        try testing.expectEqual(@as(i64, tag_row.parent_id), mirrored.myTag_id_parent.?);
    }
}

test "tag reads list categories, tags, and a track's tags" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var mood: device_export.TagCategoryId = undefined;
    var id1: device_export.TrackId = undefined;
    {
        var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
        defer ex.deinit();
        id1 = (try ex.addTrack(.{ .title = "a", .file_path = "/Contents/a.mp3" })).id;
        const id2 = (try ex.addTrack(.{ .title = "b", .file_path = "/Contents/b.mp3" })).id;

        var empty = try ex.tags();
        try testing.expectEqual(@as(usize, 0), empty.categories.len);
        empty.deinit();

        const genre = try ex.getOrCreateTagCategory("Genre");
        mood = try ex.getOrCreateTagCategory("Mood");
        try tagTrack(&ex, id1, genre, &.{ "Techno", "Dub" });
        try tagTrack(&ex, id2, genre, &.{"Dub"});
        try tagTrack(&ex, id1, mood, &.{"Dark"});
        // A repeated name adds nothing.
        try tagTrack(&ex, id1, mood, &.{"Dark"});

        // Before and after the save, the reads agree.
        for (0..2) |pass| {
            var tree = try ex.tags();
            defer tree.deinit();
            try testing.expectEqual(@as(usize, 2), tree.categories.len);
            try testing.expectEqual(genre, tree.categories[0].id);
            try testing.expectEqualStrings("Genre", tree.categories[0].name);
            try testing.expectEqual(@as(usize, 2), tree.categories[0].tags.len);
            try testing.expectEqualStrings("Techno", tree.categories[0].tags[0].name);
            try testing.expectEqualStrings("Dub", tree.categories[0].tags[1].name);
            try testing.expectEqual(mood, tree.categories[1].id);
            try testing.expectEqualStrings("Dark", tree.categories[1].tags[0].name);

            const tags1 = try ex.trackTagIds(alloc, id1);
            defer alloc.free(tags1);
            try testing.expectEqualSlices(device_export.TagId, &.{
                tree.categories[0].tags[0].id,
                tree.categories[0].tags[1].id,
                tree.categories[1].tags[0].id,
            }, tags1);
            const tags2 = try ex.trackTagIds(alloc, id2);
            defer alloc.free(tags2);
            try testing.expectEqualSlices(device_export.TagId, &.{tree.categories[0].tags[1].id}, tags2);
            try testing.expectError(error.UnknownTrack, ex.trackTagIds(alloc, .fromInt(999)));

            if (pass == 0) try ex.save();
        }
    }

    // A reopened export finds its categories by name and tags under them.
    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex.deinit();
    var tree = try ex.tags();
    defer tree.deinit();
    try testing.expectEqualStrings("Mood", tree.categories[1].name);
    try testing.expectEqual(mood, tree.categories[1].id);
    try tagTrack(&ex, id1, tree.categories[1].id, &.{"Warm"});
    var after = try ex.tags();
    defer after.deinit();
    try testing.expectEqual(@as(usize, 2), after.categories.len);
    try testing.expectEqualStrings("Warm", after.categories[1].tags[1].name);
}

test "tag reads leave exportExt.pdb unwritten" {
    const alloc = testing.allocator;
    const io = testing.io;

    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
        defer alloc.free(tmp_path);

        var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
        defer ex.deinit();
        const id = (try ex.addTrack(.{ .title = "a", .file_path = "/Contents/a.mp3" })).id;
        var tree = try ex.tags();
        tree.deinit();
        alloc.free(try ex.trackTagIds(alloc, id));
        try ex.save();
        try testing.expectError(
            error.FileNotFound,
            tmp.dir.access(io, "PIONEER/rekordbox/exportExt.pdb", .{}),
        );
    }

    if (onelibrary.mode == .off) return;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);
    // The with_anlz export without its exportExt.pdb: the 28-row tag
    // tree lives only on the OL side.
    for ([_][]const u8{ "export.pdb", "exportLibrary.db" }) |file| {
        const sub = try std.fmt.allocPrint(alloc, "PIONEER/rekordbox/{s}", .{file});
        defer alloc.free(sub);
        try copyFixtureFile(&tmp, io, alloc, "with_anlz", sub);
    }
    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex.deinit();

    var tree = try ex.tags();
    defer tree.deinit();
    var rows: usize = tree.categories.len;
    var genre: ?device_export.TagCategory = null;
    for (tree.categories) |category| {
        rows += category.tags.len;
        if (category.id.int() == 1) genre = category;
    }
    try testing.expectEqual(@as(usize, 28), rows);
    try testing.expectEqualStrings("Genre", genre.?.name);
    var acid_house = false;
    for (genre.?.tags) |tag| {
        if (std.mem.eql(u8, tag.name, "Acid House")) {
            acid_house = true;
            try testing.expectEqual(@as(u32, 4275955888), tag.id.int());
        }
    }
    try testing.expect(acid_house);

    try ex.save();
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.access(io, "PIONEER/rekordbox/exportExt.pdb", .{}),
    );
}

/// Tags `track` with the tags of `category` named `names`, creating the
/// ones the category lacks.
fn tagTrack(
    ex: *device_export.DeviceExport,
    track: device_export.TrackId,
    category: device_export.TagCategoryId,
    names: []const []const u8,
) !void {
    var ids: [8]device_export.TagId = undefined;
    for (names, ids[0..names.len]) |name, *id| id.* = try ex.getOrCreateTag(category, name);
    try ex.addTagsToTrack(track, ids[0..names.len]);
}

fn tagIdByName(ex: *device_export.DeviceExport, name: []const u8) !device_export.TagId {
    var tree = try ex.tags();
    defer tree.deinit();
    for (tree.categories) |category| {
        for (category.tags) |tag| {
            if (std.mem.eql(u8, tag.name, name)) return tag.id;
        }
    }
    return error.TestUnexpectedResult;
}

fn expectTrackTags(
    ex: *device_export.DeviceExport,
    track: device_export.TrackId,
    want: []const device_export.TagId,
) !void {
    const got = try ex.trackTagIds(testing.allocator, track);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(device_export.TagId, want, got);
}

test "tags can be taken off a track" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var t1: device_export.TrackId = undefined;
    var t2: device_export.TrackId = undefined;
    var category: device_export.TagCategoryId = undefined;
    {
        var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
        defer ex.deinit();
        t1 = (try ex.addTrack(.{ .title = "one", .file_path = "/Contents/one.mp3" })).id;
        t2 = (try ex.addTrack(.{ .title = "two", .file_path = "/Contents/two.mp3" })).id;

        // Nothing to remove leaves the tag database unwritten.
        try ex.removeTagsFromTrack(t1, &.{.fromInt(999)});
        try ex.save();
        try testing.expectError(
            error.FileNotFound,
            tmp.dir.access(io, "PIONEER/rekordbox/exportExt.pdb", .{}),
        );

        category = try ex.getOrCreateTagCategory("Mood");
        try tagTrack(&ex, t1, category, &.{ "Warm", "Vocal", "Dark" });
        try tagTrack(&ex, t1, category, &.{"Dark"});
        try tagTrack(&ex, t2, category, &.{"Warm"});
        try ex.save();
    }
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
        defer ex.deinit();
        const warm = try tagIdByName(&ex, "Warm");
        const vocal = try tagIdByName(&ex, "Vocal");
        const dark = try tagIdByName(&ex, "Dark");

        try testing.expectError(error.UnknownTrack, ex.removeTagsFromTrack(.fromInt(888), &.{warm}));
        try ex.removeTagsFromTrack(t1, &.{ warm, dark, .fromInt(999) });
        try expectTrackTags(&ex, t1, &.{vocal});
        try expectTrackTags(&ex, t2, &.{warm});

        // Removed and added again, the junction survives the save.
        try tagTrack(&ex, t1, category, &.{"Warm"});
        try expectTrackTags(&ex, t1, &.{ vocal, warm });
        try ex.save();
    }
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
        defer ex.deinit();
        const warm = try tagIdByName(&ex, "Warm");
        const vocal = try tagIdByName(&ex, "Vocal");
        _ = try tagIdByName(&ex, "Dark");
        try expectTrackTags(&ex, t1, &.{ vocal, warm });
        try expectTrackTags(&ex, t2, &.{warm});
    }
    {
        var ext = try openSavedExtDb(&tmp, io, alloc);
        defer ext.deinit();
        var rows = try collectExtRows(alloc, &ext);
        defer rows.deinit(alloc);
        try testing.expectEqual(@as(usize, 4), rows.tags.items.len);
        try testing.expectEqual(@as(usize, 3), rows.track_tags.items.len);
    }

    if (onelibrary.mode == .off) return;
    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();
    try testing.expectEqual(@as(usize, 4), lib.my_tags.len);
    try testing.expectEqual(@as(usize, 3), lib.my_tag_contents.len);
}

test "OL-only roots take tags off a track" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyFixtureOlDb(&tmp, io, alloc);

    const track = device_export.TrackId.fromInt(1);
    var category: device_export.TagCategoryId = undefined;
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
        defer ex.deinit();
        category = try ex.getOrCreateTagCategory("Mood");
        try tagTrack(&ex, track, category, &.{ "Warm", "Hazy" });
        const hazy = try tagIdByName(&ex, "Hazy");
        const warm = try tagIdByName(&ex, "Warm");
        try testing.expectError(error.UnknownTrack, ex.removeTagsFromTrack(.fromInt(888_888), &.{hazy}));
        // A junction that never saved.
        try ex.removeTagsFromTrack(track, &.{hazy});
        try expectTrackTags(&ex, track, &.{warm});
        try tagTrack(&ex, track, category, &.{"Hazy"});
        try ex.save();
    }
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
        defer ex.deinit();
        const hazy = try tagIdByName(&ex, "Hazy");
        const warm = try tagIdByName(&ex, "Warm");
        try expectTrackTags(&ex, track, &.{ warm, hazy });

        // Junctions on disk: one goes, one goes and comes back.
        try ex.removeTagsFromTrack(track, &.{ warm, hazy });
        try expectTrackTags(&ex, track, &.{});
        try tagTrack(&ex, track, category, &.{"Warm"});
        try expectTrackTags(&ex, track, &.{warm});
        try ex.save();
    }
    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    try expectTrackTags(&ex, track, &.{try tagIdByName(&ex, "Warm")});
    _ = try tagIdByName(&ex, "Hazy");
    try testing.expectEqual(@as(usize, 1), (try ex.oneLibrary()).?.my_tag_contents.len);
}

fn expectTagLabels(
    ex: *device_export.DeviceExport,
    category: device_export.TagCategoryId,
    want_name: []const u8,
    want: []const []const u8,
) !void {
    var tree = try ex.tags();
    defer tree.deinit();
    for (tree.categories) |c| {
        if (c.id != category) continue;
        try testing.expectEqualStrings(want_name, c.name);
        try testing.expectEqual(want.len, c.tags.len);
        for (want, c.tags) |name, tag| try testing.expectEqualStrings(name, tag.name);
        return;
    }
    return error.TestUnexpectedResult;
}

test "tags can be created before any track carries them" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var category: device_export.TagCategoryId = undefined;
    var warm: device_export.TagId = undefined;
    var dark: device_export.TagId = undefined;
    {
        var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
        defer ex.deinit();
        category = try ex.getOrCreateTagCategory("Mood");
        warm = try ex.getOrCreateTag(category, "Warm");
        dark = try ex.getOrCreateTag(category, "Dark");
        try testing.expect(warm != dark);
        try testing.expectEqual(warm, try ex.getOrCreateTag(category, "Warm"));
        try testing.expectError(error.UnknownTagCategory, ex.getOrCreateTag(.fromInt(999), "x"));
        // A tag is not a category.
        try testing.expectError(error.NotATagCategory, ex.getOrCreateTag(.fromInt(warm.int()), "x"));
        try expectTagLabels(&ex, category, "Mood", &.{ "Warm", "Dark" });
        try ex.save();
    }

    // An atomic write replaces the file, so the inode tells a rewrite
    // from an untouched file even when the bytes come out the same.
    const ext_before = try tmp.dir.statFile(io, "PIONEER/rekordbox/exportExt.pdb", .{});
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
        defer ex.deinit();
        try expectTagLabels(&ex, category, "Mood", &.{ "Warm", "Dark" });
        // Finding an existing tag queues no write.
        try testing.expectEqual(dark, try ex.getOrCreateTag(category, "Dark"));
        try ex.save();
        const ext_after = try tmp.dir.statFile(io, "PIONEER/rekordbox/exportExt.pdb", .{});
        try testing.expectEqual(ext_before.inode, ext_after.inode);

        // Tagging by name resolves to the tag created up front.
        const track = (try ex.addTrack(.{ .title = "one", .file_path = "/Contents/one.mp3" })).id;
        try tagTrack(&ex, track, category, &.{"Warm"});
        try expectTrackTags(&ex, track, &.{warm});
        try expectTagLabels(&ex, category, "Mood", &.{ "Warm", "Dark" });
    }

    if (onelibrary.mode == .off) return;
    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex.deinit();
    const lib = (try ex.oneLibrary()).?;
    try testing.expectEqual(@as(usize, 3), lib.my_tags.len);
    try testing.expectEqualStrings("Dark", lib.byId(onelibrary.MyTag, dark.int()).?.name.?);
    try testing.expectEqual(@as(i64, category.int()), lib.byId(onelibrary.MyTag, dark.int()).?.myTag_id_parent.?);
    try testing.expectEqual(@as(usize, 0), lib.my_tag_contents.len);
}

test "OL-only roots create tags before any track carries them" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyFixtureOlDb(&tmp, io, alloc);

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    const pairs_before = (try ex.oneLibrary()).?.my_tag_contents.len;
    const category = try ex.getOrCreateTagCategory("Mood");
    const warm = try ex.getOrCreateTag(category, "Warm");
    try testing.expectEqual(warm, try ex.getOrCreateTag(category, "Warm"));
    try ex.save();

    try expectTagLabels(&ex, category, "Mood", &.{"Warm"});
    const lib = (try ex.oneLibrary()).?;
    try testing.expectEqualStrings("Warm", lib.byId(onelibrary.MyTag, warm.int()).?.name.?);
    try testing.expectEqual(@as(i64, category.int()), lib.byId(onelibrary.MyTag, warm.int()).?.myTag_id_parent.?);
    try testing.expectEqual(pairs_before, lib.my_tag_contents.len);
}

test "tags and categories can be renamed" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var track: device_export.TrackId = undefined;
    var category: device_export.TagCategoryId = undefined;
    var warm: device_export.TagId = undefined;
    var dark: device_export.TagId = undefined;
    {
        var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
        defer ex.deinit();
        track = (try ex.addTrack(.{ .title = "one", .file_path = "/Contents/one.mp3" })).id;
        category = try ex.getOrCreateTagCategory("Mood");
        try tagTrack(&ex, track, category, &.{ "Warm", "Dark" });
        warm = try tagIdByName(&ex, "Warm");
        dark = try tagIdByName(&ex, "Dark");

        // Rows that never saved rename and read back at once.
        try ex.renameTag(warm, "Hot");
        try ex.renameTagCategory(category, "Feel");
        try expectTagLabels(&ex, category, "Feel", &.{ "Hot", "Dark" });
        try testing.expectError(error.DuplicateName, ex.renameTag(dark, "Hot"));
        try ex.renameTag(warm, "Hot");
        try testing.expectError(error.UnknownTag, ex.renameTag(.fromInt(999), "x"));
        try ex.save();
    }
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
        defer ex.deinit();
        try expectTagLabels(&ex, category, "Feel", &.{ "Hot", "Dark" });
        try expectTrackTags(&ex, track, &.{ warm, dark });

        // Rows read from disk, the new name longer than the old.
        try ex.renameTag(warm, "Hotter than before");
        try ex.renameTagCategory(category, "A longer category name");
        try testing.expectError(error.DuplicateName, ex.renameTag(dark, "Hotter than before"));
        // The new name dedups; the old one is free again.
        try tagTrack(&ex, track, category, &.{ "Hotter than before", "Hot" });
        try expectTagLabels(&ex, category, "A longer category name", &.{ "Hotter than before", "Dark", "Hot" });
        try ex.save();
    }
    var hot: device_export.TagId = undefined;
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
        defer ex.deinit();
        try expectTagLabels(&ex, category, "A longer category name", &.{ "Hotter than before", "Dark", "Hot" });
        try testing.expectEqual(warm, try tagIdByName(&ex, "Hotter than before"));
        hot = try tagIdByName(&ex, "Hot");
        try expectTrackTags(&ex, track, &.{ warm, dark, hot });
    }

    if (onelibrary.mode == .off) return;
    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();
    try testing.expectEqual(@as(usize, 4), lib.my_tags.len);
    try testing.expectEqualStrings("A longer category name", lib.byId(onelibrary.MyTag, category.int()).?.name.?);
    try testing.expectEqualStrings("Hotter than before", lib.byId(onelibrary.MyTag, warm.int()).?.name.?);
    try testing.expectEqualStrings("Dark", lib.byId(onelibrary.MyTag, dark.int()).?.name.?);
    try testing.expectEqualStrings("Hot", lib.byId(onelibrary.MyTag, hot.int()).?.name.?);
    try testing.expectEqual(@as(i64, category.int()), lib.byId(onelibrary.MyTag, warm.int()).?.myTag_id_parent.?);
}

test "OL-only roots rename tags" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyFixtureOlDb(&tmp, io, alloc);

    // The fixture's own tree: category 1 "Genre" holds "Techno" and "Trap".
    const genre = device_export.TagCategoryId.fromInt(1);
    var techno: device_export.TagId = undefined;
    var fresh: device_export.TagId = undefined;
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
        defer ex.deinit();
        techno = try tagIdByName(&ex, "Techno");
        const trap = try tagIdByName(&ex, "Trap");
        try ex.renameTag(techno, "Tekno");
        try ex.renameTagCategory(genre, "Style");
        try testing.expectError(error.DuplicateName, ex.renameTag(trap, "Tekno"));

        try tagTrack(&ex, .fromInt(1), genre, &.{"Gabber"});
        fresh = try tagIdByName(&ex, "Gabber");
        try ex.renameTag(fresh, "Hardcore");
        try testing.expectEqual(techno, try tagIdByName(&ex, "Tekno"));
        try testing.expectEqual(fresh, try tagIdByName(&ex, "Hardcore"));
        try ex.save();
    }
    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    try testing.expectEqual(techno, try tagIdByName(&ex, "Tekno"));
    try testing.expectEqual(fresh, try tagIdByName(&ex, "Hardcore"));
    try testing.expectError(error.TestUnexpectedResult, tagIdByName(&ex, "Techno"));
    const lib = (try ex.oneLibrary()).?;
    try testing.expectEqualStrings("Style", lib.byId(onelibrary.MyTag, 1).?.name.?);
    try testing.expectEqualStrings("Tekno", lib.byId(onelibrary.MyTag, techno.int()).?.name.?);
    try testing.expectEqualStrings("Hardcore", lib.byId(onelibrary.MyTag, fresh.int()).?.name.?);
    try testing.expectEqual(@as(usize, 29), lib.my_tags.len);
    try expectTrackTags(&ex, .fromInt(1), &.{fresh});
}

test "tags and categories can be removed" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var t1: device_export.TrackId = undefined;
    var t2: device_export.TrackId = undefined;
    var mood: device_export.TagCategoryId = undefined;
    var energy: device_export.TagCategoryId = undefined;
    {
        var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
        defer ex.deinit();
        t1 = (try ex.addTrack(.{ .title = "one", .file_path = "/Contents/one.mp3" })).id;
        t2 = (try ex.addTrack(.{ .title = "two", .file_path = "/Contents/two.mp3" })).id;
        mood = try ex.getOrCreateTagCategory("Mood");
        energy = try ex.getOrCreateTagCategory("Energy");
        try tagTrack(&ex, t1, mood, &.{ "Warm", "Dark" });
        try tagTrack(&ex, t2, mood, &.{"Warm"});
        try tagTrack(&ex, t1, energy, &.{ "High", "Low" });
        try ex.save();
    }
    var warm_again: device_export.TagId = undefined;
    var dark: device_export.TagId = undefined;
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
        defer ex.deinit();
        const warm = try tagIdByName(&ex, "Warm");
        dark = try tagIdByName(&ex, "Dark");
        const high = try tagIdByName(&ex, "High");
        const low = try tagIdByName(&ex, "Low");

        // A tag leaves every track that carried it.
        try ex.removeTag(warm);
        try expectTagLabels(&ex, mood, "Mood", &.{"Dark"});
        try expectTrackTags(&ex, t1, &.{ dark, high, low });
        try expectTrackTags(&ex, t2, &.{});
        try testing.expectError(error.UnknownTag, ex.removeTag(warm));
        try testing.expectError(error.UnknownTag, ex.renameTag(warm, "x"));

        // Its name is free again, under a new id.
        try tagTrack(&ex, t2, mood, &.{"Warm"});
        warm_again = try tagIdByName(&ex, "Warm");
        try testing.expect(warm_again != warm);

        // A category takes its tags along.
        try ex.removeTagCategory(energy);
        try expectTrackTags(&ex, t1, &.{dark});
        try testing.expectError(error.UnknownTagCategory, ex.getOrCreateTag(energy, "High"));
        try testing.expectError(error.TestUnexpectedResult, tagIdByName(&ex, "High"));

        // So does one that never saved.
        const unsaved = try ex.getOrCreateTagCategory("Unsaved");
        try tagTrack(&ex, t1, unsaved, &.{"Gone"});
        try ex.removeTagCategory(unsaved);
        try expectTrackTags(&ex, t1, &.{dark});
        try ex.save();
    }
    {
        // Nothing comes back on reopen.
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
        defer ex.deinit();
        var tree = try ex.tags();
        defer tree.deinit();
        try testing.expectEqual(@as(usize, 1), tree.categories.len);
        try expectTagLabels(&ex, mood, "Mood", &.{ "Dark", "Warm" });
        try expectTrackTags(&ex, t1, &.{dark});
        try expectTrackTags(&ex, t2, &.{warm_again});
    }
    {
        var ext = try openSavedExtDb(&tmp, io, alloc);
        defer ext.deinit();
        var rows = try collectExtRows(alloc, &ext);
        defer rows.deinit(alloc);
        try testing.expectEqual(@as(usize, 3), rows.tags.items.len);
        try testing.expectEqual(@as(usize, 2), rows.track_tags.items.len);
    }

    if (onelibrary.mode == .off) return;
    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();
    try testing.expectEqual(@as(usize, 3), lib.my_tags.len);
    try testing.expectEqual(@as(usize, 2), lib.my_tag_contents.len);
    try testing.expect(lib.byId(onelibrary.MyTag, energy.int()) == null);
}

test "OL-only roots remove tags" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyFixtureOlDb(&tmp, io, alloc);

    // The fixture's own tree: 4 categories and 24 tags, 8 of them under
    // category 2 "Components".
    const track = device_export.TrackId.fromInt(1);
    const genre = device_export.TagCategoryId.fromInt(1);
    const components = device_export.TagCategoryId.fromInt(2);
    var trap: device_export.TagId = undefined;
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
        defer ex.deinit();
        trap = try tagIdByName(&ex, "Trap");
        try tagTrack(&ex, track, genre, &.{ "Techno", "Trap" });
        try tagTrack(&ex, track, components, &.{"Piano"});
        try ex.save();
    }
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
        defer ex.deinit();
        const techno = try tagIdByName(&ex, "Techno");
        try ex.removeTag(techno);
        try ex.removeTagCategory(components);
        try expectTrackTags(&ex, track, &.{trap});
        try testing.expectError(error.TestUnexpectedResult, tagIdByName(&ex, "Piano"));
        try testing.expectError(error.UnknownTagCategory, ex.removeTagCategory(components));

        try tagTrack(&ex, track, genre, &.{"Gabber"});
        try ex.removeTag(try tagIdByName(&ex, "Gabber"));
        try expectTrackTags(&ex, track, &.{trap});
        try ex.save();
    }
    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    try expectTrackTags(&ex, track, &.{trap});
    try testing.expectError(error.TestUnexpectedResult, tagIdByName(&ex, "Techno"));
    try testing.expectError(error.TestUnexpectedResult, tagIdByName(&ex, "Piano"));
    var tree = try ex.tags();
    defer tree.deinit();
    try testing.expectEqual(@as(usize, 3), tree.categories.len);
    const lib = (try ex.oneLibrary()).?;
    try testing.expectEqual(@as(usize, 18), lib.my_tags.len);
    try testing.expectEqual(@as(usize, 1), lib.my_tag_contents.len);
}

test "add tags rejects unknown track" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    const cat = try ex.getOrCreateTagCategory("My Tags");
    const tag = try ex.getOrCreateTag(cat, "x");
    try testing.expectError(error.UnknownTrack, ex.addTagsToTrack(.fromInt(999), &.{tag}));
}

test "add tags rejects an id that is not a tag" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    const id = (try ex.addTrack(.{
        .title = "a",
        .filename = "a.mp3",
        .file_path = "/Contents/a.mp3",
    })).id;

    // An export with no tag database knows no tag.
    try testing.expectError(error.UnknownTag, ex.addTagsToTrack(id, &.{.fromInt(999)}));

    const cat = try ex.getOrCreateTagCategory("My Tags");
    const warm = try ex.getOrCreateTag(cat, "Warm");

    try testing.expectError(error.UnknownTag, ex.addTagsToTrack(id, &.{.fromInt(999)}));
    try testing.expectError(error.NotATag, ex.addTagsToTrack(id, &.{.fromInt(cat.int())}));
    // One bad id fails the call before the tags ahead of it land.
    try testing.expectError(error.UnknownTag, ex.addTagsToTrack(id, &.{ warm, .fromInt(999) }));
    try testing.expectError(error.NotATag, ex.addTagsToTrack(id, &.{ warm, .fromInt(cat.int()) }));
    try expectTrackTags(&ex, id, &.{});
    // The track is validated first.
    try testing.expectError(error.UnknownTrack, ex.addTagsToTrack(.fromInt(888), &.{.fromInt(999)}));

    try ex.addTagsToTrack(id, &.{});
    try expectTrackTags(&ex, id, &.{});
    try ex.addTagsToTrack(id, &.{warm});
    try expectTrackTags(&ex, id, &.{warm});
}

test "tag and category methods reject an id of the other kind" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), root, .{});
    defer ex.deinit();

    // An export with no tag database knows neither kind.
    try testing.expectError(error.UnknownTag, ex.renameTag(.fromInt(1), "x"));
    try testing.expectError(error.UnknownTagCategory, ex.renameTagCategory(.fromInt(1), "x"));
    try testing.expectError(error.UnknownTagCategory, ex.moveTagCategory(.fromInt(1), 0));
    try testing.expectError(error.UnknownTagCategory, ex.removeTagCategory(.fromInt(1)));

    const mood = try ex.getOrCreateTagCategory("Mood");
    _ = try ex.getOrCreateTagCategory("Energy");
    const dark = try ex.getOrCreateTag(mood, "Dark");
    _ = try ex.getOrCreateTag(mood, "Warm");
    const mood_as_tag = device_export.TagId.fromInt(mood.int());
    const dark_as_category = device_export.TagCategoryId.fromInt(dark.int());

    try testing.expectError(error.NotATag, ex.renameTag(mood_as_tag, "x"));
    try testing.expectError(error.NotATag, ex.moveTag(mood_as_tag, 1));
    try testing.expectError(error.NotATag, ex.removeTag(mood_as_tag));
    try testing.expectError(error.NotATagCategory, ex.renameTagCategory(dark_as_category, "x"));
    try testing.expectError(error.NotATagCategory, ex.moveTagCategory(dark_as_category, 1));
    try testing.expectError(error.NotATagCategory, ex.removeTagCategory(dark_as_category));

    try testing.expectError(error.UnknownTag, ex.renameTag(.fromInt(999), "x"));
    try testing.expectError(error.UnknownTag, ex.moveTag(.fromInt(999), 0));
    try testing.expectError(error.UnknownTag, ex.removeTag(.fromInt(999)));
    try testing.expectError(error.UnknownTagCategory, ex.renameTagCategory(.fromInt(999), "x"));
    try testing.expectError(error.UnknownTagCategory, ex.moveTagCategory(.fromInt(999), 0));
    try testing.expectError(error.UnknownTagCategory, ex.removeTagCategory(.fromInt(999)));

    // None of it changed the tree.
    try expectTagOrder(&ex, &.{
        .{ .name = "Mood", .names = &.{ "Dark", "Warm" } },
        .{ .name = "Energy", .names = &.{} },
    });
}

test "a saved tag put on another track lands at save" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);

    var first: device_export.TrackId = undefined;
    var second: device_export.TrackId = undefined;
    {
        var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), root, .{});
        defer ex.deinit();
        first = (try ex.addTrack(.{ .title = "a", .filename = "a.mp3", .file_path = "/Contents/a.mp3" })).id;
        second = (try ex.addTrack(.{ .title = "b", .filename = "b.mp3", .file_path = "/Contents/b.mp3" })).id;
        const category = try ex.getOrCreateTagCategory("Mood");
        try tagTrack(&ex, first, category, &.{"Warm"});
        try ex.save();
    }
    {
        // Nothing else in this session touches the tag database.
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
        defer ex.deinit();
        try ex.addTagsToTrack(second, &.{try tagIdByName(&ex, "Warm")});
        try ex.save();
    }
    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    const warm = try tagIdByName(&ex, "Warm");
    try expectTrackTags(&ex, first, &.{warm});
    try expectTrackTags(&ex, second, &.{warm});
}

test "tag calls reject an empty name" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    try testing.expectError(error.EmptyName, ex.getOrCreateTagCategory(""));
    const cat = try ex.getOrCreateTagCategory("My Tags");
    try testing.expectError(error.EmptyName, ex.getOrCreateTag(cat, ""));
    const warm = try ex.getOrCreateTag(cat, "Warm");
    try testing.expectError(error.EmptyName, ex.renameTag(warm, ""));
    try testing.expectError(error.EmptyName, ex.renameTagCategory(cat, ""));
    try ex.save();

    try expectTagOrder(&ex, &.{.{ .name = "My Tags", .names = &.{"Warm"} }});
    var ext = try openSavedExtDb(&tmp, io, alloc);
    defer ext.deinit();
    var rows = try collectExtRows(alloc, &ext);
    defer rows.deinit(alloc);
    try testing.expectEqual(@as(usize, 2), rows.tags.items.len);
    try testing.expectEqual(@as(usize, 0), rows.track_tags.items.len);
}

test "open preserves existing tags" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    {
        var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
        defer ex.deinit();
        const id = (try ex.addTrack(.{
            .title = "a",
            .filename = "a.mp3",
            .file_path = "/Contents/a.mp3",
        })).id;
        const cat = try ex.getOrCreateTagCategory("My Tags");
        try tagTrack(&ex, id, cat, &.{ "Techno", "Dub" });
        try ex.save();
    }

    // Reopen and append a new leaf under the existing category (id 1,
    // remembered from the first session — the foreign-key check passing
    // at all is the assertion that the tag state was recovered) plus a
    // brand-new category. The leaf call runs first, so the opened tag
    // database must load before the category key is even checked.
    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex.deinit();
    const id = (try ex.addTrack(.{
        .title = "a",
        .filename = "a.mp3",
        .file_path = "/Contents/a.mp3",
    })).id;
    try tagTrack(&ex, id, .fromInt(1), &.{"House"});
    const cat2 = try ex.getOrCreateTagCategory("Mood");
    try tagTrack(&ex, id, cat2, &.{"Dark"});
    try ex.save();

    var ext = try openSavedExtDb(&tmp, io, alloc);
    defer ext.deinit();
    var rows = try collectExtRows(alloc, &ext);
    defer rows.deinit(alloc);

    // Two categories, no duplicates.
    var categories = std.ArrayList(*pdb.TagOrCategory).empty;
    defer categories.deinit(alloc);
    var leaves = std.ArrayList(*pdb.TagOrCategory).empty;
    defer leaves.deinit(alloc);
    for (rows.tags.items) |tag| {
        if (tag.raw_is_category != 0) {
            try categories.append(alloc, tag);
        } else {
            try leaves.append(alloc, tag);
        }
    }
    try testing.expectEqual(@as(usize, 2), categories.items.len);
    for ([_][]const u8{ "My Tags", "Mood" }) |want| {
        var found = false;
        for (categories.items) |category| {
            const name = try category.offsets.inner.name.utf8(alloc);
            defer alloc.free(name);
            if (std.mem.eql(u8, name, want)) found = true;
        }
        try testing.expect(found);
    }

    // The original leaves survive unduplicated; the new ones landed.
    try testing.expectEqual(@as(usize, 4), leaves.items.len);
    for ([_][]const u8{ "Techno", "Dub", "House", "Dark" }) |want| {
        var count: usize = 0;
        for (leaves.items) |leaf| {
            const name = try leaf.offsets.inner.name.utf8(alloc);
            defer alloc.free(name);
            if (std.mem.eql(u8, name, want)) count += 1;
        }
        try testing.expectEqual(@as(usize, 1), count);
    }

    // 2 junctions from the first session + House + Dark.
    try testing.expectEqual(@as(usize, 4), rows.track_tags.items.len);

    // No two Tag rows share an id or an index_shift (a collision would
    // mean a counter wasn't recovered).
    var ids: [6]u32 = undefined;
    var shifts: [6]u16 = undefined;
    for (rows.tags.items, 0..) |tag, i| {
        ids[i] = tag.id;
        shifts[i] = tag.index_shift;
    }
    std.mem.sort(u32, &ids, {}, std.sort.asc(u32));
    for (ids[1..], 0..) |value, i| try testing.expect(value != ids[i]);
    std.mem.sort(u16, &shifts, {}, std.sort.asc(u16));
    for (shifts[1..], 0..) |value, i| try testing.expect(value != shifts[i]);
}

test "tag calls bridge a myTag tree with no exportExt.pdb" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    // The with_anlz export without its exportExt.pdb: the same databases
    // and tracks, the 28-row tag tree only on the OL side.
    for ([_][]const u8{ "export.pdb", "exportLibrary.db" }) |file| {
        const sub = try std.fmt.allocPrint(alloc, "PIONEER/rekordbox/{s}", .{file});
        defer alloc.free(sub);
        try copyFixtureFile(&tmp, io, alloc, "with_anlz", sub);
    }

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex.deinit();

    var rec = (try ex.trackByPath(with_anlz_tracks[0].audio_path)).?;
    defer rec.deinit();
    const track = rec.view.id;

    // Category 1 ("Genre") exists only in the OL tree; the FK check and
    // the "Acid House" leaf's dedup both resolve through the bridge —
    // no duplicate leaf, the junction carries the OL row's own id.
    try tagTrack(&ex, track, .fromInt(1), &.{"Acid House"});
    // A name the tree lacks mints past every OL id (the fixture's max
    // is Acid House's 4275955888) and mirrors back into the OL side.
    try tagTrack(&ex, track, .fromInt(1), &.{"Fresh"});
    try ex.save();

    // The tag database materialized the whole OL tree plus the new leaf.
    var ext = try openSavedExtDb(&tmp, io, alloc);
    defer ext.deinit();
    var rows = try collectExtRows(alloc, &ext);
    defer rows.deinit(alloc);
    try testing.expectEqual(@as(usize, 29), rows.tags.items.len);
    try testing.expectEqual(@as(usize, 2), rows.track_tags.items.len);

    var acid_house_id: ?u32 = null;
    var fresh_id: ?u32 = null;
    for (rows.tags.items) |tag| {
        if (tag.raw_is_category != 0) continue;
        const name = try tag.offsets.inner.name.utf8(alloc);
        defer alloc.free(name);
        if (std.mem.eql(u8, name, "Acid House")) acid_house_id = tag.id;
        if (std.mem.eql(u8, name, "Fresh")) fresh_id = tag.id;
    }
    try testing.expectEqual(@as(u32, 4275955888), acid_house_id.?);
    try testing.expectEqual(@as(u32, 4275955889), fresh_id.?);
    for (rows.track_tags.items) |tt| {
        try testing.expectEqual(track.int(), tt.track_id);
        try testing.expect(tt.tag_id == acid_house_id.? or tt.tag_id == fresh_id.?);
    }

    // The OL side gained only the new leaf and the two junctions — the
    // 28 bridged rows are the ones already on disk.
    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();
    try testing.expectEqual(@as(usize, 29), lib.my_tags.len);
    try testing.expectEqual(@as(usize, 2), lib.my_tag_contents.len);
    try testing.expectEqual(@as(?i64, 1), lib.byId(onelibrary.MyTag, 4275955889).?.myTag_id_parent);
}

test "a lockstep myTag tree bridges without duplicating" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    // The full with_anlz export: the ext pdb and the OL db carry the
    // same 28 tags under the same ids (the lockstep the bridge assumes).
    for ([_][]const u8{ "export.pdb", "exportLibrary.db", "exportExt.pdb" }) |file| {
        const sub = try std.fmt.allocPrint(alloc, "PIONEER/rekordbox/{s}", .{file});
        defer alloc.free(sub);
        try copyFixtureFile(&tmp, io, alloc, "with_anlz", sub);
    }

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex.deinit();

    var rec = (try ex.trackByPath(with_anlz_tracks[0].audio_path)).?;
    defer rec.deinit();
    const track = rec.view.id;

    // "Techno" already lives under category 1 on both sides; the
    // junction must reuse its id (3139558292), not mint a leaf.
    try tagTrack(&ex, track, .fromInt(1), &.{"Techno"});
    try ex.save();

    var ext = try openSavedExtDb(&tmp, io, alloc);
    defer ext.deinit();
    var rows = try collectExtRows(alloc, &ext);
    defer rows.deinit(alloc);
    try testing.expectEqual(@as(usize, 28), rows.tags.items.len);
    try testing.expectEqual(@as(usize, 1), rows.track_tags.items.len);
    try testing.expectEqual(track.int(), rows.track_tags.items[0].track_id);
    try testing.expectEqual(@as(u32, 3139558292), rows.track_tags.items[0].tag_id);

    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();
    try testing.expectEqual(@as(usize, 28), lib.my_tags.len);
    try testing.expectEqual(@as(usize, 1), lib.my_tag_contents.len);
    try testing.expectEqual(@as(i64, 3139558292), lib.my_tag_contents[0].myTag_id.?);
    try testing.expectEqual(@as(i64, track.int()), lib.my_tag_contents[0].content_id.?);
}

test "a relative root stays pinned to the working directory of first use" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;

    const alloc = testing.allocator;
    const io = testing.io;

    // The test moves the process cwd; restore it afterwards — the suite's
    // other relative roots need it.
    var orig_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const orig_len = std.os.linux.getcwd(&orig_buf, orig_buf.len);
    if (std.os.linux.errno(orig_len) != .SUCCESS) return error.Unexpected;
    // The raw syscall counts the trailing NUL it wrote.
    const orig_cwd = orig_buf[0 .. orig_len - 1];
    defer std.Io.Threaded.chdir(orig_cwd) catch {};

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "a");
    try tmp.dir.createDirPath(io, "b");
    // Absolute: the test chdirs more than once, so relative targets would
    // resolve against whichever cwd is current.
    const a = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}/a", .{ orig_cwd, &tmp.sub_path });
    defer alloc.free(a);
    const b = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}/b", .{ orig_cwd, &tmp.sub_path });
    defer alloc.free(b);

    // `create` runs with cwd "a" and pins it; `save` runs after the cwd
    // moved and must still land the export under "a" — an unpinned
    // AT_FDCWD would resolve "root" under "b".
    try std.Io.Threaded.chdir(a);
    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), "root", .{});
    defer ex.deinit();
    _ = try ex.addTrack(.{ .title = "Pinned" });

    try std.Io.Threaded.chdir(b);
    try ex.save();

    try tmp.dir.access(io, "a/root/PIONEER/rekordbox/export.pdb", .{});
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.access(io, "b/root/PIONEER/rekordbox/export.pdb", .{}),
    );

    // SQLite resolves paths against the process cwd (now b), not the
    // pinned directory — the OL db must still land under a.
    if (onelibrary.mode != .off) {
        try tmp.dir.access(io, "a/root/PIONEER/rekordbox/exportLibrary.db", .{});
        try testing.expectError(
            error.FileNotFound,
            tmp.dir.access(io, "b/root/PIONEER/rekordbox/exportLibrary.db", .{}),
        );
    }
}

test "playlist operations mirror into the OL db" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    const folder = try ex.createPlaylistFolder("Folder", .root);
    const inside = try ex.createPlaylist("Inside", folder);
    const outside = try ex.createPlaylist("Outside", .root);
    const t1 = (try ex.addTrack(.{
        .title = "one",
        .file_path = "/Contents/one.mp3",
    })).id;
    const t2 = (try ex.addTrack(.{
        .title = "two",
        .file_path = "/Contents/two.mp3",
    })).id;
    try ex.addTrackToPlaylist(inside, t1);
    try ex.addTrackToPlaylist(inside, t2);
    try ex.save();

    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();

    // Three nodes, ids bridged from the pdb side, folder marked
    // attribute 1, per-parent dense sequenceNo from 0.
    try testing.expectEqual(@as(usize, 3), lib.playlists.len);
    const ol_folder = lib.byId(onelibrary.Playlist, folder.int()).?;
    try testing.expectEqualStrings("Folder", ol_folder.name.?);
    try testing.expectEqual(@as(i64, 1), ol_folder.attribute.?);
    try testing.expectEqual(@as(i64, 0), ol_folder.playlist_id_parent.?);
    try testing.expectEqual(@as(i64, 0), ol_folder.sequenceNo.?);
    const ol_inside = lib.byId(onelibrary.Playlist, inside.int()).?;
    try testing.expectEqual(@as(i64, 0), ol_inside.attribute.?);
    try testing.expectEqual(@as(i64, folder.int()), ol_inside.playlist_id_parent.?);
    try testing.expectEqual(@as(i64, 0), ol_inside.sequenceNo.?);
    const ol_outside = lib.byId(onelibrary.Playlist, outside.int()).?;
    try testing.expectEqual(@as(i64, 0), ol_outside.playlist_id_parent.?);
    try testing.expectEqual(@as(i64, 1), ol_outside.sequenceNo.?);

    // Memberships: the OL side's own dense 1-based sequenceNo, content
    // ids bridged.
    try testing.expectEqual(@as(usize, 2), lib.playlist_contents.len);
    const entries = lib.playlist_contents_by_playlist.get(inside.int()).?;
    try testing.expectEqual(@as(i64, t1.int()), lib.playlist_contents[entries[0]].content_id.?);
    try testing.expectEqual(@as(i64, 1), lib.playlist_contents[entries[0]].sequenceNo.?);
    try testing.expectEqual(@as(i64, t2.int()), lib.playlist_contents[entries[1]].content_id.?);
    try testing.expectEqual(@as(i64, 2), lib.playlist_contents[entries[1]].sequenceNo.?);
}

test "history operations mirror into the OL db and continue on reopen" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    const t1 = (try ex.addTrack(.{
        .title = "one",
        .file_path = "/Contents/one.mp3",
    })).id;
    const t2 = (try ex.addTrack(.{
        .title = "two",
        .file_path = "/Contents/two.mp3",
    })).id;
    const session = try ex.createHistorySession("HISTORY 001");
    try ex.addTrackToHistory(session, t1);
    try ex.addTrackToHistory(session, t2);
    // unknown keys are rejected, and nothing burned an id on the rejections
    try testing.expectError(error.UnknownHistorySession, ex.addTrackToHistory(.fromInt(999), t1));
    try testing.expectError(error.UnknownTrack, ex.addTrackToHistory(session, .fromInt(999)));
    try ex.save();

    // The OL mirror: one session row bridged from the pdb id, attribute
    // 0, parent 0, dense-from-0 sequenceNo; entries with the OL side's
    // own dense 1-based sequenceNo and bridged content ids.
    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();
    try testing.expectEqual(@as(usize, 1), lib.histories.len);
    const ol_session = lib.byId(onelibrary.History, session.int()).?;
    try testing.expectEqualStrings("HISTORY 001", ol_session.name.?);
    try testing.expectEqual(@as(i64, 0), ol_session.attribute.?);
    try testing.expectEqual(@as(i64, 0), ol_session.history_id_parent.?);
    try testing.expectEqual(@as(i64, 0), ol_session.sequenceNo.?);
    try testing.expectEqual(@as(usize, 2), lib.history_contents.len);
    const entries = lib.history_contents_by_history.get(session.int()).?;
    try testing.expectEqual(@as(i64, t1.int()), lib.history_contents[entries[0]].content_id.?);
    try testing.expectEqual(@as(i64, 1), lib.history_contents[entries[0]].sequenceNo.?);
    try testing.expectEqual(@as(i64, t2.int()), lib.history_contents[entries[1]].content_id.?);
    try testing.expectEqual(@as(i64, 2), lib.history_contents[entries[1]].sequenceNo.?);

    // Reopen: the session and its entries read back through the pdb,
    // and a further append continues past the landed indices.
    var ex2 = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex2.deinit();
    {
        var list = try ex2.historySessions();
        defer list.deinit();
        try testing.expectEqual(@as(usize, 1), list.sessions.len);
        try testing.expectEqual(session, list.sessions[0].id);
        try testing.expectEqualStrings("HISTORY 001", list.sessions[0].name);
    }
    const played = try ex2.historyTrackIds(alloc, session);
    defer alloc.free(played);
    try testing.expectEqualSlices(device_export.TrackId, &.{ t1, t2 }, played);
    try testing.expectError(error.UnknownHistorySession, ex2.historyTrackIds(alloc, .fromInt(999)));

    const t3 = (try ex2.addTrack(.{
        .title = "three",
        .file_path = "/Contents/three.mp3",
    })).id;
    try ex2.addTrackToHistory(session, t3);
    try ex2.save();

    var ex3 = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex3.deinit();
    const played2 = try ex3.historyTrackIds(alloc, session);
    defer alloc.free(played2);
    try testing.expectEqualSlices(device_export.TrackId, &.{ t1, t2, t3 }, played2);

    // The OL side continued too: entry 3 landed dense past the disk rows.
    var db2 = try onelibrary.Db.open(io, db_path);
    defer db2.close();
    var lib2 = try onelibrary.Library.load(alloc, db2);
    defer lib2.deinit();
    const entries2 = lib2.history_contents_by_history.get(session.int()).?;
    try testing.expectEqual(@as(usize, 3), entries2.len);
    try testing.expectEqual(@as(i64, t3.int()), lib2.history_contents[entries2[2]].content_id.?);
    try testing.expectEqual(@as(i64, 3), lib2.history_contents[entries2[2]].sequenceNo.?);
}

test "removeTrack drops the track's history entries" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    const t1 = (try ex.addTrack(.{ .title = "one", .file_path = "/Contents/one.mp3" })).id;
    const t2 = (try ex.addTrack(.{ .title = "two", .file_path = "/Contents/two.mp3" })).id;
    const t3 = (try ex.addTrack(.{ .title = "three", .file_path = "/Contents/three.mp3" })).id;
    const session = try ex.createHistorySession("HISTORY 001");
    try ex.addTrackToHistory(session, t1);
    try ex.addTrackToHistory(session, t2);
    try ex.addTrackToHistory(session, t3);

    // An entry that never saved goes with its track.
    try ex.removeTrack(t3, .{});
    {
        const played = try ex.historyTrackIds(alloc, session);
        defer alloc.free(played);
        try testing.expectEqualSlices(device_export.TrackId, &.{ t1, t2 }, played);
    }
    try ex.save();

    // So does one already on disk.
    var ex2 = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex2.deinit();
    try ex2.removeTrack(t1, .{});
    {
        const played = try ex2.historyTrackIds(alloc, session);
        defer alloc.free(played);
        try testing.expectEqualSlices(device_export.TrackId, &.{t2}, played);
    }
    try ex2.save();

    if (onelibrary.mode == .off) return;
    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();
    try testing.expectEqual(@as(usize, 1), lib.history_contents.len);
    try testing.expectEqual(@as(i64, t2.int()), lib.history_contents[0].content_id.?);
}

fn expectHistoryNames(ex: *device_export.DeviceExport, want: []const []const u8) !void {
    var list = try ex.historySessions();
    defer list.deinit();
    try testing.expectEqual(want.len, list.sessions.len);
    for (want, list.sessions) |name, session| try testing.expectEqualStrings(name, session.name);
}

fn expectHistoryTracks(
    ex: *device_export.DeviceExport,
    session: device_export.HistoryId,
    want: []const device_export.TrackId,
) !void {
    const got = try ex.historyTrackIds(testing.allocator, session);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(device_export.TrackId, want, got);
}

test "history sessions can be removed" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var track: device_export.TrackId = undefined;
    var first: device_export.HistoryId = undefined;
    var second: device_export.HistoryId = undefined;
    {
        var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
        defer ex.deinit();
        track = (try ex.addTrack(.{ .title = "one", .file_path = "/Contents/one.mp3" })).id;
        first = try ex.createHistorySession("HISTORY 001");
        second = try ex.createHistorySession("HISTORY 002");
        try ex.addTrackToHistory(first, track);
        try ex.addTrackToHistory(second, track);
        try ex.save();
    }
    var third: device_export.HistoryId = undefined;
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
        defer ex.deinit();
        try ex.removeHistorySession(first);
        try expectHistoryNames(&ex, &.{"HISTORY 002"});
        try testing.expectError(error.UnknownHistorySession, ex.historyTrackIds(alloc, first));
        try testing.expectError(error.UnknownHistorySession, ex.addTrackToHistory(first, track));
        try testing.expectError(error.UnknownHistorySession, ex.removeHistorySession(first));

        // The id is not reused, and a session that never saved goes too.
        third = try ex.createHistorySession("HISTORY 003");
        try testing.expect(third.int() > second.int());
        const unsaved = try ex.createHistorySession("HISTORY 004");
        try ex.addTrackToHistory(unsaved, track);
        try ex.removeHistorySession(unsaved);
        try expectHistoryNames(&ex, &.{ "HISTORY 002", "HISTORY 003" });
        try ex.save();
    }
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
        defer ex.deinit();
        try expectHistoryNames(&ex, &.{ "HISTORY 002", "HISTORY 003" });
        try expectHistoryTracks(&ex, second, &.{track});
        try testing.expectError(error.UnknownHistorySession, ex.historyTrackIds(alloc, first));
        var record = (try ex.trackById(track)).?;
        record.deinit();
    }
    {
        var db = try parseExportPdb(alloc, io, tmp_path);
        defer db.deinit();
        var entries: usize = 0;
        var it = try db.rowsOf(pdb.HistoryEntry);
        while (try it.next()) |entry| : (entries += 1)
            try testing.expectEqual(second.int(), entry.playlist_id);
        try testing.expectEqual(@as(usize, 1), entries);
    }

    if (onelibrary.mode == .off) return;
    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();
    try testing.expectEqual(@as(usize, 2), lib.histories.len);
    try testing.expect(lib.byId(onelibrary.History, first.int()) == null);
    try testing.expectEqual(@as(usize, 1), lib.history_contents.len);
    try testing.expectEqual(@as(i64, second.int()), lib.history_contents[0].history_id.?);
}

test "history sessions can be renamed" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var track: device_export.TrackId = undefined;
    var first: device_export.HistoryId = undefined;
    var second: device_export.HistoryId = undefined;
    {
        var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
        defer ex.deinit();
        track = (try ex.addTrack(.{ .title = "one", .file_path = "/Contents/one.mp3" })).id;
        first = try ex.createHistorySession("HISTORY 001");
        second = try ex.createHistorySession("HISTORY 002");
        try ex.addTrackToHistory(first, track);

        // A session that never saved renames in place; the list keeps
        // its order.
        try ex.renameHistorySession(first, "Friday");
        try expectHistoryNames(&ex, &.{ "Friday", "HISTORY 002" });
        try testing.expectError(error.UnknownHistorySession, ex.renameHistorySession(.fromInt(999), "x"));
        try ex.save();
    }
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
        defer ex.deinit();
        try expectHistoryNames(&ex, &.{ "Friday", "HISTORY 002" });

        // A saved session renames too, and a rename queued for a session
        // removed before the save goes with it.
        try ex.renameHistorySession(first, "A much longer session name");
        try ex.renameHistorySession(second, "Doomed");
        try expectHistoryNames(&ex, &.{ "A much longer session name", "Doomed" });
        try ex.removeHistorySession(second);
        try ex.save();
    }
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
        defer ex.deinit();
        try expectHistoryNames(&ex, &.{"A much longer session name"});
        try expectHistoryTracks(&ex, first, &.{track});
    }

    if (onelibrary.mode == .off) return;
    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();
    try testing.expectEqual(@as(usize, 1), lib.histories.len);
    try testing.expectEqualStrings("A much longer session name", lib.histories[0].name.?);
    try testing.expectEqual(@as(usize, 1), lib.history_contents.len);
}

test "OL-only roots rename history sessions" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyFixtureOlDb(&tmp, io, alloc);

    const track = device_export.TrackId.fromInt(1);
    var first: device_export.HistoryId = undefined;
    var second: device_export.HistoryId = undefined;
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
        defer ex.deinit();
        first = try ex.createHistorySession("HISTORY 001");
        second = try ex.createHistorySession("HISTORY 002");
        try ex.addTrackToHistory(first, track);
        try ex.renameHistorySession(second, "Unsaved rename");
        try expectHistoryNames(&ex, &.{ "HISTORY 001", "Unsaved rename" });
        try ex.save();
    }
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
        defer ex.deinit();
        try ex.renameHistorySession(first, "Friday");
        try ex.renameHistorySession(first, "Saturday");
        try expectHistoryNames(&ex, &.{ "Saturday", "Unsaved rename" });
        try testing.expectError(error.UnknownHistorySession, ex.renameHistorySession(.fromInt(999), "x"));
        try ex.save();
    }
    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    try expectHistoryNames(&ex, &.{ "Saturday", "Unsaved rename" });
    try expectHistoryTracks(&ex, first, &.{track});
}

test "OL-only roots remove history sessions" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyFixtureOlDb(&tmp, io, alloc);

    const track = device_export.TrackId.fromInt(1);
    var first: device_export.HistoryId = undefined;
    var second: device_export.HistoryId = undefined;
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
        defer ex.deinit();
        first = try ex.createHistorySession("HISTORY 001");
        second = try ex.createHistorySession("HISTORY 002");
        try ex.addTrackToHistory(first, track);
        try ex.addTrackToHistory(second, track);
        try ex.save();
    }
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
        defer ex.deinit();
        try ex.removeHistorySession(first);
        try expectHistoryNames(&ex, &.{"HISTORY 002"});
        try testing.expectError(error.UnknownHistorySession, ex.historyTrackIds(alloc, first));
        try testing.expectError(error.UnknownHistorySession, ex.addTrackToHistory(first, track));
        try testing.expectError(error.UnknownHistorySession, ex.removeHistorySession(first));

        const unsaved = try ex.createHistorySession("HISTORY 003");
        try ex.addTrackToHistory(unsaved, track);
        try ex.removeHistorySession(unsaved);
        try expectHistoryNames(&ex, &.{"HISTORY 002"});
        try testing.expectError(error.UnknownHistorySession, ex.historyTrackIds(alloc, unsaved));
        try ex.save();
    }
    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    try expectHistoryNames(&ex, &.{"HISTORY 002"});
    try expectHistoryTracks(&ex, second, &.{track});
    const lib = (try ex.oneLibrary()).?;
    try testing.expectEqual(@as(usize, 1), lib.histories.len);
    try testing.expectEqual(@as(usize, 1), lib.history_contents.len);
}

test "OL-only roots round-trip history" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyFixtureOlDb(&tmp, io, alloc);

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();

    // The fixture db carries no history rows: the reads start empty and
    // the first session id mints at 1.
    {
        var list = try ex.historySessions();
        defer list.deinit();
        try testing.expectEqual(@as(usize, 0), list.sessions.len);
    }
    // Keys validate against the OL rows: a session that does not exist,
    // a track that does not either.
    try testing.expectError(error.UnknownHistorySession, ex.addTrackToHistory(.fromInt(1), .fromInt(1)));
    const session = try ex.createHistorySession("HISTORY 001");
    try testing.expectEqual(device_export.HistoryId.fromInt(1), session);
    try testing.expectError(error.UnknownTrack, ex.addTrackToHistory(session, .fromInt(999)));

    try ex.addTrackToHistory(session, .fromInt(1));
    try ex.addTrackToHistory(session, .fromInt(2));
    try ex.save();

    var ex2 = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex2.deinit();
    {
        var list = try ex2.historySessions();
        defer list.deinit();
        try testing.expectEqual(@as(usize, 1), list.sessions.len);
        try testing.expectEqual(session, list.sessions[0].id);
        try testing.expectEqualStrings("HISTORY 001", list.sessions[0].name);
    }
    const played = try ex2.historyTrackIds(alloc, session);
    defer alloc.free(played);
    try testing.expectEqualSlices(device_export.TrackId, &.{ .fromInt(1), .fromInt(2) }, played);

    // A further session appends past the first, numbered by the OL
    // side's sibling ordinal.
    const second = try ex2.createHistorySession("HISTORY 002");
    try testing.expectEqual(device_export.HistoryId.fromInt(2), second);
    try ex2.addTrackToHistory(second, .fromInt(2));
    try ex2.save();

    var ex3 = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex3.deinit();
    {
        var list = try ex3.historySessions();
        defer list.deinit();
        try testing.expectEqual(@as(usize, 2), list.sessions.len);
        try testing.expectEqualStrings("HISTORY 002", list.sessions[1].name);
    }
    const played2 = try ex3.historyTrackIds(alloc, second);
    defer alloc.free(played2);
    try testing.expectEqualSlices(device_export.TrackId, &.{.fromInt(2)}, played2);
}

test "tag operations mirror into the OL db" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    const track = (try ex.addTrack(.{
        .title = "a",
        .file_path = "/Contents/a.mp3",
    })).id;
    const cat = try ex.getOrCreateTagCategory("My Tags");
    try tagTrack(&ex, track, cat, &.{ "Techno", "Dub" });
    // The second call dedups Techno and adds one leaf.
    try tagTrack(&ex, track, cat, &.{ "Techno", "House" });
    try ex.save();

    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();

    // Four myTag rows whose ids are exactly the ext tag ids (the id
    // bridge), the category attribute 1 with leaves 0 under it, and
    // sequenceNo reusing the ext positions.
    try testing.expectEqual(@as(usize, 4), lib.my_tags.len);
    const ol_cat = lib.byId(onelibrary.MyTag, cat.int()).?;
    try testing.expectEqualStrings("My Tags", ol_cat.name.?);
    try testing.expectEqual(@as(i64, 1), ol_cat.attribute.?);
    try testing.expectEqual(@as(i64, 0), ol_cat.myTag_id_parent.?);
    try testing.expectEqual(@as(i64, 0), ol_cat.sequenceNo.?);

    var ext = try openSavedExtDb(&tmp, io, alloc);
    defer ext.deinit();
    var ext_rows = try collectExtRows(alloc, &ext);
    defer ext_rows.deinit(alloc);
    try testing.expectEqual(lib.my_tags.len, ext_rows.tags.items.len);
    for (ext_rows.tags.items) |tag| {
        const mirrored = lib.byId(onelibrary.MyTag, tag.id) orelse {
            std.debug.print("ext tag {d} has no mirrored myTag row\n", .{tag.id});
            return error.TestUnexpectedResult;
        };
        try testing.expectEqual(@as(i64, tag.position), mirrored.sequenceNo.?);
        try testing.expectEqual(
            @as(i64, if (tag.raw_is_category != 0) 1 else 0),
            mirrored.attribute.?,
        );
        try testing.expectEqual(@as(i64, tag.parent_id), mirrored.myTag_id_parent.?);
    }

    // The second call's "Techno" is already on the track: one junction
    // per leaf, 3 total.
    try testing.expectEqual(@as(usize, 3), lib.my_tag_contents.len);
    for (lib.my_tag_contents) |junction| {
        try testing.expectEqual(@as(i64, track.int()), junction.content_id.?);
        try testing.expect(lib.byId(onelibrary.MyTag, junction.myTag_id.?) != null);
    }
}

test "playlist and tag mirroring continues an existing OL db" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);
    try copyFixtureFile(&tmp, io, alloc, "with_anlz", "PIONEER/rekordbox/export.pdb");
    try copyFixtureFile(&tmp, io, alloc, "with_anlz", "PIONEER/rekordbox/exportExt.pdb");
    try copyFixtureOlDb(&tmp, io, alloc);

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex.deinit();
    const track = (try ex.addTrack(.{
        .title = "new song",
        .artist = "Reboot",
        .file_path = "/Contents/Reboot/03. new song.mp3",
        .filename = "03. new song.mp3",
    })).id;
    try testing.expectEqual(device_export.TrackId.fromInt(3), track);
    // The fixture's playlist 1 ("aaaaa") gains the track; its OL
    // sequenceNo continues past the existing 1 and 2.
    try ex.addTrackToPlaylist(.fromInt(1), track);
    // "Techno" already exists under category 1 both sides: the junction
    // mirrors, no myTag row is added.
    try tagTrack(&ex, track, .fromInt(1), &.{"Techno"});
    try ex.save();

    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();

    // The existing name resolves on both sides: 28 myTag rows stay 28.
    try testing.expectEqual(@as(usize, 28), lib.my_tags.len);
    const entries = lib.playlist_contents_by_playlist.get(1).?;
    try testing.expectEqual(@as(usize, 3), entries.len);
    try testing.expectEqual(@as(i64, 3), lib.playlist_contents[entries[2]].content_id.?);
    try testing.expectEqual(@as(i64, 3), lib.playlist_contents[entries[2]].sequenceNo.?);

    try testing.expectEqual(@as(usize, 1), lib.my_tag_contents.len);
    const junction = lib.my_tag_contents[0];
    try testing.expectEqual(@as(i64, 3), junction.content_id.?);
    try testing.expectEqual(@as(i64, 3139558292), junction.myTag_id.?);
}

// --- unified track model ----------------------------------------------------------

/// Copies the whole `with_anlz` fixture export — databases, settings,
/// artwork, analysis tree — into a temp-dir export root, so tests can
/// mutate and save.
fn copyWithAnlzFixture(
    tmp: *testing.TmpDir,
    io: std.Io,
    alloc: std.mem.Allocator,
) !void {
    var src = try std.Io.Dir.cwd().openDir(
        io,
        "testdata/complete_export/with_anlz",
        .{ .iterate = true },
    );
    defer src.close(io);
    var walker = try src.walk(alloc);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const image = try src.readFileAlloc(io, entry.path, alloc, std.Io.Limit.limited(1 << 26));
        defer alloc.free(image);
        try tmp.dir.createDirPath(io, std.fs.path.dirname(entry.path) orelse ".");
        try tmp.dir.writeFile(io, .{ .sub_path = entry.path, .data = image });
    }
}

/// A temp-dir export root, as a device-root path the writer resolves
/// against the working directory.
fn tmpExportPath(tmp: *testing.TmpDir, alloc: std.mem.Allocator) ![]u8 {
    return std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
}

/// Writes a pdb carrying only the tables of `page_types` as the
/// `export.pdb` under `tmp`, after `fill` has added its rows.
fn writeBarePdb(
    tmp: *testing.TmpDir,
    page_types: []const pdb.PageType,
    comptime fill: fn (db: *pdb.Database) anyerror!void,
) !void {
    const alloc = testing.allocator;
    const io = testing.io;
    var db = try pdb.Database.create(alloc, .plain, page_types);
    defer db.deinit();
    try fill(&db);
    const image = try db.serialize(alloc);
    defer alloc.free(image);
    try tmp.dir.createDirPath(io, "PIONEER/rekordbox");
    try tmp.dir.writeFile(io, .{ .sub_path = "PIONEER/rekordbox/export.pdb", .data = image });
}

test "a pdb without the entry tables lists a playlist and a session as empty" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeBarePdb(&tmp, &.{ .playlist_tree, .history_playlists }, struct {
        fn fill(db: *pdb.Database) !void {
            const a = db.arena.allocator();
            const node = try a.create(pdb.PlaylistTreeNode);
            node.* = .{ .id = 5, .name = try pdb.DeviceSQLString.fromUtf8(a, "Bare") };
            var node_row = pdb.Row{ .playlist_tree_node = node };
            _ = try db.addRow(&node_row);
            const session = try a.create(pdb.HistoryPlaylist);
            session.* = .{ .id = 7, .name = try pdb.DeviceSQLString.fromUtf8(a, "HISTORY 001") };
            var session_row = pdb.Row{ .history_playlist = session };
            _ = try db.addRow(&session_row);
        }
    }.fill);

    var ex = try device_export.DeviceExport.open(alloc, io, tmp.dir, ".");
    defer ex.deinit();
    const tracks = try ex.playlistTrackIds(alloc, .fromInt(5));
    defer alloc.free(tracks);
    try testing.expectEqual(0, tracks.len);
    const played = try ex.historyTrackIds(alloc, .fromInt(7));
    defer alloc.free(played);
    try testing.expectEqual(0, played.len);
}

test "a pdb without a table reports its ids as unknown" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeBarePdb(&tmp, &.{.colors}, struct {
        fn fill(_: *pdb.Database) !void {}
    }.fill);

    var ex = try device_export.DeviceExport.open(alloc, io, tmp.dir, ".");
    defer ex.deinit();
    try testing.expectError(error.UnknownTrack, ex.updateTrack(.fromInt(1), .{ .title = "x" }));
    try testing.expectError(error.UnknownTrack, ex.removeTrack(.fromInt(1), .{}));
    try testing.expectError(error.UnknownPlaylist, ex.renamePlaylistNode(.fromInt(1), "x"));
    try testing.expectError(error.UnknownPlaylist, ex.removePlaylistNode(.fromInt(1)));
    try testing.expectError(error.UnknownPlaylist, ex.movePlaylistNode(.fromInt(1), .root, 0));
    try testing.expectError(error.UnknownHistorySession, ex.renameHistorySession(.fromInt(1), "x"));
    try testing.expectError(error.UnknownPlaylist, ex.playlistTrackIds(alloc, .fromInt(1)));
    try testing.expectError(error.UnknownHistorySession, ex.historyTrackIds(alloc, .fromInt(1)));
}

test "a pdb without a table reads as empty" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeBarePdb(&tmp, &.{.colors}, struct {
        fn fill(_: *pdb.Database) !void {}
    }.fill);

    var ex = try device_export.DeviceExport.open(alloc, io, tmp.dir, ".");
    defer ex.deinit();

    var it = try ex.tracks();
    defer it.deinit();
    try testing.expect((try it.next()) == null);
    try testing.expect((try ex.trackById(.fromInt(1))) == null);
    try testing.expect((try ex.trackByPath("/Contents/a.mp3")) == null);
    try testing.expect((try ex.trackByTitle("a")) == null);
    try testing.expectError(error.UnknownTrack, ex.trackAnalysis(.fromInt(1)));
    try testing.expectError(error.UnknownTrack, ex.trackTagIds(alloc, .fromInt(1)));

    var tree = try ex.playlists();
    defer tree.deinit();
    try testing.expectEqual(0, tree.roots.len);
    var history = try ex.historySessions();
    defer history.deinit();
    try testing.expectEqual(0, history.sessions.len);
}

test "open and create resolve the root against the directory given" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // A root name the working directory cannot already carry.
    const root: []const u8 = &tmp.sub_path;
    const pdb_path = try std.fs.path.join(alloc, &.{ root, "PIONEER/rekordbox/export.pdb" });
    defer alloc.free(pdb_path);
    const ol_path = try std.fs.path.join(alloc, &.{ root, "PIONEER/rekordbox/exportLibrary.db" });
    defer alloc.free(ol_path);
    const path = "/Contents/one.mp3";
    {
        // The handle keeps its own opening: the caller's can go first.
        var given = try tmp.dir.openDir(io, ".", .{});
        var ex = device_export.DeviceExport.create(alloc, io, given, root, .{}) catch |err| {
            given.close(io);
            return err;
        };
        defer ex.deinit();
        given.close(io);
        _ = try ex.addTrack(.{ .title = "one", .file_path = path });
        try ex.save();
    }
    try tmp.dir.access(io, pdb_path, .{});
    try testing.expectError(
        error.ExportAlreadyExists,
        device_export.DeviceExport.create(alloc, io, tmp.dir, root, .{}),
    );
    try testing.expectError(
        error.NotAnExport,
        device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root),
    );
    {
        var ex = try device_export.DeviceExport.open(alloc, io, tmp.dir, root);
        defer ex.deinit();
        var track = (try ex.trackByPath(path)).?;
        defer track.deinit();
        try testing.expectEqualStrings("one", track.view.title);
    }

    if (onelibrary.mode == .off) return;
    // SQLite takes a path, not a handle: the OL db lands under the
    // given directory too, and reads back from there once it is the
    // only database.
    try tmp.dir.access(io, ol_path, .{});
    try tmp.dir.deleteFile(io, pdb_path);
    var ex = try device_export.DeviceExport.open(alloc, io, tmp.dir, root);
    defer ex.deinit();
    var track = (try ex.trackByPath(path)).?;
    defer track.deinit();
    try testing.expectEqualStrings("one", track.view.title);
}

test "an absolute root needs no resolved directory path" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try copyFixtureOlDb(&tmp, io, alloc);
    const absolute = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(absolute);

    // A platform that cannot resolve the directory leaves `dir_path`
    // null; the test stands in for one.
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), absolute);
        defer ex.deinit();
        if (ex.dir_path) |p| alloc.free(p);
        ex.dir_path = null;
        try testing.expect((try ex.oneLibrary()) != null);
    }
    {
        var ex = try device_export.DeviceExport.open(alloc, io, tmp.dir, ".");
        defer ex.deinit();
        if (ex.dir_path) |p| alloc.free(p);
        ex.dir_path = null;
        try testing.expectError(error.RootPathUnavailable, ex.oneLibrary());
    }
}

test "track views join both databases by path" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), "testdata/complete_export/with_anlz");
    defer ex.deinit();

    var it = try ex.tracks();
    defer it.deinit();
    var count: usize = 0;
    var saw_bako = false;
    while (try it.next()) |track| {
        count += 1;
        try testing.expect(track.in_one_library);
        if (std.mem.endsWith(u8, track.file_path, "01. Reboot - Bako (Original Mix).mp3")) {
            saw_bako = true;
            try testing.expectEqual(device_export.TrackId.fromInt(2), track.id);
            try testing.expectEqualStrings("Bako (Original Mix)", track.title);
            // Foreign keys resolved to names, not ids.
            try testing.expectEqualStrings("Reboot", track.artist);
            try testing.expectEqualStrings(" www.electronicfresh.com", track.album);
            try testing.expectEqualStrings("Tech House", track.genre);
            try testing.expectEqualStrings("Cecille", track.label);
            try testing.expectEqual(@as(usize, 0), track.key.len);
            // Centi-BPM decoded; the fixture row carries 12_900.
            try testing.expectEqual(@as(f32, 129.0), track.tempo);
            try testing.expectEqual(@as(u8, 4), track.rating);
            try testing.expect(track.has_analysis);
            // The OL half: fields the pdb lacks.
            try testing.expectEqualStrings("2026-07-16", track.date_created.?);
            try testing.expect(track.kuvo_delivery_on);
        }
    }
    try testing.expectEqual(@as(usize, 2), count);
    try testing.expect(saw_bako);
}

test "track views are not in OneLibrary without an OL db" {
    const alloc = testing.allocator;
    const io = testing.io;

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), "testdata/complete_export/demo_tracks");
    defer ex.deinit();

    var it = try ex.tracks();
    defer it.deinit();
    var count: usize = 0;
    while (try it.next()) |track| {
        count += 1;
        try testing.expect(!track.in_one_library);
        try testing.expect(track.date_created == null);
        try testing.expectEqualStrings("", track.subtitle);
    }
    try testing.expectEqual(@as(usize, 2), count);
}

test "trackByPath resolves and misses" {
    const alloc = testing.allocator;
    const io = testing.io;

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), "testdata/complete_export/with_anlz");
    defer ex.deinit();

    var record = (try ex.trackByPath(
        "/Contents/Reboot/www.electronicfresh.com/01. Reboot - Bako (Original Mix).mp3",
    )).?;
    defer record.deinit();
    try testing.expectEqual(device_export.TrackId.fromInt(2), record.view.id);
    try testing.expectEqualStrings("Bako (Original Mix)", record.view.title);

    const missing = try ex.trackByPath("/Contents/nothing.mp3");
    try testing.expect(missing == null);
}

test "trackById resolves and misses" {
    const alloc = testing.allocator;
    const io = testing.io;

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), "testdata/complete_export/with_anlz");
    defer ex.deinit();

    var tree = try ex.playlists();
    defer tree.deinit();
    const ids = try ex.playlistTrackIds(alloc, tree.roots[0].playlist.id);
    defer alloc.free(ids);
    for (ids) |id| {
        var record = (try ex.trackById(id)).?;
        defer record.deinit();
        try testing.expectEqual(id, record.view.id);
    }

    var bako = (try ex.trackById(.fromInt(2))).?;
    defer bako.deinit();
    try testing.expectEqualStrings("Bako (Original Mix)", bako.view.title);

    // Unsaved, so the fixture on disk stays untouched.
    const added = try ex.addTrack(.{ .title = "Fresh", .file_path = "/Contents/fresh.mp3" });
    var fresh = (try ex.trackById(added.id)).?;
    defer fresh.deinit();
    try testing.expectEqualStrings("Fresh", fresh.view.title);

    try testing.expect((try ex.trackById(.fromInt(999))) == null);
}

test "trackByTitle resolves and misses" {
    const alloc = testing.allocator;
    const io = testing.io;

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), "testdata/complete_export/with_anlz");
    defer ex.deinit();

    var record = (try ex.trackByTitle("Bako (Original Mix)")).?;
    defer record.deinit();
    try testing.expectEqual(device_export.TrackId.fromInt(2), record.view.id);
    try testing.expectEqualStrings("Bako (Original Mix)", record.view.title);

    const missing = try ex.trackByTitle("nothing by this name");
    try testing.expect(missing == null);
}

test "addTrack derives filename from the file path basename" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
    defer ex.deinit();
    _ = try ex.addTrack(.{
        .title = "test",
        .file_path = "/Contents/Some artist/01 Some track.mp3",
    });
    try ex.save();

    var reopened = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer reopened.deinit();
    var record = (try reopened.trackByPath("/Contents/Some artist/01 Some track.mp3")).?;
    defer record.deinit();
    try testing.expectEqualStrings("01 Some track.mp3", record.view.filename);
}

// --- open-semantics classification -------------------------------------------------

test "open classifies a root with no PIONEER as NotAnExport" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);

    try testing.expectError(error.NotAnExport, device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root));
}

test "a PIONEER regular file is NotAnExport" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "PIONEER", .data = "not a directory" });

    try testing.expectError(error.NotAnExport, device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root));
}

test "a PIONEER-only root carries no database" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try tmp.dir.createDirPath(io, "PIONEER");

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    // The same verdict in every build: an off build has no OL fallback,
    // but the caller still sees a root with no database.
    try testing.expectError(error.DatabaseNotFound, ex.tracks());
    try testing.expectError(error.DatabaseNotFound, ex.playlists());
    try testing.expectError(
        error.DatabaseNotFound,
        ex.playlistTrackIds(alloc, .fromInt(1)),
    );
    try testing.expectError(error.DatabaseNotFound, ex.historySessions());
    try testing.expectError(error.DatabaseNotFound, ex.addTrack(.{ .title = "t" }));
    try testing.expectError(error.DatabaseNotFound, ex.updateTrack(.fromInt(1), .{ .title = "t" }));
    try testing.expectError(error.DatabaseNotFound, ex.removeTrack(.fromInt(1), .{}));
    try testing.expectError(error.DatabaseNotFound, ex.createPlaylist("p", .root));
    try testing.expectError(error.DatabaseNotFound, ex.addTrackToPlaylist(.fromInt(1), .fromInt(1)));
    try testing.expectError(error.DatabaseNotFound, ex.createHistorySession("HISTORY 001"));
    try testing.expectError(error.DatabaseNotFound, ex.addTagsToTrack(.fromInt(1), &.{.fromInt(1)}));
    // Nothing database-side can be pending, so a no-op save lands
    // exactly what it has: nothing.
    try ex.save();
}

test "OL-only roots read tracks through the OL db" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    // PIONEER/rekordbox/exportLibrary.db and nothing else — no pdb.
    try copyFixtureOlDb(&tmp, io, alloc);

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();

    const bako_path = with_anlz_tracks[0].audio_path;
    // The view derives its artwork path from the row's image id — the
    // `artworkSpec` a-variant — or carries none with no image.
    const bako_row = (try ex.oneLibrary()).?.contentByPath(bako_path).?;
    var spec: ?device_export.ArtworkSpec = null;
    defer if (spec) |*s| s.deinit(alloc);
    if (bako_row.image_id) |id| spec = try device_export.artworkSpec(alloc, @intCast(id));

    var it = try ex.tracks();
    defer it.deinit();
    var count: usize = 0;
    var saw_bako = false;
    while (try it.next()) |track| {
        count += 1;
        // Built from the OL row outright, so the OL-only columns count.
        try testing.expect(track.in_one_library);
        if (std.mem.eql(u8, track.file_path, bako_path)) {
            saw_bako = true;
            // The content id doubles as the track id (lockstep).
            try testing.expectEqual(device_export.TrackId.fromInt(2), track.id);
            try testing.expectEqualStrings("Bako (Original Mix)", track.title);
            // Foreign keys resolved to names through the library's rows.
            try testing.expectEqualStrings("Reboot", track.artist);
            try testing.expectEqualStrings(" www.electronicfresh.com", track.album);
            try testing.expectEqualStrings("Tech House", track.genre);
            try testing.expectEqualStrings("Cecille", track.label);
            try testing.expectEqual(@as(usize, 0), track.key.len);
            try testing.expectEqual(@as(f32, 129.0), track.tempo);
            try testing.expectEqual(@as(u16, 16), track.sample_depth);
            try testing.expectEqual(@as(u32, 44100), track.sample_rate);
            try testing.expectEqual(@as(u16, 0), track.play_count);
            try testing.expect(track.has_analysis);
            // The OL-only vocabulary reads back.
            try testing.expectEqualStrings("2026-07-16", track.date_created.?);
            try testing.expect(track.kuvo_delivery_on);
            // pdb-only vocabulary stays empty — the ignore-vice-versa
            // convention.
            try testing.expectEqual(@as(usize, 0), track.message.len);
            try testing.expectEqual(@as(usize, 0), track.mix_name.len);
            try testing.expectEqual(@as(usize, 0), track.analyze_date.len);
            try testing.expect(!track.publish_track_information);
            if (spec) |s| {
                try testing.expectEqualStrings(s.thumbnail_path, track.artwork_device_path);
            } else {
                try testing.expectEqual(@as(usize, 0), track.artwork_device_path.len);
            }
        }
    }
    try testing.expectEqual(@as(usize, 2), count);
    try testing.expect(saw_bako);

    var record = (try ex.trackByPath(bako_path)).?;
    defer record.deinit();
    try testing.expectEqual(device_export.TrackId.fromInt(2), record.view.id);
    try testing.expectEqualStrings("Bako (Original Mix)", record.view.title);

    const missing = try ex.trackByPath("/Contents/nothing.mp3");
    try testing.expect(missing == null);
}

test "off builds read OL-only roots as DatabaseNotFound" {
    if (onelibrary.mode != .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyFixtureOlDb(&tmp, io, alloc);

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    // The fallback is not compiled in: no database this build can read.
    try testing.expectError(error.DatabaseNotFound, ex.tracks());
    try testing.expectError(error.DatabaseNotFound, ex.trackByPath("/Contents/a.mp3"));
    try testing.expectError(error.DatabaseNotFound, ex.playlists());
    try testing.expectError(error.DatabaseNotFound, ex.createPlaylist("p", .root));
    // Nothing database-side can be pending in an off build on this
    // root; a no-op save succeeds.
    try ex.save();
    try testing.expectError(error.DatabaseNotFound, ex.addTrack(.{ .title = "t" }));
    try testing.expectError(error.DatabaseNotFound, ex.updateTrack(.fromInt(1), .{ .title = "t" }));
    try testing.expectError(error.DatabaseNotFound, ex.removeTrack(.fromInt(1), .{}));
}

test "OL-only roots add tracks through the OL db" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyFixtureOlDb(&tmp, io, alloc);

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();

    // The db's own high-water ids, for the mint assertions.
    const lib = (try ex.oneLibrary()).?;
    var max_content: i64 = 0;
    for (lib.contents) |c| max_content = @max(max_content, c.content_id);
    var max_genre: i64 = 0;
    for (lib.genres) |g| max_genre = @max(max_genre, g.genre_id);
    var reboot_id: ?i64 = null;
    for (lib.artists) |a| {
        if (a.name != null and std.mem.eql(u8, a.name.?, "Reboot")) reboot_id = a.artist_id;
    }

    // Dedup: a path the db carries returns its own id, unchanged.
    const dup = try ex.addTrack(.{
        .title = "Again",
        .file_path = with_anlz_tracks[0].audio_path,
    });
    try testing.expect(!dup.is_new);
    try testing.expectEqual(device_export.TrackId.fromInt(2), dup.id);

    // A new track: the existing artist resolves to the db's own row, a
    // new genre mints past the db's own ids.
    const genre = "Brand New Genre";
    const added = try ex.addTrack(.{
        .title = "New Track",
        .artist = "Reboot",
        .genre = genre,
        .tempo = 120.5,
        .file_path = "/Contents/new.mp3",
        .filename = "new.mp3",
        .sample_rate = 48_000,
    });
    try testing.expect(added.is_new);
    try testing.expectEqual(device_export.TrackId.fromInt(@intCast(max_content + 1)), added.id);

    try ex.save();

    // Reopen: the row landed with stable ids.
    var ex2 = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex2.deinit();
    const lib2 = (try ex2.oneLibrary()).?;
    const c = lib2.contentByPath("/Contents/new.mp3").?;
    try testing.expectEqual(max_content + 1, c.content_id);
    try testing.expectEqualStrings("New Track", c.title.?);
    try testing.expectEqual(@as(i64, 12_050), c.bpmx100.?);
    try testing.expectEqual(@as(i64, 48_000), c.samplingRate.?);
    // The fresh-row constants the mirror copies.
    try testing.expectEqual(@as(i64, 788_224), c.contentLink.?);
    try testing.expectEqual(@as(i64, 41), c.analysedBits.?);
    // The artist deduped to the db's own row, the genre minted.
    try testing.expectEqual(reboot_id.?, c.artist_id_artist.?);
    var minted_genre = false;
    for (lib2.genres) |g| {
        if (g.name != null and std.mem.eql(u8, g.name.?, genre)) {
            minted_genre = true;
            try testing.expectEqual(max_genre + 1, g.genre_id);
            try testing.expectEqual(g.genre_id, c.genre_id.?);
        }
    }
    try testing.expect(minted_genre);
    // No analysis input, no analysis path.
    try testing.expect(c.analysisDataFilePath == null);

    // A view on the OL-only export reads the new row back.
    var record = (try ex2.trackByPath("/Contents/new.mp3")).?;
    defer record.deinit();
    try testing.expectEqual(added.id, record.view.id);
    try testing.expectEqualStrings("New Track", record.view.title);
    try testing.expectEqualStrings("Reboot", record.view.artist);
    try testing.expectEqualStrings(genre, record.view.genre);
}

test "OL-only add then remove before save lands nothing" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyFixtureOlDb(&tmp, io, alloc);

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    const added = try ex.addTrack(.{
        .title = "Gone",
        .file_path = "/Contents/gone.mp3",
    });
    try testing.expect(added.is_new);
    try ex.removeTrack(added.id, .{});
    try ex.save();

    var ex2 = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex2.deinit();
    try testing.expect((try ex2.oneLibrary()).?.contentByPath("/Contents/gone.mp3") == null);
}

test "OL-only roots resolve unsaved dimension names in track views" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyFixtureOlDb(&tmp, io, alloc);

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();

    const count = 6;
    for (0..count) |i| {
        var buf: [6][32]u8 = undefined;
        const outcome = try ex.addTrack(.{
            .title = try std.fmt.bufPrint(&buf[0], "pending {d}", .{i}),
            .file_path = try std.fmt.bufPrint(&buf[1], "/Contents/pending{d}.mp3", .{i}),
            .artist = try std.fmt.bufPrint(&buf[2], "pending artist {d}", .{i}),
            .lyricist = try std.fmt.bufPrint(&buf[3], "pending lyricist {d}", .{i}),
            .genre = try std.fmt.bufPrint(&buf[4], "pending genre {d}", .{i}),
            .album = try std.fmt.bufPrint(&buf[5], "pending album {d}", .{i}),
        });
        try testing.expect(outcome.is_new);
    }

    var seen: usize = 0;
    var it = try ex.tracks();
    defer it.deinit();
    while (try it.next()) |view| {
        if (!std.mem.startsWith(u8, view.title, "pending ")) continue;
        const n = view.title["pending ".len..];
        var buf: [32]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "pending artist {s}", .{n}), view.artist);
        try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "pending lyricist {s}", .{n}), view.lyricist);
        try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "pending genre {s}", .{n}), view.genre);
        try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "pending album {s}", .{n}), view.album);
        try testing.expectEqualStrings("", view.composer);
        try testing.expectEqualStrings("", view.label);
        seen += 1;
    }
    try testing.expectEqual(@as(usize, count), seen);
}

test "OL-only roots update, rename, and remove tracks" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyFixtureOlDb(&tmp, io, alloc);
    // The analysis files the rename relocates.
    try copyFixtureFile(&tmp, io, alloc, "with_anlz", "PIONEER/USBANLZ/P01F/00004BC5/ANLZ0000.DAT");
    try copyFixtureFile(&tmp, io, alloc, "with_anlz", "PIONEER/USBANLZ/P01F/00004BC5/ANLZ0000.EXT");

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();

    try testing.expectError(error.UnknownTrack, ex.updateTrack(.fromInt(99), .{ .title = "x" }));

    // Patch: pdb-mirrored and OL-only columns move.
    try ex.updateTrack(.fromInt(2), .{ .title = "Renamed", .tempo = 140.0, .subtitle = "sub" });
    // Rename: the analysis follows at save.
    const new_path = "/Contents/Reboot/renamed.mp3";
    try ex.updateTrack(.fromInt(2), .{ .file_path = new_path });
    // Another track's path is taken.
    try testing.expectError(
        error.DuplicatePath,
        ex.updateTrack(.fromInt(2), .{ .file_path = with_anlz_tracks[1].audio_path }),
    );

    try ex.save();

    // The relocation landed: the old directory is gone, the new one
    // carries the siblings with PPTH naming the new path.
    const old_dir = "PIONEER/USBANLZ/P01F/00004BC5";
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, old_dir, .{}));
    const h = try device_export.pathHash(new_path);
    const new_dir = try std.fmt.allocPrint(
        alloc,
        "PIONEER/USBANLZ/P{X:0>3}/{X:0>8}",
        .{ h.p_value, h.hash },
    );
    defer alloc.free(new_dir);
    const dat_sub = try std.fmt.allocPrint(alloc, "{s}/ANLZ0000.DAT", .{new_dir});
    defer alloc.free(dat_sub);
    const dat = try tmp.dir.readFileAlloc(io, dat_sub, alloc, .limited(1 << 24));
    defer alloc.free(dat);
    var parsed = try anlz.Anlz.parse(alloc, dat);
    defer parsed.deinit();
    var ppth: ?[]u8 = null;
    defer if (ppth) |p| alloc.free(p);
    for (parsed.sections) |section| switch (section) {
        .path => |p| ppth = try p.path.utf8(alloc),
        else => {},
    };
    try testing.expectEqualStrings(new_path, ppth.?);

    // The row landed with the stable id and the patched values.
    var ex2 = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex2.deinit();
    const lib2 = (try ex2.oneLibrary()).?;
    const c = lib2.contentByPath(new_path).?;
    try testing.expectEqual(@as(i64, 2), c.content_id);
    try testing.expectEqualStrings("Renamed", c.title.?);
    try testing.expectEqual(@as(i64, 14_000), c.bpmx100.?);
    try testing.expectEqualStrings("sub", c.subtitle.?);
    try testing.expectEqualStrings("renamed.mp3", c.fileName.?);
    const want_anlz = try device_export.anlzDevicePath(alloc, new_path);
    defer alloc.free(want_anlz);
    try testing.expectEqualStrings(want_anlz, c.analysisDataFilePath.?);
    try testing.expect(lib2.contentByPath(with_anlz_tracks[0].audio_path) == null);

    // Removal: the disk row cascade-deletes at save. Before it lands,
    // the session already counts the row gone — the read side and a
    // second removal both see the tombstone, not the stale disk.
    try ex2.removeTrack(.fromInt(2), .{});
    try testing.expect((try ex2.trackByPath(new_path)) == null);
    try testing.expect((try ex2.trackById(.fromInt(2))) == null);
    try testing.expectError(error.UnknownTrack, ex2.removeTrack(.fromInt(2), .{}));
    try ex2.save();
    var ex3 = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex3.deinit();
    try testing.expect((try ex3.oneLibrary()).?.contentByPath(new_path) == null);
}

test "OL-only roots round-trip playlists" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyFixtureOlDb(&tmp, io, alloc);

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();

    // The db's own node reads back: one root-level leaf playlist.
    {
        var tree = try ex.playlists();
        defer tree.deinit();
        try testing.expectEqual(@as(usize, 1), tree.roots.len);
        const saved = &tree.roots[0].playlist;
        try testing.expectEqual(device_export.PlaylistNodeId.fromInt(1), saved.id);
        try testing.expectEqualStrings("aaaaa", saved.name);
    }
    const fixture_entries = try ex.playlistTrackIds(alloc, .fromInt(1));
    defer alloc.free(fixture_entries);
    try testing.expectEqualSlices(device_export.TrackId, &.{ .fromInt(1), .fromInt(2) }, fixture_entries);
    try testing.expectError(error.UnknownPlaylist, ex.playlistTrackIds(alloc, .fromInt(999)));

    // Roles and unknown keys validate against the OL rows; the ids mint
    // past the db's own (its high water is 1).
    try testing.expectError(error.UnknownPlaylist, ex.createPlaylist("Orphan", .fromInt(999)));
    const folder = try ex.createPlaylistFolder("Folder", .root);
    const playlist = try ex.createPlaylist("Playlist", folder);
    try testing.expectEqual(device_export.PlaylistNodeId.fromInt(2), folder);
    try testing.expectEqual(device_export.PlaylistNodeId.fromInt(3), playlist);
    try testing.expectError(error.NotAFolder, ex.createPlaylist("Child", playlist));
    try testing.expectError(error.NotAPlaylist, ex.addTrackToPlaylist(folder, .fromInt(1)));
    try testing.expectError(error.UnknownPlaylist, ex.addTrackToPlaylist(.fromInt(999), .fromInt(1)));
    try testing.expectError(error.UnknownTrack, ex.addTrackToPlaylist(playlist, .fromInt(999)));

    // Membership: a disk content id and a minted one.
    const added = try ex.addTrack(.{
        .title = "New",
        .file_path = "/Contents/new.mp3",
    });
    try ex.addTrackToPlaylist(playlist, .fromInt(1));
    try ex.addTrackToPlaylist(playlist, added.id);
    try ex.save();

    // Reopen: the tree and the entries landed with stable ids, and the
    // fixture's own playlist is untouched.
    var ex2 = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex2.deinit();
    {
        var tree = try ex2.playlists();
        defer tree.deinit();
        try testing.expectEqual(@as(usize, 2), tree.roots.len);
        const saved_folder = &tree.roots[1].folder;
        try testing.expectEqual(folder, saved_folder.id);
        try testing.expectEqualStrings("Folder", saved_folder.name);
        try testing.expectEqual(@as(usize, 1), saved_folder.children.len);
        const saved_playlist = &saved_folder.children[0].playlist;
        try testing.expectEqual(playlist, saved_playlist.id);
        try testing.expectEqualStrings("Playlist", saved_playlist.name);
    }
    const entries = try ex2.playlistTrackIds(alloc, playlist);
    defer alloc.free(entries);
    try testing.expectEqualSlices(device_export.TrackId, &.{ .fromInt(1), added.id }, entries);
    const fixture_entries2 = try ex2.playlistTrackIds(alloc, .fromInt(1));
    defer alloc.free(fixture_entries2);
    try testing.expectEqualSlices(device_export.TrackId, &.{ .fromInt(1), .fromInt(2) }, fixture_entries2);

    // A removal tombstones its entries before the save lands the
    // cascade, and the cascade carries them away.
    try ex2.removeTrack(.fromInt(1), .{});
    const tombstoned = try ex2.playlistTrackIds(alloc, .fromInt(1));
    defer alloc.free(tombstoned);
    try testing.expectEqualSlices(device_export.TrackId, &.{.fromInt(2)}, tombstoned);
    try ex2.save();
    var ex3 = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex3.deinit();
    const cascaded = try ex3.playlistTrackIds(alloc, .fromInt(1));
    defer alloc.free(cascaded);
    try testing.expectEqualSlices(device_export.TrackId, &.{.fromInt(2)}, cascaded);
}

fn expectPlaylistTracks(
    ex: *device_export.DeviceExport,
    playlist: device_export.PlaylistNodeId,
    want: []const device_export.TrackId,
) !void {
    const got = try ex.playlistTrackIds(testing.allocator, playlist);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(device_export.TrackId, want, got);
}

test "playlist entries can be removed and re-listed" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var t: [3]device_export.TrackId = undefined;
    var playlist: device_export.PlaylistNodeId = undefined;
    var folder: device_export.PlaylistNodeId = undefined;
    {
        var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
        defer ex.deinit();
        for (&t, 0..) |*id, i| {
            const path = try std.fmt.allocPrint(alloc, "/Contents/{d}.mp3", .{i});
            defer alloc.free(path);
            id.* = (try ex.addTrack(.{ .title = "t", .file_path = path })).id;
        }
        folder = try ex.createPlaylistFolder("F", .root);
        playlist = try ex.createPlaylist("P", .root);
        for ([_]usize{ 0, 1, 2, 0 }) |i| try ex.addTrackToPlaylist(playlist, t[i]);
        try ex.save();
    }
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
        defer ex.deinit();

        // Every entry of the track goes; the change reads back unsaved.
        try ex.removeTrackFromPlaylist(playlist, t[0]);
        try expectPlaylistTracks(&ex, playlist, &.{ t[1], t[2] });
        try ex.removeTrackFromPlaylist(playlist, t[0]);
        try expectPlaylistTracks(&ex, playlist, &.{ t[1], t[2] });

        try ex.addTrackToPlaylist(playlist, t[0]);
        try ex.setPlaylistTracks(playlist, &.{ t[2], t[0], t[1], t[2] });
        try expectPlaylistTracks(&ex, playlist, &.{ t[2], t[0], t[1], t[2] });

        const unknown = device_export.TrackId.fromInt(999);
        try testing.expectError(error.UnknownTrack, ex.setPlaylistTracks(playlist, &.{ t[0], unknown }));
        try testing.expectError(error.NotAPlaylist, ex.setPlaylistTracks(folder, &.{t[0]}));
        try testing.expectError(error.NotAPlaylist, ex.removeTrackFromPlaylist(folder, t[0]));
        try testing.expectError(error.UnknownPlaylist, ex.removeTrackFromPlaylist(.fromInt(999), t[0]));
        try expectPlaylistTracks(&ex, playlist, &.{ t[2], t[0], t[1], t[2] });

        // A later append continues the re-listed playlist.
        try ex.addTrackToPlaylist(playlist, t[1]);
        try ex.save();
    }
    {
        var db = try parseExportPdb(alloc, io, tmp_path);
        defer db.deinit();
        var indices: [5]u32 = undefined;
        var count: usize = 0;
        var it = try db.rowsOf(pdb.PlaylistEntry);
        while (try it.next()) |entry| : (count += 1) indices[count] = entry.entry_index;
        try testing.expectEqual(@as(usize, 5), count);
        std.mem.sort(u32, &indices, {}, std.sort.asc(u32));
        try testing.expectEqualSlices(u32, &.{ 1, 2, 3, 4, 5 }, &indices);
    }
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
        defer ex.deinit();
        try expectPlaylistTracks(&ex, playlist, &.{ t[2], t[0], t[1], t[2], t[1] });

        // A track removed after a re-list leaves it too.
        try ex.setPlaylistTracks(playlist, &.{ t[0], t[1], t[0] });
        try ex.removeTrack(t[0], .{});
        try expectPlaylistTracks(&ex, playlist, &.{t[1]});
        try ex.save();
    }

    if (onelibrary.mode == .off) return;
    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();
    try testing.expectEqual(@as(usize, 1), lib.playlist_contents.len);
    try testing.expectEqual(@as(i64, t[1].int()), lib.playlist_contents[0].content_id.?);
    try testing.expectEqual(@as(i64, 1), lib.playlist_contents[0].sequenceNo.?);
}

test "OL-only roots remove and re-list playlist entries" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyFixtureOlDb(&tmp, io, alloc);

    const one = device_export.TrackId.fromInt(1);
    const two = device_export.TrackId.fromInt(2);
    const saved = device_export.PlaylistNodeId.fromInt(1);
    var fresh: device_export.PlaylistNodeId = undefined;
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
        defer ex.deinit();

        // A playlist on disk loses an entry before the save lands it.
        try ex.removeTrackFromPlaylist(saved, one);
        try expectPlaylistTracks(&ex, saved, &.{two});

        // One created this session re-lists its pending entries.
        fresh = try ex.createPlaylist("Fresh", .root);
        try ex.addTrackToPlaylist(fresh, one);
        try ex.addTrackToPlaylist(fresh, two);
        try ex.setPlaylistTracks(fresh, &.{ two, one, two });
        try ex.addTrackToPlaylist(fresh, one);
        try expectPlaylistTracks(&ex, fresh, &.{ two, one, two, one });

        try testing.expectError(error.UnknownTrack, ex.setPlaylistTracks(fresh, &.{.fromInt(999)}));
        try testing.expectError(error.UnknownPlaylist, ex.removeTrackFromPlaylist(.fromInt(999), one));
        try testing.expectError(error.UnknownPlaylist, ex.setPlaylistTracks(.fromInt(999), &.{one}));
        const folder = try ex.createPlaylistFolder("Folder", .root);
        try testing.expectError(error.NotAPlaylist, ex.setPlaylistTracks(folder, &.{one}));
        try testing.expectError(error.NotAPlaylist, ex.removeTrackFromPlaylist(folder, one));
        try ex.removePlaylistNode(folder);
        try ex.save();
    }
    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    try expectPlaylistTracks(&ex, saved, &.{two});
    try expectPlaylistTracks(&ex, fresh, &.{ two, one, two, one });
}

fn expectChildNames(nodes: []const device_export.PlaylistNode, want: []const []const u8) !void {
    try testing.expectEqual(want.len, nodes.len);
    for (want, nodes) |name, node| try testing.expectEqualStrings(name, switch (node) {
        .folder => |folder| folder.name,
        .playlist => |playlist| playlist.name,
    });
}

test "playlist nodes can be renamed" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var folder: device_export.PlaylistNodeId = undefined;
    var first: device_export.PlaylistNodeId = undefined;
    var second: device_export.PlaylistNodeId = undefined;
    var track: device_export.TrackId = undefined;
    {
        var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
        defer ex.deinit();
        track = (try ex.addTrack(.{ .title = "t", .file_path = "/Contents/t.mp3" })).id;
        folder = try ex.createPlaylistFolder("F", .root);
        first = try ex.createPlaylist("A", folder);
        second = try ex.createPlaylist("B", folder);
        try ex.addTrackToPlaylist(second, track);

        // An unsaved node renames and reads back at once.
        try ex.renamePlaylistNode(second, "Bee");
        var tree = try ex.playlists();
        defer tree.deinit();
        try expectChildNames(tree.roots[0].folder.children, &.{ "A", "Bee" });
        try ex.save();
    }
    {
        // Older writers left every sibling at sort_order 0: a rename
        // must not reorder them.
        var db = try parseExportPdb(alloc, io, tmp_path);
        defer db.deinit();
        var it = try db.rowsOf(pdb.PlaylistTreeNode);
        while (try it.next()) |node| node.sort_order = 0;
        const image = try db.serialize(alloc);
        defer alloc.free(image);
        try tmp.dir.writeFile(io, .{ .sub_path = "PIONEER/rekordbox/export.pdb", .data = image });
    }
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
        defer ex.deinit();
        try ex.renamePlaylistNode(first, "Ay");
        try ex.renamePlaylistNode(folder, "Folder");
        try testing.expectError(error.UnknownPlaylist, ex.renamePlaylistNode(.root, "x"));
        try testing.expectError(error.UnknownPlaylist, ex.renamePlaylistNode(.fromInt(999), "x"));
        {
            var tree = try ex.playlists();
            defer tree.deinit();
            try expectChildNames(tree.roots, &.{"Folder"});
            try expectChildNames(tree.roots[0].folder.children, &.{ "Ay", "Bee" });
        }
        try ex.save();
    }

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ex.deinit();
    var tree = try ex.playlists();
    defer tree.deinit();
    try expectChildNames(tree.roots, &.{"Folder"});
    try testing.expectEqual(folder, tree.roots[0].folder.id);
    try expectChildNames(tree.roots[0].folder.children, &.{ "Ay", "Bee" });
    try testing.expectEqual(first, tree.roots[0].folder.children[0].playlist.id);
    try expectPlaylistTracks(&ex, second, &.{track});
    // A node created next still lands after its renamed siblings.
    _ = try ex.createPlaylist("C", folder);
    var tree2 = try ex.playlists();
    defer tree2.deinit();
    try expectChildNames(tree2.roots[0].folder.children, &.{ "Ay", "Bee", "C" });

    if (onelibrary.mode == .off) return;
    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();
    try testing.expectEqual(@as(usize, 3), lib.playlists.len);
    try testing.expectEqualStrings("Folder", lib.byId(onelibrary.Playlist, folder.int()).?.name.?);
    try testing.expectEqualStrings("Ay", lib.byId(onelibrary.Playlist, first.int()).?.name.?);
    try testing.expectEqualStrings("Bee", lib.byId(onelibrary.Playlist, second.int()).?.name.?);
    try testing.expectEqual(@as(i64, 1), lib.byId(onelibrary.Playlist, folder.int()).?.attribute.?);
}

test "OL-only roots rename playlist nodes" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyFixtureOlDb(&tmp, io, alloc);

    const saved = device_export.PlaylistNodeId.fromInt(1);
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
        defer ex.deinit();
        const fresh = try ex.createPlaylist("Fresh", .root);
        try ex.renamePlaylistNode(saved, "renamed");
        try ex.renamePlaylistNode(saved, "renamed twice");
        try ex.renamePlaylistNode(fresh, "Fresher");
        try testing.expectError(error.UnknownPlaylist, ex.renamePlaylistNode(.fromInt(999), "x"));
        var tree = try ex.playlists();
        defer tree.deinit();
        try expectChildNames(tree.roots, &.{ "renamed twice", "Fresher" });
        try ex.save();
    }
    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    var tree = try ex.playlists();
    defer tree.deinit();
    try expectChildNames(tree.roots, &.{ "renamed twice", "Fresher" });
    try testing.expectEqual(saved, tree.roots[0].playlist.id);
    try expectPlaylistTracks(&ex, saved, &.{ .fromInt(1), .fromInt(2) });
}

test "playlist nodes can be removed with their subtree" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var track: device_export.TrackId = undefined;
    var folder: device_export.PlaylistNodeId = undefined;
    var inner: device_export.PlaylistNodeId = undefined;
    var deep: device_export.PlaylistNodeId = undefined;
    var top: device_export.PlaylistNodeId = undefined;
    {
        var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
        defer ex.deinit();
        track = (try ex.addTrack(.{ .title = "t", .file_path = "/Contents/t.mp3" })).id;
        folder = try ex.createPlaylistFolder("F", .root);
        const a = try ex.createPlaylist("A", folder);
        inner = try ex.createPlaylistFolder("G", folder);
        deep = try ex.createPlaylist("B", inner);
        top = try ex.createPlaylist("Top", .root);
        for ([_]device_export.PlaylistNodeId{ a, deep, top }) |playlist|
            try ex.addTrackToPlaylist(playlist, track);
        try ex.save();
    }
    var newer: device_export.PlaylistNodeId = undefined;
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
        defer ex.deinit();

        try ex.removePlaylistNode(folder);
        {
            var tree = try ex.playlists();
            defer tree.deinit();
            try expectChildNames(tree.roots, &.{"Top"});
        }
        try testing.expectError(error.UnknownPlaylist, ex.playlistTrackIds(alloc, deep));
        try testing.expectError(error.UnknownPlaylist, ex.addTrackToPlaylist(deep, track));
        try testing.expectError(error.UnknownPlaylist, ex.createPlaylist("x", inner));
        try testing.expectError(error.UnknownPlaylist, ex.removePlaylistNode(folder));
        try testing.expectError(error.UnknownPlaylist, ex.removePlaylistNode(.root));

        // Ids are not reused, and a node that never saved goes too.
        newer = try ex.createPlaylist("New", .root);
        try testing.expect(newer.int() > top.int());
        const unsaved = try ex.createPlaylist("Unsaved", .root);
        try ex.addTrackToPlaylist(unsaved, track);
        try ex.removePlaylistNode(unsaved);
        try ex.removePlaylistNode(top);
        try ex.save();
    }
    {
        var db = try parseExportPdb(alloc, io, tmp_path);
        defer db.deinit();
        var nodes: usize = 0;
        var it = try db.rowsOf(pdb.PlaylistTreeNode);
        while (try it.next()) |node| : (nodes += 1) {
            try testing.expectEqual(newer.int(), node.id);
            try testing.expectEqual(@as(u32, 0), node.sort_order);
        }
        try testing.expectEqual(@as(usize, 1), nodes);
        var entries: usize = 0;
        var et = try db.rowsOf(pdb.PlaylistEntry);
        while (try et.next()) |_| entries += 1;
        try testing.expectEqual(@as(usize, 0), entries);
        var tracks: usize = 0;
        var tt = try db.rowsOf(pdb.Track);
        while (try tt.next()) |_| tracks += 1;
        try testing.expectEqual(@as(usize, 1), tracks);
    }

    if (onelibrary.mode == .off) return;
    const db_path = try tmpOlDbPath(&tmp, alloc);
    defer alloc.free(db_path);
    var db = try onelibrary.Db.open(io, db_path);
    defer db.close();
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();
    try testing.expectEqual(@as(usize, 1), lib.playlists.len);
    try testing.expectEqual(@as(i64, newer.int()), lib.playlists[0].playlist_id);
    try testing.expectEqual(@as(usize, 0), lib.playlist_contents.len);
    try testing.expectEqual(@as(usize, 1), lib.contents.len);
}

test "OL-only roots remove playlist nodes" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyFixtureOlDb(&tmp, io, alloc);

    const one = device_export.TrackId.fromInt(1);
    const saved = device_export.PlaylistNodeId.fromInt(1);
    var folder: device_export.PlaylistNodeId = undefined;
    var child: device_export.PlaylistNodeId = undefined;
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
        defer ex.deinit();
        folder = try ex.createPlaylistFolder("F", .root);
        child = try ex.createPlaylist("C", folder);
        try ex.addTrackToPlaylist(child, one);
        try ex.save();
    }
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
        defer ex.deinit();
        try ex.removePlaylistNode(folder);
        try testing.expectError(error.UnknownPlaylist, ex.playlistTrackIds(alloc, child));
        try testing.expectError(error.UnknownPlaylist, ex.addTrackToPlaylist(child, one));
        try testing.expectError(error.UnknownPlaylist, ex.removePlaylistNode(child));

        const unsaved = try ex.createPlaylist("Unsaved", .root);
        try ex.addTrackToPlaylist(unsaved, one);
        try ex.removePlaylistNode(unsaved);
        const kept = try ex.createPlaylist("Kept", .root);
        try ex.addTrackToPlaylist(kept, one);
        try ex.removePlaylistNode(saved);

        var tree = try ex.playlists();
        defer tree.deinit();
        try expectChildNames(tree.roots, &.{"Kept"});
        try testing.expectError(error.UnknownPlaylist, ex.playlistTrackIds(alloc, saved));
        try testing.expectError(error.UnknownPlaylist, ex.playlistTrackIds(alloc, unsaved));
        try ex.save();
    }
    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    var tree = try ex.playlists();
    defer tree.deinit();
    try expectChildNames(tree.roots, &.{"Kept"});
    try expectPlaylistTracks(&ex, tree.roots[0].playlist.id, &.{one});
    try testing.expectError(error.UnknownPlaylist, ex.playlistTrackIds(alloc, saved));
    try testing.expectError(error.UnknownPlaylist, ex.playlistTrackIds(alloc, child));
    const lib = (try ex.oneLibrary()).?;
    try testing.expectEqual(@as(usize, 1), lib.playlists.len);
    try testing.expectEqual(@as(usize, 1), lib.playlist_contents.len);
    try testing.expectEqual(@as(usize, 2), lib.contents.len);
}

test "playlist nodes can be moved and reordered" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer alloc.free(tmp_path);

    var folder: device_export.PlaylistNodeId = undefined;
    var inner: device_export.PlaylistNodeId = undefined;
    var c: device_export.PlaylistNodeId = undefined;
    var x: device_export.PlaylistNodeId = undefined;
    var y: device_export.PlaylistNodeId = undefined;
    var z: device_export.PlaylistNodeId = undefined;
    var track: device_export.TrackId = undefined;
    {
        var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), tmp_path, .{});
        defer ex.deinit();
        track = (try ex.addTrack(.{ .title = "t", .file_path = "/Contents/t.mp3" })).id;
        folder = try ex.createPlaylistFolder("F", .root);
        c = try ex.createPlaylist("C", folder);
        inner = try ex.createPlaylistFolder("G", folder);
        x = try ex.createPlaylist("X", .root);
        y = try ex.createPlaylist("Y", .root);
        z = try ex.createPlaylist("Z", .root);
        try ex.addTrackToPlaylist(x, track);
        try ex.save();
    }
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
        defer ex.deinit();

        try ex.movePlaylistNode(z, .root, 0);
        try ex.movePlaylistNode(x, folder, 0);
        try ex.movePlaylistNode(y, folder, 99);
        // Within one parent the position counts the other children.
        try ex.movePlaylistNode(c, folder, 2);

        try testing.expectError(error.CyclicMove, ex.movePlaylistNode(folder, folder, 0));
        try testing.expectError(error.CyclicMove, ex.movePlaylistNode(folder, inner, 0));
        try testing.expectError(error.NotAFolder, ex.movePlaylistNode(z, x, 0));
        try testing.expectError(error.UnknownPlaylist, ex.movePlaylistNode(z, .fromInt(999), 0));
        try testing.expectError(error.UnknownPlaylist, ex.movePlaylistNode(.fromInt(999), .root, 0));
        // An unknown node is reported before the parent is looked at.
        try testing.expectError(error.UnknownPlaylist, ex.movePlaylistNode(.fromInt(999), x, 0));

        var tree = try ex.playlists();
        defer tree.deinit();
        try expectChildNames(tree.roots, &.{ "Z", "F" });
        try expectChildNames(tree.roots[1].folder.children, &.{ "X", "G", "C", "Y" });
        try ex.save();
    }
    {
        var db = try parseExportPdb(alloc, io, tmp_path);
        defer db.deinit();
        var it = try db.rowsOf(pdb.PlaylistTreeNode);
        while (try it.next()) |node| {
            const name = try node.name.utf8(alloc);
            defer alloc.free(name);
            const want: struct { parent: u32, sort: u32 } = switch (name[0]) {
                'Z' => .{ .parent = 0, .sort = 0 },
                'F' => .{ .parent = 0, .sort = 1 },
                'X' => .{ .parent = folder.int(), .sort = 0 },
                'G' => .{ .parent = folder.int(), .sort = 1 },
                'C' => .{ .parent = folder.int(), .sort = 2 },
                'Y' => .{ .parent = folder.int(), .sort = 3 },
                else => unreachable,
            };
            try testing.expectEqual(want.parent, node.parent_id);
            try testing.expectEqual(want.sort, node.sort_order);
        }
    }
    {
        // A folder carries its subtree; new nodes land after the moved ones.
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
        defer ex.deinit();
        try ex.movePlaylistNode(inner, .root, 0);
        try ex.movePlaylistNode(folder, inner, 0);
        _ = try ex.createPlaylist("Last", inner);
        var tree = try ex.playlists();
        defer tree.deinit();
        try expectChildNames(tree.roots, &.{ "G", "Z" });
        try expectChildNames(tree.roots[0].folder.children, &.{ "F", "Last" });
        try expectChildNames(tree.roots[0].folder.children[0].folder.children, &.{ "X", "C", "Y" });
        try expectPlaylistTracks(&ex, x, &.{track});
        try ex.save();
    }

    if (onelibrary.mode == .off) return;
    // Without its pdb the export reads through the OL db.
    try tmp.dir.deleteFile(io, "PIONEER/rekordbox/export.pdb");
    var ol_only = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), tmp_path);
    defer ol_only.deinit();
    var tree = try ol_only.playlists();
    defer tree.deinit();
    try expectChildNames(tree.roots, &.{ "G", "Z" });
    try expectChildNames(tree.roots[0].folder.children, &.{ "F", "Last" });
    try expectChildNames(tree.roots[0].folder.children[0].folder.children, &.{ "X", "C", "Y" });
}

test "OL-only roots move playlist nodes" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyFixtureOlDb(&tmp, io, alloc);

    const saved = device_export.PlaylistNodeId.fromInt(1);
    var folder: device_export.PlaylistNodeId = undefined;
    var q: device_export.PlaylistNodeId = undefined;
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
        defer ex.deinit();
        folder = try ex.createPlaylistFolder("F", .root);
        _ = try ex.createPlaylist("P", .root);
        q = try ex.createPlaylist("Q", .root);
        try ex.save();
    }
    {
        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
        defer ex.deinit();
        try ex.movePlaylistNode(saved, folder, 0);
        try ex.movePlaylistNode(q, .root, 0);
        const inner = try ex.createPlaylistFolder("G", folder);
        try ex.movePlaylistNode(inner, folder, 0);
        try testing.expectError(error.CyclicMove, ex.movePlaylistNode(folder, inner, 0));
        try testing.expectError(error.NotAFolder, ex.movePlaylistNode(q, saved, 0));
        try testing.expectError(error.UnknownPlaylist, ex.movePlaylistNode(q, .fromInt(999), 0));
        try testing.expectError(error.UnknownPlaylist, ex.movePlaylistNode(.fromInt(999), .root, 0));
        var tree = try ex.playlists();
        defer tree.deinit();
        try expectChildNames(tree.roots, &.{ "Q", "F", "P" });
        try expectChildNames(tree.roots[1].folder.children, &.{ "G", "aaaaa" });
        try ex.save();
    }
    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    var tree = try ex.playlists();
    defer tree.deinit();
    try expectChildNames(tree.roots, &.{ "Q", "F", "P" });
    try expectChildNames(tree.roots[1].folder.children, &.{ "G", "aaaaa" });
    try expectPlaylistTracks(&ex, saved, &.{ .fromInt(1), .fromInt(2) });
}

test "playlistTrackIds returns entries in order" {
    const alloc = testing.allocator;
    const io = testing.io;

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), "testdata/complete_export/with_anlz");
    defer ex.deinit();

    const entries = try ex.playlistTrackIds(alloc, .fromInt(1));
    defer alloc.free(entries);
    try testing.expectEqualSlices(device_export.TrackId, &.{ .fromInt(1), .fromInt(2) }, entries);

    try testing.expectError(error.UnknownPlaylist, ex.playlistTrackIds(alloc, .fromInt(999)));
}

test "list reads tell an empty list from an id that does not fit" {
    const alloc = testing.allocator;
    const io = testing.io;

    const Root = enum { pdb, ol_only };
    for ([_]Root{ .pdb, .ol_only }) |kind| {
        if (kind == .ol_only and onelibrary.mode == .off) continue;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmpExportPath(&tmp, alloc);
        defer alloc.free(root);
        if (kind == .ol_only) try copyFixtureOlDb(&tmp, io, alloc);

        var track: device_export.TrackId = undefined;
        var folder: device_export.PlaylistNodeId = undefined;
        var playlist: device_export.PlaylistNodeId = undefined;
        var session: device_export.HistoryId = undefined;
        // Unsaved first, then from the files.
        for (0..2) |round| {
            var ex = if (round == 0 and kind == .pdb)
                try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), root, .{})
            else
                try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
            defer ex.deinit();
            if (round == 0) {
                track = (try ex.addTrack(.{ .title = "t", .file_path = "/Contents/list-reads.mp3" })).id;
                folder = try ex.createPlaylistFolder("Folder", .root);
                playlist = try ex.createPlaylist("Empty", folder);
                session = try ex.createHistorySession("HISTORY 900");
            }

            const entries = try ex.playlistTrackIds(alloc, playlist);
            defer alloc.free(entries);
            try testing.expectEqual(@as(usize, 0), entries.len);
            try testing.expectError(error.NotAPlaylist, ex.playlistTrackIds(alloc, folder));
            try testing.expectError(error.UnknownPlaylist, ex.playlistTrackIds(alloc, .fromInt(999_999)));
            try testing.expectError(error.UnknownPlaylist, ex.playlistTrackIds(alloc, .root));

            const played = try ex.historyTrackIds(alloc, session);
            defer alloc.free(played);
            try testing.expectEqual(@as(usize, 0), played.len);
            try testing.expectError(error.UnknownHistorySession, ex.historyTrackIds(alloc, .fromInt(999_999)));

            const tags = try ex.trackTagIds(alloc, track);
            defer alloc.free(tags);
            try testing.expectEqual(@as(usize, 0), tags.len);
            try testing.expectError(error.UnknownTrack, ex.trackTagIds(alloc, .fromInt(999_999)));

            if (round == 0) try ex.save();
        }
    }
}

test "updateTrack patches both databases and preserves untouched fields" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyWithAnlzFixture(&tmp, io, alloc);

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    try ex.updateTrack(.fromInt(2), .{
        .title = "Bako (Remaster)",
        .artist = "Someone Else",
        .tempo = 130.0,
        .rating = 5,
        .comment = "still nice",
        .subtitle = "the b side",
        .publish_track_information = false,
        .analyze_date = "2026-08-31",
    });
    try ex.save();

    // A fresh handle sees the landed state.
    var reopened = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer reopened.deinit();
    var record = (try reopened.trackByPath(
        "/Contents/Reboot/www.electronicfresh.com/01. Reboot - Bako (Original Mix).mp3",
    )).?;
    defer record.deinit();
    const v = &record.view;
    try testing.expectEqual(device_export.TrackId.fromInt(2), v.id);
    try testing.expectEqualStrings("Bako (Remaster)", v.title);
    try testing.expectEqualStrings("Someone Else", v.artist);
    try testing.expectEqual(@as(f32, 130.0), v.tempo);
    try testing.expectEqual(@as(u8, 5), v.rating);
    try testing.expect(!v.publish_track_information);
    try testing.expectEqualStrings("2026-08-31", v.analyze_date);

    // The row's device constants survive a patch, unlike a fresh row's.
    var raw_db = try parseExportPdb(alloc, io, root);
    defer raw_db.deinit();
    var track_it = try raw_db.rowsOf(pdb.Track);
    while (try track_it.next()) |track| {
        if (track.id != 2) continue;
        try testing.expectEqual(@as(u32, 788_224), track.bitmask);
        try testing.expectEqual(@as(u16, 41), track.unknown5);
    }

    if (onelibrary.mode != .off) {
        const lib = (try reopened.oneLibrary()).?;
        const content = lib.contentByPath(
            "/Contents/Reboot/www.electronicfresh.com/01. Reboot - Bako (Original Mix).mp3",
        ).?;
        try testing.expectEqualStrings("Bako (Remaster)", content.title.?);
        try testing.expectEqualStrings("the b side", content.subtitle.?);
        try testing.expectEqualStrings("still nice", content.djComment.?);
        try testing.expectEqual(@as(i64, 13_000), content.bpmx100.?);
        try testing.expectEqual(@as(i64, 5), content.rating.?);
        // Untouched OL columns keep their values.
        try testing.expectEqualStrings("2026-07-16", content.dateCreated.?);
        try testing.expectEqualStrings(
            "Someone Else",
            lib.byId(onelibrary.Artist, content.artist_id_artist.?).?.name.?,
        );
    }
}

test "updateTrack grows and shrinks a string on a row read from disk" {
    const alloc = testing.allocator;
    const io = testing.io;

    const titles = [_][]const u8{
        // Longer than the title on disk, then shorter, then one that
        // leaves ASCII and so changes the string's encoding.
        "Bako (Original Mix) [the long way round, remastered]",
        "B",
        "Bako (Versió llarga, remasteritzada)",
    };
    for (titles) |title| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmpExportPath(&tmp, alloc);
        defer alloc.free(root);
        try copyWithAnlzFixture(&tmp, io, alloc);

        var before_db = try parseExportPdb(alloc, io, root);
        defer before_db.deinit();
        var before: ?*const pdb.Track = null;
        var before_it = try before_db.rowsOf(pdb.Track);
        while (try before_it.next()) |track| {
            if (track.id == 2) before = track;
        }

        {
            var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
            defer ex.deinit();
            try ex.updateTrack(.fromInt(2), .{ .title = title });
            try ex.save();
        }

        var after_db = try parseExportPdb(alloc, io, root);
        defer after_db.deinit();
        var after: ?*const pdb.Track = null;
        var after_it = try after_db.rowsOf(pdb.Track);
        while (try after_it.next()) |track| {
            if (track.id == 2) after = track;
        }

        // The title landed whole, and no neighbour was written over.
        const was = before.?.offsets.inner;
        const now = after.?.offsets.inner;
        inline for (@typeInfo(pdb.TrackStrings).@"struct".field_names) |field_name| {
            const got = try @field(now, field_name).utf8(alloc);
            defer alloc.free(got);
            if (comptime std.mem.eql(u8, field_name, "title")) {
                try testing.expectEqualStrings(title, got);
            } else {
                const want = try @field(was, field_name).utf8(alloc);
                defer alloc.free(want);
                // The comment may gain the row-minimum padding.
                if (comptime std.mem.eql(u8, field_name, "comment"))
                    try testing.expectEqualStrings(
                        std.mem.trimEnd(u8, want, " "),
                        std.mem.trimEnd(u8, got, " "),
                    )
                else
                    try testing.expectEqualStrings(want, got);
            }
        }
    }
}

test "updateTrack rejects an unknown track and a bad string" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyWithAnlzFixture(&tmp, io, alloc);

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    try testing.expectError(error.UnknownTrack, ex.updateTrack(.fromInt(999), .{ .rating = 5 }));

    const long_title = try alloc.alloc(u8, 32_768);
    defer alloc.free(long_title);
    @memset(long_title, 'a');
    try testing.expectError(error.TooLong, ex.updateTrack(.fromInt(2), .{ .title = long_title }));

    // The failed patch changed nothing.
    var record = (try ex.trackByPath(
        "/Contents/Reboot/www.electronicfresh.com/01. Reboot - Bako (Original Mix).mp3",
    )).?;
    defer record.deinit();
    try testing.expectEqualStrings("Bako (Original Mix)", record.view.title);
}

test "a file_path patch renames: the row, the mirror, and the analysis files move" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyWithAnlzFixture(&tmp, io, alloc);

    const old_path = "/Contents/Reboot/www.electronicfresh.com/01. Reboot - Bako (Original Mix).mp3";
    const new_path = "/Contents/Renamed/Bako.mp3";

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    // The rename rides along a field patch, in one call.
    try ex.updateTrack(.fromInt(2), .{ .file_path = new_path, .title = "Bako" });
    // The dedup key already follows the new path, before any save.
    const dup = try ex.addTrack(.{ .title = "Bako (Original Mix)", .file_path = new_path });
    try testing.expect(!dup.is_new);
    try testing.expectEqual(device_export.TrackId.fromInt(2), dup.id);
    try ex.save();

    // A fresh handle sees the landed rename.
    var reopened = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer reopened.deinit();
    try testing.expect((try reopened.trackByPath(old_path)) == null);
    var record = (try reopened.trackByPath(new_path)).?;
    defer record.deinit();
    try testing.expectEqual(device_export.TrackId.fromInt(2), record.view.id);
    try testing.expectEqualStrings("Bako", record.view.title);
    try testing.expectEqualStrings("Bako.mp3", record.view.filename);
    try testing.expect(record.view.has_analysis);

    // The pdb's analyze_path matches what players recompute from the
    // new path.
    const want_anlz = try device_export.anlzDevicePath(alloc, new_path);
    defer alloc.free(want_anlz);
    var raw_db = try parseExportPdb(alloc, io, root);
    defer raw_db.deinit();
    var track_it = try raw_db.rowsOf(pdb.Track);
    while (try track_it.next()) |track| {
        if (track.id != 2) continue;
        const got = try track.offsets.inner.analyze_path.utf8(alloc);
        defer alloc.free(got);
        try testing.expectEqualStrings(want_anlz, got);
    }

    // The analysis files live where the new path hashes to, the PPTH
    // inside names the new path, and the old directory is gone.
    const old_h = try device_export.pathHash(old_path);
    const new_h = try device_export.pathHash(new_path);
    const old_dir = try std.fmt.allocPrint(
        alloc,
        "PIONEER/USBANLZ/P{X:0>3}/{X:0>8}",
        .{ old_h.p_value, old_h.hash },
    );
    defer alloc.free(old_dir);
    const new_dir = try std.fmt.allocPrint(
        alloc,
        "PIONEER/USBANLZ/P{X:0>3}/{X:0>8}",
        .{ new_h.p_value, new_h.hash },
    );
    defer alloc.free(new_dir);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, old_dir, .{}));

    const dat_sub = try std.fmt.allocPrint(alloc, "{s}/ANLZ0000.DAT", .{new_dir});
    defer alloc.free(dat_sub);
    const dat = try tmp.dir.readFileAlloc(io, dat_sub, alloc, .limited(1 << 24));
    defer alloc.free(dat);
    var parsed = try anlz.Anlz.parse(alloc, dat);
    defer parsed.deinit();
    var ppth: ?[]u8 = null;
    defer if (ppth) |p| alloc.free(p);
    for (parsed.sections) |section| switch (section) {
        .path => |p| ppth = try p.path.utf8(alloc),
        else => {},
    };
    try testing.expectEqualStrings(new_path, ppth.?);

    if (onelibrary.mode != .off) {
        const lib = (try reopened.oneLibrary()).?;
        try testing.expect(lib.contentByPath(old_path) == null);
        const content = lib.contentByPath(new_path).?;
        try testing.expectEqual(@as(i64, 2), content.content_id);
        try testing.expectEqualStrings("Bako", content.title.?);
        try testing.expectEqualStrings("Bako.mp3", content.fileName.?);
        const want_ol_anlz = try device_export.anlzDevicePath(alloc, new_path);
        defer alloc.free(want_ol_anlz);
        try testing.expectEqualStrings(want_ol_anlz, content.analysisDataFilePath.?);
    }
}

test "a file_path patch rejects duplicate paths, malformed paths, and occupied targets" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyWithAnlzFixture(&tmp, io, alloc);

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();

    // The other track's path is taken.
    try testing.expectError(
        error.DuplicatePath,
        ex.updateTrack(
            .fromInt(2),
            .{ .file_path = "/Contents/Reboot/www.electronicfresh.com/03. Reboot - Assign The Source (Remaster).mp3" },
        ),
    );
    // The path coordinate is device-absolute.
    try testing.expectError(error.InvalidPath, ex.updateTrack(.fromInt(2), .{ .file_path = "Contents/Bako.mp3" }));
    try testing.expectError(error.InvalidPath, ex.updateTrack(.fromInt(2), .{ .file_path = "" }));

    // A target directory another analysis already occupies is refused,
    // without a way through: clobbering would destroy that analysis.
    const old_path = "/Contents/Reboot/www.electronicfresh.com/01. Reboot - Bako (Original Mix).mp3";
    const new_path = "/Contents/Renamed/Bako.mp3";
    const h = try device_export.pathHash(new_path);
    const anlz_dir = try std.fmt.allocPrint(
        alloc,
        "PIONEER/USBANLZ/P{X:0>3}/{X:0>8}",
        .{ h.p_value, h.hash },
    );
    defer alloc.free(anlz_dir);
    try tmp.dir.createDirPath(io, anlz_dir);
    const target_dat = try std.fmt.allocPrint(alloc, "{s}/ANLZ0000.DAT", .{anlz_dir});
    defer alloc.free(target_dat);
    try tmp.dir.writeFile(io, .{ .sub_path = target_dat, .data = "occupied" });
    try testing.expectError(error.AnalysisPathCollision, ex.updateTrack(.fromInt(2), .{ .file_path = new_path }));
    // The refusal is final: the track keeps its old path.
    try testing.expect((try ex.trackByPath(new_path)) == null);
    var record = (try ex.trackByPath(old_path)).?;
    defer record.deinit();
    try testing.expectEqual(device_export.TrackId.fromInt(2), record.view.id);
}

test "a pending rename retargets queued analysis before the first save" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);

    var beats = [1]anlz.Beat{.{ .beat_number = 1, .tempo = 12_800, .time = 0 }};
    const input = anlz.Analysis{ .beats = &beats };

    const first_path = "/Contents/test.mp3";
    const renamed_path = "/Contents/renamed.mp3";

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), root, .{});
    defer ex.deinit();
    _ = try ex.addTrack(.{ .title = "test", .file_path = first_path, .analysis = &input });
    try ex.updateTrack(.fromInt(1), .{ .file_path = renamed_path });
    try ex.save();

    // Nothing under the original hash; the DAT under the new hash names
    // the new path.
    const old_h = try device_export.pathHash(first_path);
    const new_h = try device_export.pathHash(renamed_path);
    const old_dir = try std.fmt.allocPrint(
        alloc,
        "PIONEER/USBANLZ/P{X:0>3}/{X:0>8}",
        .{ old_h.p_value, old_h.hash },
    );
    defer alloc.free(old_dir);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, old_dir, .{}));

    const dat_sub = try std.fmt.allocPrint(
        alloc,
        "PIONEER/USBANLZ/P{X:0>3}/{X:0>8}/ANLZ0000.DAT",
        .{ new_h.p_value, new_h.hash },
    );
    defer alloc.free(dat_sub);
    const dat = try tmp.dir.readFileAlloc(io, dat_sub, alloc, .limited(1 << 24));
    defer alloc.free(dat);
    var parsed = try anlz.Anlz.parse(alloc, dat);
    defer parsed.deinit();
    for (parsed.sections) |section| switch (section) {
        .path => |p| {
            const got = try p.path.utf8(alloc);
            defer alloc.free(got);
            try testing.expectEqualStrings(renamed_path, got);
        },
        else => {},
    };
}

/// The temp-dir sub path of sibling `name` in the analysis directory
/// `audio_path` hashes onto.
fn anlzSubPath(alloc: std.mem.Allocator, audio_path: []const u8, name: []const u8) ![]u8 {
    const h = try device_export.pathHash(audio_path);
    return std.fmt.allocPrint(
        alloc,
        "PIONEER/USBANLZ/P{X:0>3}/{X:0>8}/{s}",
        .{ h.p_value, h.hash, name },
    );
}

/// Expects the saved `.DAT` of `audio_path` to name that path and to
/// carry a one-beat grid at `tempo` — the marker the re-analysis tests
/// tell their analyses apart by.
fn expectDatBeatTempo(
    tmp: *testing.TmpDir,
    io: std.Io,
    alloc: std.mem.Allocator,
    audio_path: []const u8,
    tempo: u16,
) !void {
    const sub = try anlzSubPath(alloc, audio_path, "ANLZ0000.DAT");
    defer alloc.free(sub);
    const dat = try tmp.dir.readFileAlloc(io, sub, alloc, .limited(1 << 24));
    defer alloc.free(dat);
    var parsed = try anlz.Anlz.parse(alloc, dat);
    defer parsed.deinit();
    const got = try parsed.findSection(.path).?.path.utf8(alloc);
    defer alloc.free(got);
    try testing.expectEqualStrings(audio_path, got);
    const grid = parsed.findSection(.beat_grid).?;
    try testing.expectEqual(@as(usize, 1), grid.beats.len);
    try testing.expectEqual(tempo, grid.beats[0].tempo);
}

fn expectNoAnlzSibling(
    tmp: *testing.TmpDir,
    io: std.Io,
    alloc: std.mem.Allocator,
    audio_path: []const u8,
    name: []const u8,
) !void {
    const sub = try anlzSubPath(alloc, audio_path, name);
    defer alloc.free(sub);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, sub, .{}));
}

test "an analysis patch replaces the files and keeps the track" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyWithAnlzFixture(&tmp, io, alloc);

    const path = with_anlz_tracks[0].audio_path;
    var beats = [1]anlz.Beat{.{ .beat_number = 1, .tempo = 14_000, .time = 0 }};
    const input = anlz.Analysis{ .beats = &beats };

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    var before = (try ex.trackByPath(path)).?;
    defer before.deinit();
    const id = before.view.id;
    const playlists_before = try ex.playlistTrackIds(alloc, .fromInt(1));
    defer alloc.free(playlists_before);

    // The fixture track carries all three siblings.
    const two_ex = try anlzSubPath(alloc, path, "ANLZ0000.2EX");
    defer alloc.free(two_ex);
    try tmp.dir.access(io, two_ex, .{});

    try ex.updateTrack(id, .{ .analysis = &input });
    try ex.save();

    // The new analysis is DAT-only: the DAT is the new one, with nothing
    // of the old file's sections, and the siblings it lacks are gone.
    try expectDatBeatTempo(&tmp, io, alloc, path, 14_000);
    const dat_sub = try anlzSubPath(alloc, path, "ANLZ0000.DAT");
    defer alloc.free(dat_sub);
    const dat = try tmp.dir.readFileAlloc(io, dat_sub, alloc, .limited(1 << 24));
    defer alloc.free(dat);
    var parsed = try anlz.Anlz.parse(alloc, dat);
    defer parsed.deinit();
    try testing.expect(parsed.findSection(.waveform_preview) == null);
    try expectNoAnlzSibling(&tmp, io, alloc, path, "ANLZ0000.EXT");
    try expectNoAnlzSibling(&tmp, io, alloc, path, "ANLZ0000.2EX");

    var reopened = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer reopened.deinit();
    var after = (try reopened.trackByPath(path)).?;
    defer after.deinit();
    try testing.expectEqual(id, after.view.id);
    try testing.expect(after.view.has_analysis);
    const playlists_after = try reopened.playlistTrackIds(alloc, .fromInt(1));
    defer alloc.free(playlists_after);
    try testing.expectEqualSlices(device_export.TrackId, playlists_before, playlists_after);
}

/// Reads the three analysis siblings of `audio_path` under `tmp`. The
/// caller frees each.
fn readAnlzSiblings(
    tmp: *testing.TmpDir,
    io: std.Io,
    alloc: std.mem.Allocator,
    audio_path: []const u8,
) ![3][]u8 {
    var images: [3][]u8 = undefined;
    var n: usize = 0;
    errdefer for (images[0..n]) |image| alloc.free(image);
    for ([_][]const u8{ "ANLZ0000.DAT", "ANLZ0000.EXT", "ANLZ0000.2EX" }) |name| {
        const sub = try anlzSubPath(alloc, audio_path, name);
        defer alloc.free(sub);
        images[n] = try tmp.dir.readFileAlloc(io, sub, alloc, .limited(1 << 24));
        n += 1;
    }
    return images;
}

test "a track's analysis patched back unchanged leaves its files byte-identical" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyWithAnlzFixture(&tmp, io, alloc);

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    for (with_anlz_tracks) |track| {
        const before = try readAnlzSiblings(&tmp, io, alloc, track.audio_path);
        defer for (before) |image| alloc.free(image);

        var rec = (try ex.trackByPath(track.audio_path)).?;
        defer rec.deinit();
        var parsed = (try ex.trackAnalysis(rec.view.id)).?;
        defer parsed.deinit();
        try testing.expect(parsed.analysis.beats.?.len > 0);
        try testing.expect(parsed.analysis.vbr != null);
        try testing.expect(parsed.analysis.detail_mono != null);
        try testing.expect(parsed.analysis.band3_detail != null);

        try ex.updateTrack(rec.view.id, .{ .analysis = &parsed.analysis });
        try ex.save();

        const after = try readAnlzSiblings(&tmp, io, alloc, track.audio_path);
        defer for (after) |image| alloc.free(image);
        for (before, after) |want, got| try testing.expectEqualSlices(u8, want, got);
    }
}

test "an edited analysis keeps the sections it did not touch" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyWithAnlzFixture(&tmp, io, alloc);

    const path = with_anlz_tracks[0].audio_path;
    const before = try readAnlzSiblings(&tmp, io, alloc, path);
    defer for (before) |image| alloc.free(image);

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    var rec = (try ex.trackByPath(path)).?;
    defer rec.deinit();
    var parsed = (try ex.trackAnalysis(rec.view.id)).?;
    defer parsed.deinit();

    // One more memory cue, allocated from the result's own arena.
    const old = parsed.analysis.memory_cues.?;
    const grown = try parsed.arena.allocator().alloc(anlz.Cue, old.len + 1);
    @memcpy(grown[0..old.len], old);
    grown[old.len] = .{ .time = 12_345 };
    parsed.analysis.memory_cues = grown;
    try ex.updateTrack(rec.view.id, .{ .analysis = &parsed.analysis });
    try ex.save();

    const after = try readAnlzSiblings(&tmp, io, alloc, path);
    defer for (after) |image| alloc.free(image);
    try testing.expectEqualSlices(u8, before[1], after[1]);
    try testing.expectEqualSlices(u8, before[2], after[2]);

    var was = try anlz.Anlz.parse(alloc, before[0]);
    defer was.deinit();
    var now = try anlz.Anlz.parse(alloc, after[0]);
    defer now.deinit();
    try testing.expectEqual(was.sections.len, now.sections.len);
    try testing.expectEqualSlices(u8, was.findSection(.vbr).?.data, now.findSection(.vbr).?.data);
    try testing.expectEqualSlices(anlz.Beat, was.findSection(.beat_grid).?.beats, now.findSection(.beat_grid).?.beats);
    const memory = now.sections[now.sections.len - 1].cue_list;
    try testing.expectEqual(anlz.CueListType.memory_cues, memory.list_type);
    try testing.expectEqual(old.len + 1, memory.cues.len);
    try testing.expectEqual(@as(u32, 12_345), memory.cues[old.len].time);
}

test "trackAnalysis tells an unknown track from one without analysis" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);

    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), root, .{});
    defer ex.deinit();
    const bare = try ex.addTrack(.{ .title = "bare", .file_path = "/Contents/bare.mp3" });
    try testing.expect((try ex.trackAnalysis(bare.id)) == null);
    try testing.expectError(error.UnknownTrack, ex.trackAnalysis(.fromInt(bare.id.int() + 100)));

    // A queued analysis is readable before the save that writes it, and
    // from the files after.
    var beats = [1]anlz.Beat{.{ .beat_number = 1, .tempo = 14_000, .time = 0 }};
    var band3_preview = [1]anlz.Waveform3BandColumn{.{ .energy_low = 1 }};
    const input = anlz.Analysis{ .beats = &beats, .band3_preview = &band3_preview };
    const analysed = try ex.addTrack(.{
        .title = "analysed",
        .file_path = "/Contents/analysed.mp3",
        .analysis = &input,
    });
    for (0..2) |round| {
        var parsed = (try ex.trackAnalysis(analysed.id)).?;
        defer parsed.deinit();
        try testing.expectEqualSlices(anlz.Beat, &beats, parsed.analysis.beats.?);
        try testing.expectEqualSlices(anlz.Waveform3BandColumn, &band3_preview, parsed.analysis.band3_preview.?);
        // The analysis carries no `.EXT`.
        try testing.expect(parsed.analysis.detail_mono == null);
        if (round == 0) try ex.save();
    }
    try testing.expect((try ex.trackAnalysis(bare.id)) == null);
}

test "trackAnalysis follows an unsaved rename and an unsaved re-analysis" {
    const alloc = testing.allocator;
    const io = testing.io;

    const old_path = with_anlz_tracks[0].audio_path;
    const new_path = "/Contents/Renamed/moved.mp3";
    var beats = [1]anlz.Beat{.{ .beat_number = 1, .tempo = 14_000, .time = 0 }};
    const input = anlz.Analysis{ .beats = &beats };

    const Order = enum { rename_only, analysis_only, analysis_first, rename_first };
    for ([_]Order{ .rename_only, .analysis_only, .analysis_first, .rename_first }) |order| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmpExportPath(&tmp, alloc);
        defer alloc.free(root);
        try copyWithAnlzFixture(&tmp, io, alloc);

        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
        defer ex.deinit();
        var rec = (try ex.trackByPath(old_path)).?;
        defer rec.deinit();
        const id = rec.view.id;
        var original = (try ex.trackAnalysis(id)).?;
        defer original.deinit();

        switch (order) {
            .rename_only => try ex.updateTrack(id, .{ .file_path = new_path }),
            .analysis_only => try ex.updateTrack(id, .{ .analysis = &input }),
            .analysis_first => {
                try ex.updateTrack(id, .{ .analysis = &input });
                try ex.updateTrack(id, .{ .file_path = new_path });
            },
            .rename_first => {
                try ex.updateTrack(id, .{ .file_path = new_path });
                try ex.updateTrack(id, .{ .analysis = &input });
            },
        }

        // Before the save and after it, the same answer.
        for (0..2) |round| {
            var parsed = (try ex.trackAnalysis(id)).?;
            defer parsed.deinit();
            if (order == .rename_only) {
                // The files have not moved yet; they are still the track's.
                try testing.expectEqualSlices(anlz.Beat, original.analysis.beats.?, parsed.analysis.beats.?);
                try testing.expectEqual(original.analysis.detail_mono.?.len, parsed.analysis.detail_mono.?.len);
                try testing.expectEqual(original.analysis.band3_detail.?.len, parsed.analysis.band3_detail.?.len);
            } else {
                // The replacement only: nothing of the files it supersedes.
                try testing.expectEqualSlices(anlz.Beat, &beats, parsed.analysis.beats.?);
                try testing.expect(parsed.analysis.vbr == null);
                try testing.expect(parsed.analysis.detail_mono == null);
                try testing.expect(parsed.analysis.band3_detail == null);
            }
            if (round == 0) try ex.save();
        }
    }
}

test "OL-only roots read a track's analysis" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyFixtureOlDb(&tmp, io, alloc);

    var beats = [1]anlz.Beat{.{ .beat_number = 1, .tempo = 14_000, .time = 0 }};
    var detail = [1]anlz.WaveformPreviewColumn{.{ .height = 3 }};
    const input = anlz.Analysis{ .beats = &beats, .detail_mono = &detail };

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    const added = try ex.addTrack(.{
        .title = "analysed",
        .file_path = "/Contents/analysed.mp3",
        .analysis = &input,
    });
    try testing.expectError(error.UnknownTrack, ex.trackAnalysis(.fromInt(added.id.int() + 1000)));

    // Queued, saved, renamed and not saved yet, then saved again.
    for (0..4) |round| {
        var parsed = (try ex.trackAnalysis(added.id)).?;
        defer parsed.deinit();
        try testing.expectEqualSlices(anlz.Beat, &beats, parsed.analysis.beats.?);
        try testing.expectEqualSlices(anlz.WaveformPreviewColumn, &detail, parsed.analysis.detail_mono.?);
        try testing.expect(parsed.analysis.band3_detail == null);
        switch (round) {
            0, 2 => try ex.save(),
            1 => try ex.updateTrack(added.id, .{ .file_path = "/Contents/Renamed/moved.mp3" }),
            else => {},
        }
    }
}

test "trackAnalysis reads the siblings a track has" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyWithAnlzFixture(&tmp, io, alloc);

    const path = with_anlz_tracks[1].audio_path;
    const two_ex = try anlzSubPath(alloc, path, "ANLZ0000.2EX");
    defer alloc.free(two_ex);
    try tmp.dir.deleteFile(io, two_ex);

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    var rec = (try ex.trackByPath(path)).?;
    defer rec.deinit();
    var parsed = (try ex.trackAnalysis(rec.view.id)).?;
    defer parsed.deinit();
    try testing.expect(parsed.analysis.beats.?.len > 0);
    try testing.expectEqual(@as(usize, 2), parsed.analysis.hot_cues.?.len);
    try testing.expect(parsed.analysis.color_detail != null);
    try testing.expect(parsed.analysis.band3_detail == null);
    try testing.expect(parsed.analysis.band3_scales == null);

    // A corrupt sibling is an error, not a missing one.
    const dat = try anlzSubPath(alloc, path, "ANLZ0000.DAT");
    defer alloc.free(dat);
    try tmp.dir.writeFile(io, .{ .sub_path = dat, .data = "not an analysis file" });
    try testing.expectError(error.InvalidFormat, ex.trackAnalysis(rec.view.id));
}

test "an analysis patch supersedes a rename's relocation in any order" {
    const alloc = testing.allocator;
    const io = testing.io;

    const old_path = with_anlz_tracks[0].audio_path;
    const new_path = "/Contents/Renamed/reanalysed.mp3";
    var beats = [1]anlz.Beat{.{ .beat_number = 1, .tempo = 14_000, .time = 0 }};
    const input = anlz.Analysis{ .beats = &beats };

    const Order = enum { together, analysis_first, rename_first };
    for ([_]Order{ .together, .analysis_first, .rename_first }) |order| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmpExportPath(&tmp, alloc);
        defer alloc.free(root);
        try copyWithAnlzFixture(&tmp, io, alloc);

        var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
        defer ex.deinit();
        var rec = (try ex.trackByPath(old_path)).?;
        defer rec.deinit();
        const id = rec.view.id;
        switch (order) {
            .together => try ex.updateTrack(id, .{ .file_path = new_path, .analysis = &input }),
            .analysis_first => {
                try ex.updateTrack(id, .{ .analysis = &input });
                try ex.updateTrack(id, .{ .file_path = new_path });
            },
            .rename_first => {
                try ex.updateTrack(id, .{ .file_path = new_path });
                try ex.updateTrack(id, .{ .analysis = &input });
            },
        }
        try ex.save();

        // Only the new analysis reaches the new directory: the old
        // files are not carried along, and their directory is gone.
        try expectDatBeatTempo(&tmp, io, alloc, new_path, 14_000);
        try expectNoAnlzSibling(&tmp, io, alloc, new_path, "ANLZ0000.EXT");
        try expectNoAnlzSibling(&tmp, io, alloc, new_path, "ANLZ0000.2EX");
        try expectNoAnlzSibling(&tmp, io, alloc, old_path, "ANLZ0000.DAT");
    }
}

test "a second analysis patch before save replaces the first" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyWithAnlzFixture(&tmp, io, alloc);

    const path = with_anlz_tracks[0].audio_path;
    var first_beats = [1]anlz.Beat{.{ .beat_number = 1, .tempo = 14_000, .time = 0 }};
    var second_beats = [1]anlz.Beat{.{ .beat_number = 1, .tempo = 15_000, .time = 0 }};
    var color_preview = [1]anlz.WaveformColorPreviewColumn{.{
        .energy_low_wide = 10,
        .energy_low = 20,
        .energy_mid = 30,
        .energy_high = 40,
    }};

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    var rec = (try ex.trackByPath(path)).?;
    defer rec.deinit();
    // The first drops the EXT; the second brings one back, and must not
    // lose it to the deletion the first queued.
    try ex.updateTrack(rec.view.id, .{ .analysis = &.{ .beats = &first_beats } });
    try ex.updateTrack(rec.view.id, .{ .analysis = &.{
        .beats = &second_beats,
        .color_preview = &color_preview,
    } });
    try ex.save();

    try expectDatBeatTempo(&tmp, io, alloc, path, 15_000);
    const ext_sub = try anlzSubPath(alloc, path, "ANLZ0000.EXT");
    defer alloc.free(ext_sub);
    const ext = try tmp.dir.readFileAlloc(io, ext_sub, alloc, .limited(1 << 24));
    defer alloc.free(ext);
    var parsed = try anlz.Anlz.parse(alloc, ext);
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 1), parsed.findSection(.waveform_color_preview).?.data.len);
    try testing.expect(parsed.findSection(.waveform_detail) == null);
    try expectNoAnlzSibling(&tmp, io, alloc, path, "ANLZ0000.2EX");
}

test "a later analysis patch drops the siblings an earlier one queued" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyWithAnlzFixture(&tmp, io, alloc);

    const path = with_anlz_tracks[0].audio_path;
    var beats = [1]anlz.Beat{.{ .beat_number = 1, .tempo = 14_000, .time = 0 }};
    var color_preview = [1]anlz.WaveformColorPreviewColumn{.{
        .energy_low_wide = 10,
        .energy_low = 20,
        .energy_mid = 30,
        .energy_high = 40,
    }};

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    var rec = (try ex.trackByPath(path)).?;
    defer rec.deinit();
    try ex.updateTrack(rec.view.id, .{ .analysis = &.{
        .beats = &beats,
        .color_preview = &color_preview,
    } });
    try ex.updateTrack(rec.view.id, .{ .analysis = &.{ .beats = &beats } });
    try ex.save();

    try expectDatBeatTempo(&tmp, io, alloc, path, 14_000);
    try expectNoAnlzSibling(&tmp, io, alloc, path, "ANLZ0000.EXT");
}

test "an analysis patch gives an unanalysed track its analysis path" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);

    const path = "/Contents/test.mp3";
    var beats = [1]anlz.Beat{.{ .beat_number = 1, .tempo = 14_000, .time = 0 }};
    const input = anlz.Analysis{ .beats = &beats };

    var id: device_export.TrackId = undefined;
    {
        var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), root, .{});
        defer ex.deinit();
        id = (try ex.addTrack(.{ .title = "test", .file_path = path })).id;
        try ex.save();
    }

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    {
        var rec = (try ex.trackByPath(path)).?;
        defer rec.deinit();
        try testing.expect(!rec.view.has_analysis);
    }
    try ex.updateTrack(id, .{ .analysis = &input });
    try ex.save();

    try expectDatBeatTempo(&tmp, io, alloc, path, 14_000);
    var rec = (try ex.trackByPath(path)).?;
    defer rec.deinit();
    try testing.expect(rec.view.has_analysis);
    if (onelibrary.mode != .off) {
        const want = try device_export.anlzDevicePath(alloc, path);
        defer alloc.free(want);
        const content = (try ex.oneLibrary()).?.contentByPath(path).?;
        try testing.expectEqualStrings(want, content.analysisDataFilePath.?);
    }
}

test "OL-only roots replace a track's analysis" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyFixtureOlDb(&tmp, io, alloc);
    try copyFixtureFile(&tmp, io, alloc, "with_anlz", "PIONEER/USBANLZ/P01F/00004BC5/ANLZ0000.DAT");
    try copyFixtureFile(&tmp, io, alloc, "with_anlz", "PIONEER/USBANLZ/P01F/00004BC5/ANLZ0000.EXT");

    var beats = [1]anlz.Beat{.{ .beat_number = 1, .tempo = 14_000, .time = 0 }};
    const input = anlz.Analysis{ .beats = &beats };

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    const path = with_anlz_tracks[0].audio_path;
    var rec = (try ex.trackByPath(path)).?;
    defer rec.deinit();

    try ex.updateTrack(rec.view.id, .{ .analysis = &input });
    try ex.save();

    try expectDatBeatTempo(&tmp, io, alloc, path, 14_000);
    try expectNoAnlzSibling(&tmp, io, alloc, path, "ANLZ0000.EXT");
}

test "removeTrack cascades across both databases and deletes analysis on request" {
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyWithAnlzFixture(&tmp, io, alloc);

    const bako_path = "/Contents/Reboot/www.electronicfresh.com/01. Reboot - Bako (Original Mix).mp3";

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();
    try ex.removeTrack(.fromInt(2), .{ .delete_analysis_files = true });
    try testing.expectError(error.UnknownTrack, ex.removeTrack(.fromInt(2), .{}));
    try ex.save();

    var reopened = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer reopened.deinit();
    try testing.expect((try reopened.trackByPath(bako_path)) == null);
    var it = try reopened.tracks();
    defer it.deinit();
    var count: usize = 0;
    while (try it.next()) |track| {
        count += 1;
        try testing.expect(track.id != device_export.TrackId.fromInt(2));
    }
    try testing.expectEqual(@as(usize, 1), count);

    // The playlist entry went with the track.
    const entries = try reopened.playlistTrackIds(alloc, .fromInt(1));
    defer alloc.free(entries);
    try testing.expectEqualSlices(device_export.TrackId, &.{.fromInt(1)}, entries);

    // The analysis directory is gone; the survivor's stays.
    const bako_h = try device_export.pathHash(bako_path);
    const bako_dir = try std.fmt.allocPrint(
        alloc,
        "PIONEER/USBANLZ/P{X:0>3}/{X:0>8}",
        .{ bako_h.p_value, bako_h.hash },
    );
    defer alloc.free(bako_dir);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, bako_dir, .{}));

    // A fresh track mints from the scan's max id + 1: with track 2 (the
    // max) gone, its id is reused — the same count-based behavior the
    // format's own writers have, not a collision (every reference to the
    // old row went with the cascade).
    const readded = try reopened.addTrack(.{ .title = "New", .file_path = "/Contents/new.mp3" });
    try testing.expect(readded.is_new);
    try testing.expectEqual(device_export.TrackId.fromInt(2), readded.id);

    if (onelibrary.mode != .off) {
        const lib = (try reopened.oneLibrary()).?;
        try testing.expect(lib.contentByPath(bako_path) == null);
        try testing.expectEqual(@as(usize, 1), lib.contents.len);
        try testing.expectEqual(@as(i64, 1), lib.property.?.numberOfContents.?);
        // The playlist junction went with the content row.
        var junctions: usize = 0;
        for (lib.playlist_contents) |row| {
            if (row.content_id.? == 2) junctions += 1;
        }
        try testing.expectEqual(@as(usize, 0), junctions);
    }
}

test "OL-only roots write tags through the OL db" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyFixtureOlDb(&tmp, io, alloc);

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();

    const track_id = (try ex.oneLibrary()).?.contents[0].content_id;
    const track = device_export.TrackId.fromInt(@intCast(track_id));

    const cat = try ex.getOrCreateTagCategory("Mood");
    const warm_tag = try ex.getOrCreateTag(cat, "Warm");
    try testing.expectError(error.UnknownTrack, ex.addTagsToTrack(.fromInt(999_999), &.{warm_tag}));
    try ex.addTagsToTrack(track, &.{warm_tag});

    // Before and after the save, the tag reads agree.
    for (0..2) |pass| {
        var tree = try ex.tags();
        defer tree.deinit();
        const mood = for (tree.categories) |category| {
            if (category.id == cat) break category;
        } else return error.TestUnexpectedResult;
        try testing.expectEqualStrings("Mood", mood.name);
        try testing.expectEqual(@as(usize, 1), mood.tags.len);
        try testing.expectEqualStrings("Warm", mood.tags[0].name);

        const tags = try ex.trackTagIds(alloc, track);
        defer alloc.free(tags);
        try testing.expect(std.mem.indexOfScalar(device_export.TagId, tags, mood.tags[0].id) != null);
        try testing.expectError(error.UnknownTrack, ex.trackTagIds(alloc, .fromInt(999_999)));

        if (pass == 0) try ex.save();
    }

    const lib = (try ex.oneLibrary()).?;
    const ol_cat = lib.byId(onelibrary.MyTag, cat.int()).?;
    try testing.expectEqualStrings("Mood", ol_cat.name.?);
    try testing.expectEqual(@as(i64, 1), ol_cat.attribute.?);

    var leaf_id: ?i64 = null;
    for (lib.my_tags) |tag| {
        if (tag.myTag_id_parent == cat.int() and std.mem.eql(u8, tag.name.?, "Warm"))
            leaf_id = tag.myTag_id;
    }
    var joined = false;
    for (lib.my_tag_contents) |pair| {
        if (pair.myTag_id == leaf_id.? and pair.content_id == track_id) joined = true;
    }
    try testing.expect(joined);

    // An OL-only export never gains a tag pdb.
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.access(io, "PIONEER/rekordbox/exportExt.pdb", .{}),
    );
}

test "OL-only roots read unsaved writes back" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpExportPath(&tmp, alloc);
    defer alloc.free(root);
    try copyFixtureOlDb(&tmp, io, alloc);

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();

    const disk_count = (try ex.oneLibrary()).?.contents.len;
    const bako_path = with_anlz_tracks[0].audio_path;
    var bako = (try ex.trackByPath(bako_path)).?;
    const bako_id = bako.view.id;
    bako.deinit();

    const path = "/Contents/x/new.mp3";
    const added = try ex.addTrack(.{
        .title = "Fresh",
        .artist = "Fresh artist",
        .file_path = path,
    });
    try ex.updateTrack(bako_id, .{ .title = "Renamed", .file_path = "/Contents/x/bako.mp3" });
    const folder = try ex.createPlaylistFolder("Fresh folder", .root);
    const playlist = try ex.createPlaylist("Fresh list", folder);
    try ex.addTrackToPlaylist(playlist, added.id);
    const session = try ex.createHistorySession("HISTORY 900");
    try ex.addTrackToHistory(session, added.id);

    // Before and after the save, the reads agree.
    for (0..2) |pass| {
        var rec = (try ex.trackByPath(path)).?;
        try testing.expectEqualStrings("Fresh", rec.view.title);
        try testing.expectEqualStrings("Fresh artist", rec.view.artist);
        rec.deinit();

        var by_title = (try ex.trackByTitle("Renamed")).?;
        try testing.expectEqual(bako_id, by_title.view.id);
        try testing.expectEqualStrings("/Contents/x/bako.mp3", by_title.view.file_path);
        by_title.deinit();
        try testing.expectEqual(null, try ex.trackByPath(bako_path));
        var moved = (try ex.trackByPath("/Contents/x/bako.mp3")).?;
        try testing.expectEqual(bako_id, moved.view.id);
        moved.deinit();
        var by_id = (try ex.trackById(added.id)).?;
        try testing.expectEqualStrings("Fresh", by_id.view.title);
        by_id.deinit();
        var renamed = (try ex.trackById(bako_id)).?;
        try testing.expectEqualStrings("Renamed", renamed.view.title);
        renamed.deinit();

        var seen: usize = 0;
        var fresh: usize = 0;
        var it = try ex.tracks();
        defer it.deinit();
        while (try it.next()) |view| {
            seen += 1;
            if (view.id == added.id) fresh += 1;
            if (view.id == bako_id) try testing.expectEqualStrings("Renamed", view.title);
        }
        try testing.expectEqual(disk_count + 1, seen);
        try testing.expectEqual(@as(usize, 1), fresh);

        var tree = try ex.playlists();
        defer tree.deinit();
        var found = false;
        for (tree.roots) |node| switch (node) {
            .folder => |f| if (f.id == folder) {
                try testing.expectEqual(@as(usize, 1), f.children.len);
                try testing.expectEqual(playlist, f.children[0].playlist.id);
                found = true;
            },
            .playlist => {},
        };
        try testing.expect(found);

        const entries = try ex.playlistTrackIds(alloc, playlist);
        defer alloc.free(entries);
        try testing.expectEqualSlices(device_export.TrackId, &.{added.id}, entries);

        var sessions = try ex.historySessions();
        defer sessions.deinit();
        var has_session = false;
        for (sessions.sessions) |s| {
            if (s.id == session) has_session = true;
        }
        try testing.expect(has_session);
        const played = try ex.historyTrackIds(alloc, session);
        defer alloc.free(played);
        try testing.expectEqualSlices(device_export.TrackId, &.{added.id}, played);

        if (pass == 0) try ex.save();
    }
}
