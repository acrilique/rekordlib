// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

//! The decode budgets against exports this library wrote itself: an
//! export of any size must re-open, with one verdict per file whatever
//! the allocator. `RL_BUDGET_MEASURE=1 zig build test` also prints the
//! bytes each load draws against the bytes of its input, by track count.

const std = @import("std");
const rekordlib = @import("rekordlib");
const device_export = rekordlib.device_export;
const onelibrary = rekordlib.onelibrary;
const pdb = rekordlib.pdb;

const testing = std.testing;

const Shape = enum { realistic, short };

fn tmpRoot(tmp: *testing.TmpDir, alloc: std.mem.Allocator) ![]u8 {
    return std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
}

/// Creates an export of `n` tracks under `root` and saves it: one tag per
/// track from a pool of five, no analysis, no artwork.
fn writeExport(alloc: std.mem.Allocator, root: []const u8, n: usize, shape: Shape) !void {
    const io = testing.io;
    var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), root, .{});
    defer ex.deinit();

    const category = try ex.getOrCreateTagCategory("My Tags");
    var pool: [5]device_export.TagId = undefined;
    for (&pool, [_][]const u8{ "Warm up", "Peak time", "Closing", "Vocal", "Tool" }) |*tag, name|
        tag.* = try ex.getOrCreateTag(category, name);

    var buf: [6][256]u8 = undefined;
    for (0..n) |i| {
        const input: device_export.TrackInput = switch (shape) {
            .realistic => .{
                // ~45-char title; ~n/3 artists, ~n/5 albums, 12 genres, 30 labels.
                .title = try std.fmt.bufPrint(&buf[0], "Midnight Reflections on Water {d:0>4} (Extended)", .{i}),
                .artist = try std.fmt.bufPrint(&buf[1], "The Imaginary Artist Collective {d:0>3}", .{i / 3}),
                .album = try std.fmt.bufPrint(&buf[2], "Late Sessions from the Harbour Vol. {d:0>3}", .{i / 5}),
                .genre = try std.fmt.bufPrint(&buf[3], "Melodic House & Techno {d}", .{i % 12}),
                .label = try std.fmt.bufPrint(&buf[4], "Harbour Light Recordings {d:0>2}", .{i % 30}),
                .comment = "Bought on tour, plays well after the breakdown - check key",
                .file_path = try std.fmt.bufPrint(
                    &buf[5],
                    "/Contents/The Imaginary Artist Collective {d:0>3}/Late Sessions from the Harbour Vol. {d:0>3}/{d:0>2} Midnight Reflections on Water {d:0>4} (Extended).mp3",
                    .{ i / 3, i / 5, i % 20, i },
                ),
                .date_added = "2026-11-30",
                .tempo = 124.0,
                .bitrate = 320,
                .sample_rate = 44100,
                .sample_depth = 16,
                .duration_secs = 372,
                .file_size = 14_900_000,
            },
            .short => .{
                .title = try std.fmt.bufPrint(&buf[0], "T{d}", .{i}),
                .artist = "A",
                .album = "B",
                .genre = "G",
                .label = "L",
                .comment = "c",
                .file_path = try std.fmt.bufPrint(&buf[5], "/C/{d}.mp3", .{i}),
            },
        };
        const outcome = try ex.addTrack(input);
        try ex.addTagsToTrack(outcome.id, &.{pool[i % pool.len]});
    }
    try ex.save();
}

test "a created 300-track export re-opens with its tags and tracks" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp, alloc);
    defer alloc.free(root);
    try writeExport(alloc, root, 300, .realistic);

    var ex = try device_export.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
    defer ex.deinit();

    var tree = try ex.tags();
    defer tree.deinit();
    try testing.expectEqual(@as(usize, 1), tree.categories.len);
    try testing.expectEqual(@as(usize, 5), tree.categories[0].tags.len);

    var it = try ex.tracks();
    defer it.deinit();
    var count: usize = 0;
    while (try it.next()) |_| count += 1;
    try testing.expectEqual(@as(usize, 300), count);
}

/// The bytes one load drew through its budget against its input.
const Load = struct {
    used: usize,
    input: usize,
    limit: usize,

    fn ratio(load: Load) f64 {
        return @as(f64, @floatFromInt(load.used)) / @as(f64, @floatFromInt(load.input));
    }
};

fn olDbPath(alloc: std.mem.Allocator, root: []const u8) ![:0]u8 {
    return std.fmt.allocPrintSentinel(alloc, "{s}/PIONEER/rekordbox/exportLibrary.db", .{root}, 0);
}

fn loadOl(alloc: std.mem.Allocator, root: []const u8) !Load {
    const io = testing.io;
    const path = try olDbPath(testing.allocator, root);
    defer testing.allocator.free(path);
    var db = try onelibrary.Db.open(io, path);
    defer db.close();
    const input: usize = @intCast(try db.mainFileSize());
    var lib = try onelibrary.Library.load(alloc, db);
    defer lib.deinit();
    return .{ .used = lib.budget.used, .input = input, .limit = lib.budget.limit };
}

fn parsePdb(alloc: std.mem.Allocator, root: []const u8, name: []const u8, db_type: pdb.DatabaseType) !Load {
    const io = testing.io;
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/PIONEER/rekordbox/{s}", .{ root, name });
    defer testing.allocator.free(path);
    const image = try std.Io.Dir.cwd().readFileAlloc(io, path, testing.allocator, device_export.pdb_limit);
    defer testing.allocator.free(image);
    var db = try pdb.Database.parse(alloc, image, db_type);
    defer db.deinit();
    // A successful parse raises `limit` for the writer; the parse-time
    // ceiling is the 8x policy with its 1 MiB floor.
    return .{ .used = db.budget.used, .input = image.len, .limit = @max(1 << 20, image.len * 8) };
}

test "the OneLibrary load draws the same bytes on every allocator" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp, alloc);
    defer alloc.free(root);
    try writeExport(alloc, root, 300, .realistic);

    // The debug allocator grows an arena buffer in place when it can and
    // the C allocator (what the C API runs on) does not; held blocks
    // shift what each load's arena can grow into.
    const first = try loadOl(alloc, root);
    var held: [4][]u8 = undefined;
    for (&held, 0..) |*block, i| {
        block.* = try alloc.alloc(u8, 1000 * (i + 1));
        try testing.expectEqual(first.used, (try loadOl(alloc, root)).used);
        try testing.expectEqual(first.used, (try loadOl(std.heap.c_allocator, root)).used);
    }
    for (held) |block| alloc.free(block);

    // Rows, strings, and index maps, with no list-growth remnants: under
    // twice the file, where the stranding loader drew eight times it.
    try testing.expect(first.used < 2 * first.input);
}

test "tracks carrying next to no metadata re-open" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp, alloc);
    defer alloc.free(root);
    // The shape with the least file behind each decoded row.
    try writeExport(alloc, root, 2000, .short);

    const ol = try loadOl(alloc, root);
    try testing.expect(ol.used < ol.limit / 2);
    _ = try parsePdb(alloc, root, "export.pdb", .plain);
    _ = try parsePdb(alloc, root, "exportExt.pdb", .ext);
}

test "the densest real content rows load" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp, alloc);
    defer alloc.free(root);
    try writeExport(alloc, root, 0, .short);

    // Real table rows carrying nothing but their key: every other column
    // NULL, one header byte each on disk against 16 decoded bytes. No
    // honest file expands further, and the multiplier must admit it.
    {
        const path = try olDbPath(alloc, root);
        defer alloc.free(path);
        var db = try onelibrary.Db.open(io, path);
        defer db.close();
        try db.exec(
            \\WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 50000)
            \\INSERT INTO content(content_id) SELECT n FROM c;
        );
    }
    const load = try loadOl(alloc, root);
    try testing.expect(load.ratio() > 12);
    try testing.expect(load.used < load.limit);
}

test "a tag database of ten thousand track tags parses well inside its budget" {
    if (onelibrary.mode == .off) return;
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(&tmp, alloc);
    defer alloc.free(root);
    {
        var ex = try device_export.DeviceExport.create(alloc, io, std.Io.Dir.cwd(), root, .{});
        defer ex.deinit();
        const category = try ex.getOrCreateTagCategory("My Tags");
        var tags: [50]device_export.TagId = undefined;
        var buf: [32]u8 = undefined;
        for (&tags, 0..) |*tag, i|
            tag.* = try ex.getOrCreateTag(category, try std.fmt.bufPrint(&buf, "Tag {d}", .{i}));
        for (0..200) |i| {
            const outcome = try ex.addTrack(.{
                .title = "T",
                .file_path = try std.fmt.bufPrint(&buf, "/C/{d}.mp3", .{i}),
            });
            try ex.addTagsToTrack(outcome.id, &tags);
        }
        try ex.save();
    }
    // 16-byte rows: a row list grown by appending stranded enough per
    // page to pass the 8x ceiling at this size.
    const ext = try parsePdb(alloc, root, "exportExt.pdb", .ext);
    try testing.expect(ext.ratio() < 5);
}

fn printLoad(load: anyerror!Load) void {
    if (load) |m| {
        std.debug.print(" | {d:>9} {d:>9} {d:>5.2}x {d:>3}%", .{ m.input, m.used, m.ratio(), m.used * 100 / m.limit });
    } else |err| std.debug.print(" | {t:>31}", .{err});
}

test "measure: bytes each load draws against its input size" {
    if (onelibrary.mode == .off) return;
    if (std.c.getenv("RL_BUDGET_MEASURE") == null) return;
    const alloc = testing.allocator;

    std.debug.print("\ninput bytes, bytes drawn through the budget, their ratio, and the share of the limit\n" ++
        "{s:>9} {s:>5} | {s:>31} | {s:>31} | {s:>31}\n", .{ "shape", "n", "exportLibrary.db", "export.pdb", "exportExt.pdb" });
    for ([_]Shape{ .realistic, .short }) |shape| {
        for ([_]usize{ 0, 100, 200, 300, 400, 500, 1000, 2000, 5000, 10000, 20000 }) |n| {
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            const root = try tmpRoot(&tmp, alloc);
            defer alloc.free(root);
            try writeExport(alloc, root, n, shape);

            std.debug.print("{t:>9} {d:>5}", .{ shape, n });
            printLoad(loadOl(std.heap.c_allocator, root));
            printLoad(parsePdb(std.heap.c_allocator, root, "export.pdb", .plain));
            printLoad(parsePdb(std.heap.c_allocator, root, "exportExt.pdb", .ext));
            std.debug.print("\n", .{});
        }
    }
}
