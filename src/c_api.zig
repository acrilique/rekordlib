// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

//! The C API: `export fn` wrappers over
//! [DeviceExport](#rekordlib.device_export.DeviceExport) and the analysis
//! builders, declared to C by `include/rekordlib.h`. This file is the root
//! of the `rekordlib` static library and is not part of the `rekordlib`
//! module.
//!
//! The header is hand-written, and this file checks it: the translated
//! header is imported as `rekordlib_h`, and the `comptime` block at the end
//! fails the build when a struct layout, a constant, or a function
//! signature here and there differ.
//!
//! Conventions, as the header documents them to callers:
//!
//! * Every fallible function returns a `Status`; results go through
//!   out-pointers. `rl_last_error_message` names the last failure on the
//!   calling thread.
//! * Strings are `Str`: a pointer and a length, UTF-8, not NUL-terminated.
//! * Arrays and strings a read hands out are owned by the handle and stay
//!   valid until the next call of the same function on that handle (or
//!   until the handle is closed).
//! * A handle is not thread-safe.

const std = @import("std");
const rekordlib = @import("rekordlib");
const h = @import("rekordlib_h");

const anlz = rekordlib.anlz;
const bin = rekordlib.bin;
const de = rekordlib.device_export;
const DeviceExport = rekordlib.DeviceExport;

const gpa = std.heap.c_allocator;

/// The blocking, single-threaded `Io`: it spawns no threads and installs no
/// signal handlers, so the library changes nothing in the host process.
fn hostIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

// --- status and error message ---------------------------------------------

pub const Status = enum(c_int) {
    ok = 0,
    invalid_argument = 1,
    out_of_memory = 2,
    io = 3,
    not_an_export = 4,
    export_already_exists = 5,
    database_not_found = 6,
    corrupt = 7,
    too_large = 8,
    sqlite = 9,
    invalid_encoding = 10,
    too_long = 11,
    invalid_path = 12,
    duplicate_path = 13,
    analysis_path_collision = 14,
    unknown_track = 15,
    unknown_playlist = 16,
    not_a_playlist = 17,
    not_a_folder = 18,
    cyclic_move = 19,
    unknown_history_session = 20,
    unknown_tag = 21,
    not_a_tag = 22,
    unknown_tag_category = 23,
    not_a_tag_category = 24,
    duplicate_name = 25,
    empty_name = 26,
};

fn statusOf(err: anyerror) Status {
    return switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.NotAnExport => .not_an_export,
        error.ExportAlreadyExists => .export_already_exists,
        error.DatabaseNotFound => .database_not_found,
        error.UnexpectedValue,
        error.InvalidFormat,
        error.UnexpectedEof,
        error.ChecksumMismatch,
        error.NoTable,
        error.PageNotPresent,
        error.PageOrderViolation,
        error.UnparsedPage,
        error.TableTypeNotFound,
        error.RowNotFound,
        error.NotImplemented,
        error.NotBlockAligned,
        error.TrackRowTooSmall,
        => .corrupt,
        error.DatabaseTooLarge,
        error.LibraryTooLarge,
        error.StreamTooLong,
        error.TrackRowTooLarge,
        error.IdSpaceExhausted,
        error.Overflow,
        => .too_large,
        error.Sqlite, error.SchemaMismatch => .sqlite,
        error.InvalidEncoding,
        error.InvalidUtf8,
        error.DanglingSurrogateHalf,
        error.ExpectedSecondSurrogateHalf,
        error.UnexpectedSecondSurrogateHalf,
        => .invalid_encoding,
        error.TooLong => .too_long,
        error.InvalidPath, error.RootPathUnavailable => .invalid_path,
        error.DuplicatePath => .duplicate_path,
        error.AnalysisPathCollision => .analysis_path_collision,
        error.UnknownTrack => .unknown_track,
        error.UnknownPlaylist => .unknown_playlist,
        error.NotAPlaylist => .not_a_playlist,
        error.NotAFolder => .not_a_folder,
        error.CyclicMove => .cyclic_move,
        error.UnknownHistorySession => .unknown_history_session,
        error.UnknownTag => .unknown_tag,
        error.NotATag => .not_a_tag,
        error.UnknownTagCategory => .unknown_tag_category,
        error.NotATagCategory => .not_a_tag_category,
        error.DuplicateName => .duplicate_name,
        error.EmptyName => .empty_name,
        error.InvalidIsrc, error.ChannelMismatch, error.BeatgridMismatch => .invalid_argument,
        // What is left is the file system's: a missing file, a denied
        // access, a full disk.
        else => .io,
    };
}

threadlocal var last_error: [256]u8 = @splat(0);

fn setError(name: []const u8, detail: []const u8) void {
    var w: std.Io.Writer = .fixed(last_error[0 .. last_error.len - 1]);
    w.writeAll(name) catch {};
    if (detail.len > 0) {
        w.writeAll(": ") catch {};
        w.writeAll(detail[0..@min(detail.len, w.unusedCapacityLen())]) catch {};
    }
    last_error[w.end] = 0;
}

fn invalid(what: []const u8) Status {
    setError("InvalidArgument", what);
    return .invalid_argument;
}

fn fail(x: ?*Export, err: anyerror) Status {
    const detail: []const u8 = if (err == error.Sqlite and x != null)
        x.?.inner.lastSqliteError() orelse ""
    else
        "";
    setError(@errorName(err), detail);
    return statusOf(err);
}

pub export fn rl_last_error_message() [*:0]const u8 {
    return @ptrCast(&last_error);
}

pub export fn rl_status_name(status: Status) [*:0]const u8 {
    return if (std.enums.tagName(Status, status)) |name| name.ptr else "unknown";
}

// --- strings ---------------------------------------------------------------

pub const Str = extern struct {
    ptr: ?[*]const u8 = null,
    len: usize = 0,
};

fn slice(s: Str) []const u8 {
    const ptr = s.ptr orelse return "";
    return ptr[0..s.len];
}

/// Never a null pointer, so the result can back a slice in any language.
fn str(s: []const u8) Str {
    return .{ .ptr = s.ptr, .len = s.len };
}

// --- the handle ------------------------------------------------------------

/// One arena per read that hands out borrowed memory: each call of the read
/// resets its own, so its last result survives every other call.
const Slot = enum {
    playlists,
    playlist_track_ids,
    history_sessions,
    history_track_ids,
    tags,
    track_tag_ids,
};
const len_slots = @typeInfo(Slot).@"enum".field_names.len;

const Lookup = enum { by_path, by_id, by_title };
const len_lookups = @typeInfo(Lookup).@"enum".field_names.len;

pub const Export = struct {
    inner: DeviceExport,
    arenas: [len_slots]std.heap.ArenaAllocator,
    records: [len_lookups]?de.TrackRecord,
    tracks: [len_lookups]Track,

    fn create(inner: DeviceExport) error{OutOfMemory}!*Export {
        const x = try gpa.create(Export);
        x.* = .{
            .inner = inner,
            .arenas = @splat(std.heap.ArenaAllocator.init(gpa)),
            .records = @splat(null),
            .tracks = undefined,
        };
        return x;
    }

    fn slot(x: *Export, which: Slot) std.mem.Allocator {
        const arena = &x.arenas[@backingInt(which)];
        _ = arena.reset(.free_all);
        return arena.allocator();
    }

    /// Stores `record` as the lookup's current result and returns its C view.
    fn keep(x: *Export, which: Lookup, record: ?de.TrackRecord) ?*const Track {
        const i = @backingInt(which);
        if (x.records[i]) |*old| old.deinit();
        x.records[i] = record;
        const rec = record orelse return null;
        x.tracks[i] = trackToC(rec.view);
        return &x.tracks[i];
    }
};

pub const CreateOptions = extern struct {
    created_date: Str = .{},
};

pub export fn rl_export_open(root: Str, out: ?*?*Export) Status {
    const o = out orelse return invalid("out is NULL");
    o.* = null;
    var inner = DeviceExport.open(gpa, hostIo(), std.Io.Dir.cwd(), slice(root)) catch |err|
        return fail(null, err);
    o.* = Export.create(inner) catch |err| {
        inner.deinit();
        return fail(null, err);
    };
    return .ok;
}

pub export fn rl_export_create(root: Str, options: ?*const CreateOptions, out: ?*?*Export) Status {
    const o = out orelse return invalid("out is NULL");
    o.* = null;
    const opts: CreateOptions = if (options) |p| p.* else .{};
    var inner = DeviceExport.create(gpa, hostIo(), std.Io.Dir.cwd(), slice(root), .{
        .created_date = slice(opts.created_date),
    }) catch |err| return fail(null, err);
    o.* = Export.create(inner) catch |err| {
        inner.deinit();
        return fail(null, err);
    };
    return .ok;
}

pub export fn rl_export_close(e: ?*Export) void {
    const x = e orelse return;
    for (&x.records) |*record| if (record.*) |*rec| rec.deinit();
    for (&x.arenas) |*arena| arena.deinit();
    x.inner.deinit();
    gpa.destroy(x);
}

pub export fn rl_export_save(e: ?*Export) Status {
    const x = e orelse return invalid("export is NULL");
    x.inner.save() catch |err| return fail(x, err);
    return .ok;
}

pub export fn rl_export_root(e: ?*const Export) Str {
    const x = e orelse return str("");
    return str(x.inner.root());
}

// --- tracks: reads -----------------------------------------------------------

pub const Track = extern struct {
    title: Str,
    artist: Str,
    album: Str,
    genre: Str,
    key: Str,
    label: Str,
    composer: Str,
    remixer: Str,
    orig_artist: Str,
    lyricist: Str,
    comment: Str,
    isrc: Str,
    mix_name: Str,
    release_date: Str,
    date_added: Str,
    message: Str,
    file_path: Str,
    filename: Str,
    artwork_device_path: Str,
    analyze_date: Str,
    subtitle: Str,
    title_for_search: Str,
    kuvo_delivery_comment: Str,
    date_created: Str,
    cue_update_count: i64,
    analysis_data_update_count: i64,
    information_update_count: i64,
    id: u32,
    tempo: f32,
    bitrate: u32,
    sample_rate: u32,
    file_size: u32,
    track_number: u32,
    sample_depth: u16,
    duration_secs: u16,
    disc_number: u16,
    year: u16,
    play_count: u16,
    file_type: u16,
    rating: u8,
    color: u8,
    in_one_library: bool,
    autoload_hotcues: bool,
    publish_track_information: bool,
    has_analysis: bool,
    kuvo_delivery_on: bool,
    has_title_for_search: bool,
    has_date_created: bool,
    has_cue_update_count: bool,
    has_analysis_data_update_count: bool,
    has_information_update_count: bool,
};

fn trackToC(view: de.TrackView) Track {
    var c: Track = undefined;
    inline for (comptime bin.fieldsOf(de.TrackView)) |f| {
        const value = @field(view, f.name);
        switch (f.type) {
            de.TrackId => @field(c, f.name) = value.int(),
            []const u8 => @field(c, f.name) = str(value),
            ?[]const u8 => {
                @field(c, "has_" ++ f.name) = value != null;
                @field(c, f.name) = str(value orelse "");
            },
            ?i64 => {
                @field(c, "has_" ++ f.name) = value != null;
                @field(c, f.name) = value orelse 0;
            },
            rekordlib.util.ColorIndex, rekordlib.pdb.FileType => {
                @field(c, f.name) = @backingInt(value);
            },
            else => @field(c, f.name) = value,
        }
    }
    return c;
}

pub const TrackIter = struct {
    inner: de.TrackIter,
    owner: *Export,
    current: Track,
};

pub export fn rl_export_tracks(e: ?*Export, out: ?*?*TrackIter) Status {
    const o = out orelse return invalid("out is NULL");
    o.* = null;
    const x = e orelse return invalid("export is NULL");
    var inner = x.inner.tracks() catch |err| return fail(x, err);
    const it = gpa.create(TrackIter) catch |err| {
        inner.deinit();
        return fail(x, err);
    };
    it.* = .{ .inner = inner, .owner = x, .current = undefined };
    o.* = it;
    return .ok;
}

pub export fn rl_track_iter_next(iter: ?*TrackIter, out: ?*?*const Track) Status {
    const o = out orelse return invalid("out is NULL");
    o.* = null;
    const it = iter orelse return invalid("iterator is NULL");
    const view = (it.inner.next() catch |err| return fail(it.owner, err)) orelse return .ok;
    it.current = trackToC(view);
    o.* = &it.current;
    return .ok;
}

pub export fn rl_track_iter_free(iter: ?*TrackIter) void {
    const it = iter orelse return;
    it.inner.deinit();
    gpa.destroy(it);
}

pub export fn rl_export_track_by_path(e: ?*Export, path: Str, out: ?*?*const Track) Status {
    const o = out orelse return invalid("out is NULL");
    o.* = null;
    const x = e orelse return invalid("export is NULL");
    const record = x.inner.trackByPath(slice(path)) catch |err| return fail(x, err);
    o.* = x.keep(.by_path, record);
    return .ok;
}

pub export fn rl_export_track_by_id(e: ?*Export, id: u32, out: ?*?*const Track) Status {
    const o = out orelse return invalid("out is NULL");
    o.* = null;
    const x = e orelse return invalid("export is NULL");
    const record = x.inner.trackById(.fromInt(id)) catch |err| return fail(x, err);
    o.* = x.keep(.by_id, record);
    return .ok;
}

pub export fn rl_export_track_by_title(e: ?*Export, title: Str, out: ?*?*const Track) Status {
    const o = out orelse return invalid("out is NULL");
    o.* = null;
    const x = e orelse return invalid("export is NULL");
    const record = x.inner.trackByTitle(slice(title)) catch |err| return fail(x, err);
    o.* = x.keep(.by_title, record);
    return .ok;
}

// --- playlists, history and tags: reads -----------------------------------

pub const PlaylistNode = extern struct {
    name: Str,
    id: u32,
    parent_id: u32,
    depth: u32,
    is_folder: bool,
};

/// Flattens `roots` in display order, depth first, each folder followed by
/// its children. Iterative, like the tree build: a folder chain of any
/// depth costs heap, not call-stack frames. Names are copied into `a`.
fn flattenPlaylists(a: std.mem.Allocator, roots: []const de.PlaylistNode) error{OutOfMemory}![]PlaylistNode {
    const Level = struct { nodes: []const de.PlaylistNode, next: usize = 0, parent: u32 };
    var levels: std.ArrayList(Level) = .empty;
    defer levels.deinit(gpa);
    var out: std.ArrayList(PlaylistNode) = .empty;
    try levels.append(gpa, .{ .nodes = roots, .parent = 0 });
    while (levels.items.len > 0) {
        const top = &levels.items[levels.items.len - 1];
        if (top.next >= top.nodes.len) {
            _ = levels.pop();
            continue;
        }
        const node = &top.nodes[top.next];
        top.next += 1;
        const depth: u32 = @intCast(levels.items.len - 1);
        const parent = top.parent;
        switch (node.*) {
            .playlist => |p| try out.append(a, .{
                .name = str(try a.dupe(u8, p.name)),
                .id = p.id.int(),
                .parent_id = parent,
                .depth = depth,
                .is_folder = false,
            }),
            .folder => |f| {
                try out.append(a, .{
                    .name = str(try a.dupe(u8, f.name)),
                    .id = f.id.int(),
                    .parent_id = parent,
                    .depth = depth,
                    .is_folder = true,
                });
                // `top` dangles past this append; the loop re-derives it.
                try levels.append(gpa, .{ .nodes = f.children, .parent = f.id.int() });
            },
        }
    }
    return out.items;
}

pub export fn rl_export_playlists(e: ?*Export, out: ?*?[*]const PlaylistNode, out_len: ?*usize) Status {
    const o = out orelse return invalid("out is NULL");
    const n = out_len orelse return invalid("out_len is NULL");
    o.* = null;
    n.* = 0;
    const x = e orelse return invalid("export is NULL");
    var tree = x.inner.playlists() catch |err| return fail(x, err);
    defer tree.deinit();
    const nodes = flattenPlaylists(x.slot(.playlists), tree.roots) catch |err| return fail(x, err);
    o.* = nodes.ptr;
    n.* = nodes.len;
    return .ok;
}

/// Hands an id slice out through the C out-pointers. The id types are
/// `enum(u32)`, so the slice is the `uint32_t` array C expects.
fn putIds(comptime Id: type, ids: []const Id, out: *?[*]const u32, out_len: *usize) void {
    comptime std.debug.assert(@sizeOf(Id) == @sizeOf(u32) and @alignOf(Id) == @alignOf(u32));
    out.* = @ptrCast(ids.ptr);
    out_len.* = ids.len;
}

pub export fn rl_export_playlist_track_ids(
    e: ?*Export,
    playlist: u32,
    out: ?*?[*]const u32,
    out_len: ?*usize,
) Status {
    const o = out orelse return invalid("out is NULL");
    const n = out_len orelse return invalid("out_len is NULL");
    o.* = null;
    n.* = 0;
    const x = e orelse return invalid("export is NULL");
    const ids = x.inner.playlistTrackIds(x.slot(.playlist_track_ids), .fromInt(playlist)) catch |err|
        return fail(x, err);
    putIds(de.TrackId, ids, o, n);
    return .ok;
}

pub const HistorySession = extern struct {
    name: Str,
    id: u32,
};

pub export fn rl_export_history_sessions(
    e: ?*Export,
    out: ?*?[*]const HistorySession,
    out_len: ?*usize,
) Status {
    const o = out orelse return invalid("out is NULL");
    const n = out_len orelse return invalid("out_len is NULL");
    o.* = null;
    n.* = 0;
    const x = e orelse return invalid("export is NULL");
    var list = x.inner.historySessions() catch |err| return fail(x, err);
    defer list.deinit();
    const a = x.slot(.history_sessions);
    const sessions = a.alloc(HistorySession, list.sessions.len) catch |err| return fail(x, err);
    for (sessions, list.sessions) |*dst, src| {
        const name = a.dupe(u8, src.name) catch |err| return fail(x, err);
        dst.* = .{ .name = str(name), .id = src.id.int() };
    }
    o.* = sessions.ptr;
    n.* = sessions.len;
    return .ok;
}

pub export fn rl_export_history_track_ids(
    e: ?*Export,
    history: u32,
    out: ?*?[*]const u32,
    out_len: ?*usize,
) Status {
    const o = out orelse return invalid("out is NULL");
    const n = out_len orelse return invalid("out_len is NULL");
    o.* = null;
    n.* = 0;
    const x = e orelse return invalid("export is NULL");
    const ids = x.inner.historyTrackIds(x.slot(.history_track_ids), .fromInt(history)) catch |err|
        return fail(x, err);
    putIds(de.TrackId, ids, o, n);
    return .ok;
}

pub const Tag = extern struct {
    name: Str,
    id: u32,
    category_id: u32,
    is_category: bool,
};

pub export fn rl_export_tags(e: ?*Export, out: ?*?[*]const Tag, out_len: ?*usize) Status {
    const o = out orelse return invalid("out is NULL");
    const n = out_len orelse return invalid("out_len is NULL");
    o.* = null;
    n.* = 0;
    const x = e orelse return invalid("export is NULL");
    var tree = x.inner.tags() catch |err| return fail(x, err);
    defer tree.deinit();
    const a = x.slot(.tags);
    var len: usize = tree.categories.len;
    for (tree.categories) |category| len += category.tags.len;
    const tags = a.alloc(Tag, len) catch |err| return fail(x, err);
    var i: usize = 0;
    for (tree.categories) |category| {
        const category_id = category.id.int();
        const category_name = a.dupe(u8, category.name) catch |err| return fail(x, err);
        tags[i] = .{ .name = str(category_name), .id = category_id, .category_id = category_id, .is_category = true };
        i += 1;
        for (category.tags) |tag| {
            const name = a.dupe(u8, tag.name) catch |err| return fail(x, err);
            tags[i] = .{ .name = str(name), .id = tag.id.int(), .category_id = category_id, .is_category = false };
            i += 1;
        }
    }
    o.* = tags.ptr;
    n.* = tags.len;
    return .ok;
}

pub export fn rl_export_track_tag_ids(
    e: ?*Export,
    track: u32,
    out: ?*?[*]const u32,
    out_len: ?*usize,
) Status {
    const o = out orelse return invalid("out is NULL");
    const n = out_len orelse return invalid("out_len is NULL");
    o.* = null;
    n.* = 0;
    const x = e orelse return invalid("export is NULL");
    const ids = x.inner.trackTagIds(x.slot(.track_tag_ids), .fromInt(track)) catch |err|
        return fail(x, err);
    putIds(de.TagId, ids, o, n);
    return .ok;
}

// --- tracks: writes ----------------------------------------------------------

pub const TrackInput = extern struct {
    title: Str,
    artist: Str,
    album: Str,
    genre: Str,
    key: Str,
    label: Str,
    composer: Str,
    remixer: Str,
    orig_artist: Str,
    lyricist: Str,
    comment: Str,
    isrc: Str,
    mix_name: Str,
    release_date: Str,
    date_added: Str,
    message: Str,
    file_path: Str,
    filename: Str,
    artwork_device_path: Str,
    analyze_date: Str,
    subtitle: Str,
    title_for_search: Str,
    kuvo_delivery_comment: Str,
    date_created: Str,
    analysis: ?*const Analysis,
    cue_update_count: i64,
    analysis_data_update_count: i64,
    information_update_count: i64,
    tempo: f32,
    bitrate: u32,
    sample_rate: u32,
    file_size: u32,
    track_number: u32,
    sample_depth: u16,
    duration_secs: u16,
    disc_number: u16,
    year: u16,
    play_count: u16,
    file_type: u16,
    rating: u8,
    color: u8,
    autoload_hotcues: bool,
    publish_track_information: bool,
    kuvo_delivery_on: bool,
    has_title_for_search: bool,
    has_date_created: bool,
    has_cue_update_count: bool,
    has_analysis_data_update_count: bool,
    has_information_update_count: bool,
};

/// One input field as its Zig type `T`; `has` is the field's presence flag
/// where `T` is optional.
fn fieldFromC(comptime T: type, value: anytype, has: bool) T {
    return switch (T) {
        []const u8 => slice(value),
        ?[]const u8 => if (has) slice(value) else null,
        ?i64 => if (has) value else null,
        rekordlib.util.ColorIndex, rekordlib.pdb.FileType => @fromBackingInt(value),
        ?*const anlz.Analysis => if (value) |a| &a.record.analysis else null,
        else => value,
    };
}

fn trackInputFromC(c: *const TrackInput) de.TrackInput {
    var input: de.TrackInput = .{};
    inline for (comptime bin.fieldsOf(de.TrackInput)) |f| {
        const has = if (@hasField(TrackInput, "has_" ++ f.name)) @field(c, "has_" ++ f.name) else true;
        @field(input, f.name) = fieldFromC(f.type, @field(c, f.name), has);
    }
    return input;
}

/// The defaults of [TrackInput](#rekordlib.device_export.TrackInput), which
/// are not all zero.
pub export fn rl_track_input_init(input: ?*TrackInput) void {
    const c = input orelse return;
    const defaults: de.TrackInput = .{};
    c.* = std.mem.zeroes(TrackInput);
    inline for (comptime bin.fieldsOf(de.TrackInput)) |f| {
        switch (f.type) {
            bool => @field(c, f.name) = @field(defaults, f.name),
            else => {},
        }
    }
}

pub export fn rl_export_add_track(
    e: ?*Export,
    input: ?*const TrackInput,
    out_id: ?*u32,
    out_is_new: ?*bool,
) Status {
    if (out_id) |p| p.* = 0;
    if (out_is_new) |p| p.* = false;
    const x = e orelse return invalid("export is NULL");
    const c = input orelse return invalid("input is NULL");
    const outcome = x.inner.addTrack(trackInputFromC(c)) catch |err| return fail(x, err);
    if (out_id) |p| p.* = outcome.id.int();
    if (out_is_new) |p| p.* = outcome.is_new;
    return .ok;
}

pub const TrackPatch = extern struct {
    set: u64,
    title: Str,
    artist: Str,
    album: Str,
    genre: Str,
    key: Str,
    label: Str,
    composer: Str,
    remixer: Str,
    orig_artist: Str,
    comment: Str,
    isrc: Str,
    lyricist: Str,
    mix_name: Str,
    release_date: Str,
    date_added: Str,
    message: Str,
    file_path: Str,
    artwork_device_path: Str,
    analyze_date: Str,
    subtitle: Str,
    title_for_search: Str,
    kuvo_delivery_comment: Str,
    date_created: Str,
    analysis: ?*const Analysis,
    cue_update_count: i64,
    analysis_data_update_count: i64,
    information_update_count: i64,
    tempo: f32,
    bitrate: u32,
    sample_rate: u32,
    file_size: u32,
    track_number: u32,
    sample_depth: u16,
    duration_secs: u16,
    disc_number: u16,
    year: u16,
    play_count: u16,
    file_type: u16,
    rating: u8,
    color: u8,
    autoload_hotcues: bool,
    publish_track_information: bool,
    kuvo_delivery_on: bool,
};

/// The `set` bit of the patch field at `index`, in
/// [TrackPatch](#rekordlib.device_export.TrackPatch) declaration order.
fn patchBit(comptime index: usize) u64 {
    return @as(u64, 1) << index;
}

fn trackPatchFromC(c: *const TrackPatch) de.TrackPatch {
    var patch: de.TrackPatch = .{};
    inline for (comptime bin.fieldsOf(de.TrackPatch), 0..) |f, i| {
        if (c.set & patchBit(i) != 0) {
            const Child = @typeInfo(f.type).optional.child;
            @field(patch, f.name) = switch (Child) {
                // A set bit with a NULL analysis leaves the analysis alone.
                *const anlz.Analysis => if (c.analysis) |a| &a.record.analysis else null,
                else => fieldFromC(Child, @field(c, f.name), true),
            };
        }
    }
    return patch;
}

pub export fn rl_export_update_track(e: ?*Export, id: u32, patch: ?*const TrackPatch) Status {
    const x = e orelse return invalid("export is NULL");
    const c = patch orelse return invalid("patch is NULL");
    x.inner.updateTrack(.fromInt(id), trackPatchFromC(c)) catch |err| return fail(x, err);
    return .ok;
}

pub export fn rl_export_remove_track(e: ?*Export, id: u32, delete_analysis_files: bool) Status {
    const x = e orelse return invalid("export is NULL");
    x.inner.removeTrack(.fromInt(id), .{ .delete_analysis_files = delete_analysis_files }) catch |err|
        return fail(x, err);
    return .ok;
}

// --- playlists: writes -------------------------------------------------------

pub export fn rl_export_create_playlist_folder(e: ?*Export, name: Str, parent: u32, out_id: ?*u32) Status {
    if (out_id) |p| p.* = 0;
    const x = e orelse return invalid("export is NULL");
    const id = x.inner.createPlaylistFolder(slice(name), .fromInt(parent)) catch |err| return fail(x, err);
    if (out_id) |p| p.* = id.int();
    return .ok;
}

pub export fn rl_export_create_playlist(e: ?*Export, name: Str, parent: u32, out_id: ?*u32) Status {
    if (out_id) |p| p.* = 0;
    const x = e orelse return invalid("export is NULL");
    const id = x.inner.createPlaylist(slice(name), .fromInt(parent)) catch |err| return fail(x, err);
    if (out_id) |p| p.* = id.int();
    return .ok;
}

pub export fn rl_export_add_track_to_playlist(e: ?*Export, playlist: u32, track: u32) Status {
    const x = e orelse return invalid("export is NULL");
    x.inner.addTrackToPlaylist(.fromInt(playlist), .fromInt(track)) catch |err| return fail(x, err);
    return .ok;
}

pub export fn rl_export_remove_track_from_playlist(e: ?*Export, playlist: u32, track: u32) Status {
    const x = e orelse return invalid("export is NULL");
    x.inner.removeTrackFromPlaylist(.fromInt(playlist), .fromInt(track)) catch |err| return fail(x, err);
    return .ok;
}

pub export fn rl_export_set_playlist_tracks(
    e: ?*Export,
    playlist: u32,
    tracks: ?[*]const u32,
    len: usize,
) Status {
    const x = e orelse return invalid("export is NULL");
    const ids: []const de.TrackId = if (tracks) |p| @ptrCast(p[0..len]) else &.{};
    if (ids.len != len) return invalid("tracks is NULL");
    x.inner.setPlaylistTracks(.fromInt(playlist), ids) catch |err| return fail(x, err);
    return .ok;
}

pub export fn rl_export_rename_playlist_node(e: ?*Export, node: u32, name: Str) Status {
    const x = e orelse return invalid("export is NULL");
    x.inner.renamePlaylistNode(.fromInt(node), slice(name)) catch |err| return fail(x, err);
    return .ok;
}

pub export fn rl_export_move_playlist_node(e: ?*Export, node: u32, new_parent: u32, position: usize) Status {
    const x = e orelse return invalid("export is NULL");
    x.inner.movePlaylistNode(.fromInt(node), .fromInt(new_parent), position) catch |err|
        return fail(x, err);
    return .ok;
}

pub export fn rl_export_remove_playlist_node(e: ?*Export, node: u32) Status {
    const x = e orelse return invalid("export is NULL");
    x.inner.removePlaylistNode(.fromInt(node)) catch |err| return fail(x, err);
    return .ok;
}

// --- history: writes ---------------------------------------------------------

pub export fn rl_export_create_history_session(e: ?*Export, name: Str, out_id: ?*u32) Status {
    if (out_id) |p| p.* = 0;
    const x = e orelse return invalid("export is NULL");
    const id = x.inner.createHistorySession(slice(name)) catch |err| return fail(x, err);
    if (out_id) |p| p.* = id.int();
    return .ok;
}

pub export fn rl_export_add_track_to_history(e: ?*Export, history: u32, track: u32) Status {
    const x = e orelse return invalid("export is NULL");
    x.inner.addTrackToHistory(.fromInt(history), .fromInt(track)) catch |err| return fail(x, err);
    return .ok;
}

pub export fn rl_export_rename_history_session(e: ?*Export, history: u32, name: Str) Status {
    const x = e orelse return invalid("export is NULL");
    x.inner.renameHistorySession(.fromInt(history), slice(name)) catch |err| return fail(x, err);
    return .ok;
}

pub export fn rl_export_remove_history_session(e: ?*Export, history: u32) Status {
    const x = e orelse return invalid("export is NULL");
    x.inner.removeHistorySession(.fromInt(history)) catch |err| return fail(x, err);
    return .ok;
}

// --- tags: writes ------------------------------------------------------------

pub export fn rl_export_get_or_create_tag_category(e: ?*Export, name: Str, out_id: ?*u32) Status {
    if (out_id) |p| p.* = 0;
    const x = e orelse return invalid("export is NULL");
    const id = x.inner.getOrCreateTagCategory(slice(name)) catch |err| return fail(x, err);
    if (out_id) |p| p.* = id.int();
    return .ok;
}

pub export fn rl_export_get_or_create_tag(e: ?*Export, category: u32, name: Str, out_id: ?*u32) Status {
    if (out_id) |p| p.* = 0;
    const x = e orelse return invalid("export is NULL");
    const id = x.inner.getOrCreateTag(.fromInt(category), slice(name)) catch |err| return fail(x, err);
    if (out_id) |p| p.* = id.int();
    return .ok;
}

pub export fn rl_export_add_tags_to_track(
    e: ?*Export,
    track: u32,
    tags: ?[*]const u32,
    len: usize,
) Status {
    const x = e orelse return invalid("export is NULL");
    const ids: []const de.TagId = if (tags) |p| @ptrCast(p[0..len]) else &.{};
    if (ids.len != len) return invalid("tags is NULL");
    x.inner.addTagsToTrack(.fromInt(track), ids) catch |err| return fail(x, err);
    return .ok;
}

pub export fn rl_export_remove_tags_from_track(
    e: ?*Export,
    track: u32,
    tags: ?[*]const u32,
    len: usize,
) Status {
    const x = e orelse return invalid("export is NULL");
    const ids: []const de.TagId = if (tags) |p| @ptrCast(p[0..len]) else &.{};
    if (ids.len != len) return invalid("tags is NULL");
    x.inner.removeTagsFromTrack(.fromInt(track), ids) catch |err| return fail(x, err);
    return .ok;
}

// One id space in C: these three take a tag's id or a category's.

pub export fn rl_export_rename_tag(e: ?*Export, tag: u32, name: Str) Status {
    const x = e orelse return invalid("export is NULL");
    x.inner.renameTag(.fromInt(tag), slice(name)) catch |tag_err| switch (tag_err) {
        error.NotATag => x.inner.renameTagCategory(.fromInt(tag), slice(name)) catch |err| return fail(x, err),
        else => return fail(x, tag_err),
    };
    return .ok;
}

pub export fn rl_export_move_tag(e: ?*Export, tag: u32, position: usize) Status {
    const x = e orelse return invalid("export is NULL");
    x.inner.moveTag(.fromInt(tag), position) catch |tag_err| switch (tag_err) {
        error.NotATag => x.inner.moveTagCategory(.fromInt(tag), position) catch |err| return fail(x, err),
        else => return fail(x, tag_err),
    };
    return .ok;
}

pub export fn rl_export_move_tag_to_category(e: ?*Export, tag: u32, category: u32, position: usize) Status {
    const x = e orelse return invalid("export is NULL");
    x.inner.moveTagToCategory(.fromInt(tag), .fromInt(category), position) catch |err|
        return fail(x, err);
    return .ok;
}

pub export fn rl_export_remove_tag(e: ?*Export, tag: u32) Status {
    const x = e orelse return invalid("export is NULL");
    x.inner.removeTag(.fromInt(tag)) catch |tag_err| switch (tag_err) {
        error.NotATag => x.inner.removeTagCategory(.fromInt(tag)) catch |err| return fail(x, err),
        else => return fail(x, tag_err),
    };
    return .ok;
}

// --- settings ----------------------------------------------------------------

const setting_kinds = [_]de.SettingKind{ .dev_setting, .djm_my_setting, .my_setting, .my_setting2 };

/// The id of the patchable field at `index` of a setting file: the file in
/// the high byte, the field's place among the patchable ones in the low.
fn settingId(comptime kind: de.SettingKind, comptime index: usize) u32 {
    return (@as(u32, @backingInt(kind)) << 8) | @as(u32, index);
}

pub export fn rl_export_get_setting(e: ?*Export, setting: u32, out_value: ?*u8, out_present: ?*bool) Status {
    const value = out_value orelse return invalid("out_value is NULL");
    const present = out_present orelse return invalid("out_present is NULL");
    value.* = 0;
    present.* = false;
    const x = e orelse return invalid("export is NULL");
    const settings = x.inner.settings() catch |err| return fail(x, err);
    inline for (setting_kinds) |kind| {
        inline for (comptime bin.fieldsOf(de.SettingPatch(kind)), 0..) |f, i| {
            if (setting == settingId(kind, i)) {
                if (@field(settings, @tagName(kind))) |payload| {
                    value.* = @backingInt(@field(payload, f.name));
                    present.* = true;
                }
                return .ok;
            }
        }
    }
    return invalid("unknown setting");
}

pub export fn rl_export_set_setting(e: ?*Export, setting: u32, value: u8) Status {
    const x = e orelse return invalid("export is NULL");
    inline for (setting_kinds) |kind| {
        const Patch = de.SettingPatch(kind);
        inline for (comptime bin.fieldsOf(Patch), 0..) |f, i| {
            if (setting == settingId(kind, i)) {
                const Value = @typeInfo(f.type).optional.child;
                var file_patch: Patch = .{};
                // The value types are non-exhaustive: a byte the library
                // has no name for is written as given, as it is read.
                @field(file_patch, f.name) = @as(Value, @fromBackingInt(value));
                var patch: de.SettingsPatch = .{};
                @field(patch, @tagName(kind)) = file_patch;
                x.inner.updateSettings(patch) catch |err| return fail(x, err);
                return .ok;
            }
        }
    }
    return invalid("unknown setting");
}

// --- analysis ----------------------------------------------------------------

pub const Beat = extern struct {
    time_ms: u32,
    tempo_centi_bpm: u16,
    beat_number: u16,
};

pub const Cue = extern struct {
    comment: Str,
    hot_cue: u32,
    time_ms: u32,
    loop_time_ms: u32,
    loop_numerator: u16,
    loop_denominator: u16,
    is_loop: bool,
    color: u8,
    hot_cue_color_index: u8,
    r: u8,
    g: u8,
    b: u8,
};

pub const WaveformKind = enum(c_int) {
    preview_mono = 0,
    tiny_preview = 1,
    detail_mono = 2,
    color_preview = 3,
    color_detail = 4,
    band3_preview = 5,
    band3_detail = 6,
};
const len_waveform_kinds = @typeInfo(WaveformKind).@"enum".field_names.len;

/// Bytes one column of `kind` takes in the array `rl_analysis_waveform`
/// hands out.
fn waveformColumnSize(kind: WaveformKind) usize {
    return switch (kind) {
        .preview_mono, .tiny_preview, .detail_mono => 1,
        .color_preview => 6,
        .color_detail => 2,
        .band3_preview, .band3_detail => 3,
    };
}

pub const Analysis = struct {
    record: anlz.AnalysisRecord,
    /// Holds what the accessors convert, for the object's life.
    cache: std.heap.ArenaAllocator,
    beats: ?[]const Beat = null,
    cues: ?[]const Cue = null,
    waveforms: [len_waveform_kinds]?[]const u8 = @splat(null),

    /// Takes `record` over, unless it fails.
    fn create(record: anlz.AnalysisRecord) error{OutOfMemory}!*Analysis {
        const a = try gpa.create(Analysis);
        a.* = .{ .record = record, .cache = std.heap.ArenaAllocator.init(gpa) };
        return a;
    }
};

pub export fn rl_analysis_free(analysis: ?*Analysis) void {
    const a = analysis orelse return;
    a.cache.deinit();
    a.record.deinit();
    gpa.destroy(a);
}

pub export fn rl_export_track_analysis(e: ?*Export, id: u32, out: ?*?*Analysis) Status {
    const o = out orelse return invalid("out is NULL");
    o.* = null;
    const x = e orelse return invalid("export is NULL");
    var parsed = (x.inner.trackAnalysis(.fromInt(id)) catch |err| return fail(x, err)) orelse
        return .ok;
    o.* = Analysis.create(parsed) catch |err| {
        parsed.deinit();
        return fail(x, err);
    };
    return .ok;
}

pub const BeatMarker = extern struct {
    sample_offset: f64,
    index: i32,
};

pub const CueInput = extern struct {
    label: Str,
    sample_offset: f64,
    loop_end: f64,
    hot_cue: u32,
    is_loop: bool,
    r: u8,
    g: u8,
    b: u8,
};

pub const PerformanceData = extern struct {
    sample_count: u64,
    tempo: f64,
    main_cue: f64,
    beatgrid: ?[*]const BeatMarker,
    len_beatgrid: usize,
    cues: ?[*]const CueInput,
    len_cues: usize,
    sample_rate: u32,
    has_tempo: bool,
    has_main_cue: bool,
};

pub const PcmLayout = enum(c_int) {
    mono = 0,
    interleaved = 1,
    planar = 2,
};

pub const Pcm = extern struct {
    samples: ?[*]const f32,
    right: ?[*]const f32,
    len_samples: usize,
    layout: c_int,
};

pub const Band = extern struct {
    low: u8,
    mid: u8,
    high: u8,
    peak: u8,
};

/// Joins `columns` and the performance data into an analysis object.
/// `columns` stays the caller's, and so does `grid`, which replaces the
/// performance data's beat grid and tempo when given.
fn buildAnalysis(
    pd: *const PerformanceData,
    columns: *const anlz.WaveformColumns,
    grid: ?*const anlz.AnalyzedBeatgrid,
) anyerror!*Analysis {
    if (pd.beatgrid == null and pd.len_beatgrid > 0) return error.NullBeatgrid;
    if (pd.cues == null and pd.len_cues > 0) return error.NullCues;

    const beatgrid = try gpa.alloc(anlz.BeatMarker, pd.len_beatgrid);
    defer gpa.free(beatgrid);
    for (beatgrid, 0..) |*marker, i| {
        const c = pd.beatgrid.?[i];
        marker.* = .{ .index = c.index, .sample_offset = c.sample_offset };
    }
    const cues = try gpa.alloc(anlz.CueInput, pd.len_cues);
    defer gpa.free(cues);
    for (cues, 0..) |*cue, i| {
        const c = pd.cues.?[i];
        cue.* = .{
            .hot_cue = c.hot_cue,
            .sample_offset = c.sample_offset,
            .loop_end = if (c.is_loop) c.loop_end else null,
            .label = slice(c.label),
            .rgb = .{ c.r, c.g, c.b },
        };
    }

    var record = try anlz.buildAnalysis(gpa, .{
        .sample_rate = pd.sample_rate,
        .sample_count = pd.sample_count,
        .tempo = if (pd.has_tempo) pd.tempo else null,
        .beatgrid = beatgrid,
        .analyzed_beatgrid = grid,
        .main_cue = if (pd.has_main_cue) pd.main_cue else null,
        .cues = cues,
    }, columns);
    return Analysis.create(record) catch |err| {
        record.deinit();
        return err;
    };
}

fn buildFailure(err: anyerror) Status {
    return switch (err) {
        error.NullBeatgrid => invalid("beatgrid is NULL"),
        error.NullCues => invalid("cues is NULL"),
        else => fail(null, err),
    };
}

/// The audio of a `Pcm`, checked.
fn pcmInput(p: *const Pcm) error{ UnknownLayout, NullSamples, NullRight }!anlz.PcmInput {
    const layout = std.enums.fromInt(PcmLayout, p.layout) orelse return error.UnknownLayout;
    const samples: []const f32 = if (p.samples) |ptr| ptr[0..p.len_samples] else &.{};
    if (samples.len != p.len_samples) return error.NullSamples;
    return switch (layout) {
        .mono => .{ .mono = samples },
        .interleaved => .{ .interleaved = samples },
        .planar => .{ .planar = .{
            .left = samples,
            .right = if (p.right) |ptr| ptr[0..p.len_samples] else return error.NullRight,
        } },
    };
}

fn pcmFailure(err: anyerror) Status {
    return switch (err) {
        error.UnknownLayout => invalid("unknown PCM layout"),
        error.NullSamples => invalid("samples is NULL"),
        error.NullRight => invalid("right is NULL"),
        else => fail(null, err),
    };
}

pub export fn rl_analysis_build(pd: ?*const PerformanceData, pcm: ?*const Pcm, out: ?*?*Analysis) Status {
    const o = out orelse return invalid("out is NULL");
    o.* = null;
    const data = pd orelse return invalid("performance data is NULL");

    var columns: anlz.WaveformColumns = .{};
    defer columns.deinit(gpa);
    if (pcm) |p| {
        const input = pcmInput(p) catch |err| return pcmFailure(err);
        columns = anlz.buildColumnsFromPcm(gpa, input) catch |err| return fail(null, err);
    }
    o.* = buildAnalysis(data, &columns, null) catch |err| return buildFailure(err);
    return .ok;
}

pub const TempoRange = enum(c_int) {
    @"70_180" = 1,
    @"48_95" = 2,
    @"58_115" = 3,
    @"68_135" = 4,
    @"78_155" = 5,
    @"88_175" = 6,
    @"98_195" = 7,
    @"108_215" = 8,
    @"118_235" = 9,
    @"128_255" = 10,
};

pub export fn rl_analysis_build_with_beatgrid(
    pd: ?*const PerformanceData,
    pcm: ?*const Pcm,
    tempo_range: c_int,
    out_tempo: ?*f64,
    out: ?*?*Analysis,
) Status {
    const o = out orelse return invalid("out is NULL");
    o.* = null;
    if (out_tempo) |t| t.* = 0;
    const data = pd orelse return invalid("performance data is NULL");
    const p = pcm orelse return invalid("pcm is NULL");
    const range = std.enums.fromInt(TempoRange, tempo_range) orelse return invalid("unknown tempo range");
    const input = pcmInput(p) catch |err| return pcmFailure(err);

    var columns = anlz.buildColumnsFromPcm(gpa, input) catch |err| return fail(null, err);
    defer columns.deinit(gpa);
    var grid = anlz.buildBeatgridFromPcm(gpa, input, .{
        .tempo_range = @fromBackingInt(@intCast(@backingInt(range))),
    }) catch |err| return fail(null, err);
    defer grid.deinit(gpa);
    o.* = buildAnalysis(data, &columns, &grid) catch |err| return buildFailure(err);
    if (out_tempo) |t| t.* = grid.tempo;
    return .ok;
}

pub export fn rl_analysis_build_from_bands(
    pd: ?*const PerformanceData,
    bands: ?[*]const Band,
    len: usize,
    out: ?*?*Analysis,
) Status {
    const o = out orelse return invalid("out is NULL");
    o.* = null;
    const data = pd orelse return invalid("performance data is NULL");
    if (bands == null and len > 0) return invalid("bands is NULL");

    const list = gpa.alloc(anlz.Band, len) catch |err| return fail(null, err);
    defer gpa.free(list);
    for (list, 0..) |*band, i| {
        const c = bands.?[i];
        band.* = .{ .low = c.low, .mid = c.mid, .high = c.high, .peak = c.peak };
    }
    var columns = anlz.buildColumnsFromBands(gpa, list) catch |err| return fail(null, err);
    defer columns.deinit(gpa);
    o.* = buildAnalysis(data, &columns, null) catch |err| return buildFailure(err);
    return .ok;
}

pub export fn rl_analysis_beats(analysis: ?*Analysis, out: ?*?[*]const Beat, out_len: ?*usize) Status {
    const o = out orelse return invalid("out is NULL");
    const n = out_len orelse return invalid("out_len is NULL");
    o.* = null;
    n.* = 0;
    const a = analysis orelse return invalid("analysis is NULL");
    if (a.beats == null) {
        const grid = a.record.analysis.beats orelse &.{};
        const beats = a.cache.allocator().alloc(Beat, grid.len) catch |err| return fail(null, err);
        for (beats, grid) |*dst, src| {
            dst.* = .{ .time_ms = src.time, .tempo_centi_bpm = src.tempo, .beat_number = src.beat_number };
        }
        a.beats = beats;
    }
    o.* = a.beats.?.ptr;
    n.* = a.beats.?.len;
    return .ok;
}

/// The analysis's cues as one list, memory cues first. The extended lists
/// (`PCO2`) carry everything the plain ones (`PCOB`) do, so they answer
/// where the analysis has them.
fn collectCues(a: std.mem.Allocator, analysis: *const anlz.Analysis) error{OutOfMemory}![]const Cue {
    var out: std.ArrayList(Cue) = .empty;
    const extended = analysis.memory_cues_extended != null or analysis.hot_cues_extended != null;
    if (extended) {
        const lists = [_]?[]anlz.ExtendedCue{ analysis.memory_cues_extended, analysis.hot_cues_extended };
        for (lists) |list| for (list orelse &.{}) |cue| {
            // A comment that does not decode reads as none.
            const comment: []const u8 = cue.comment.utf8(a) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => "",
            };
            try out.append(a, .{
                .comment = str(comment),
                .hot_cue = cue.hot_cue,
                .time_ms = cue.time,
                .loop_time_ms = cue.loop_time,
                .loop_numerator = cue.loop_numerator,
                .loop_denominator = cue.loop_denominator,
                .is_loop = cue.cue_type == .loop,
                .color = @backingInt(cue.color),
                .hot_cue_color_index = cue.hot_cue_color_index,
                .r = cue.hot_cue_color_rgb[0],
                .g = cue.hot_cue_color_rgb[1],
                .b = cue.hot_cue_color_rgb[2],
            });
        };
    } else {
        const lists = [_]?[]anlz.Cue{ analysis.memory_cues, analysis.hot_cues };
        for (lists) |list| for (list orelse &.{}) |cue| {
            try out.append(a, .{
                .comment = str(""),
                .hot_cue = cue.hot_cue,
                .time_ms = cue.time,
                .loop_time_ms = cue.loop_time,
                .loop_numerator = 0,
                .loop_denominator = 0,
                .is_loop = cue.cue_type == .loop,
                .color = 0,
                .hot_cue_color_index = 0,
                .r = 0,
                .g = 0,
                .b = 0,
            });
        };
    }
    return out.items;
}

pub export fn rl_analysis_cues(analysis: ?*Analysis, out: ?*?[*]const Cue, out_len: ?*usize) Status {
    const o = out orelse return invalid("out is NULL");
    const n = out_len orelse return invalid("out_len is NULL");
    o.* = null;
    n.* = 0;
    const a = analysis orelse return invalid("analysis is NULL");
    if (a.cues == null) {
        a.cues = collectCues(a.cache.allocator(), &a.record.analysis) catch |err| return fail(null, err);
    }
    o.* = a.cues.?.ptr;
    n.* = a.cues.?.len;
    return .ok;
}

/// The columns of one waveform as the bytes the header documents; null
/// where the analysis has no such section.
fn waveformBytes(
    a: std.mem.Allocator,
    analysis: *const anlz.Analysis,
    kind: WaveformKind,
) error{OutOfMemory}!?[]const u8 {
    switch (kind) {
        // One-byte packed columns are their wire bytes already.
        .preview_mono => return if (analysis.preview_mono) |columns| @ptrCast(columns) else null,
        .tiny_preview => return if (analysis.tiny_preview) |columns| @ptrCast(columns) else null,
        .detail_mono => return if (analysis.detail_mono) |columns| @ptrCast(columns) else null,
        .color_preview => {
            const columns = analysis.color_preview orelse return null;
            const bytes = try a.alloc(u8, columns.len * 6);
            for (columns, 0..) |c, i| {
                bytes[i * 6 ..][0..6].* = .{
                    c.mono_max, c.mono_min, c.energy_low_wide, c.energy_low, c.energy_mid, c.energy_high,
                };
            }
            return bytes;
        },
        .color_detail => {
            const columns = analysis.color_detail orelse return null;
            const bytes = try a.alloc(u8, columns.len * 2);
            for (columns, 0..) |c, i| {
                std.mem.writeInt(u16, bytes[i * 2 ..][0..2], @bitCast(c), .big);
            }
            return bytes;
        },
        .band3_preview, .band3_detail => {
            const columns = (if (kind == .band3_preview) analysis.band3_preview else analysis.band3_detail) orelse
                return null;
            const bytes = try a.alloc(u8, columns.len * 3);
            for (columns, 0..) |c, i| {
                bytes[i * 3 ..][0..3].* = .{ c.energy_low, c.energy_mid, c.energy_high };
            }
            return bytes;
        },
    }
}

pub export fn rl_waveform_column_size(kind: c_int) usize {
    const k = std.enums.fromInt(WaveformKind, kind) orelse return 0;
    return waveformColumnSize(k);
}

pub export fn rl_analysis_waveform(
    analysis: ?*Analysis,
    kind: c_int,
    out: ?*?[*]const u8,
    out_len_columns: ?*usize,
) Status {
    const o = out orelse return invalid("out is NULL");
    const n = out_len_columns orelse return invalid("out_len_columns is NULL");
    o.* = null;
    n.* = 0;
    const a = analysis orelse return invalid("analysis is NULL");
    const k = std.enums.fromInt(WaveformKind, kind) orelse return invalid("unknown waveform kind");
    const cached = &a.waveforms[@intCast(@backingInt(k))];
    if (cached.* == null) {
        cached.* = (waveformBytes(a.cache.allocator(), &a.record.analysis, k) catch |err| return fail(null, err)) orelse
            return .ok;
    }
    o.* = cached.*.?.ptr;
    n.* = cached.*.?.len / waveformColumnSize(k);
    return .ok;
}

pub export fn rl_analysis_band3_scales(analysis: ?*const Analysis, out: ?*[3]u16) bool {
    const a = analysis orelse return false;
    const o = out orelse return false;
    o.* = a.record.analysis.band3_scales orelse return false;
    return true;
}

// --- artwork -----------------------------------------------------------------

pub const ArtworkSpec = extern struct {
    thumbnail_path: [64]u8,
    medium_path: [64]u8,
    ol_thumbnail_path: [64]u8,
    ol_medium_path: [64]u8,
    thumbnail_width: u16,
    thumbnail_height: u16,
    medium_width: u16,
    medium_height: u16,
};

pub export fn rl_artwork_spec_for(id: u32, out: ?*ArtworkSpec) Status {
    const o = out orelse return invalid("out is NULL");
    o.* = std.mem.zeroes(ArtworkSpec);
    var spec = de.artworkSpec(gpa, id) catch |err| return fail(null, err);
    defer spec.deinit(gpa);
    inline for (.{ "thumbnail_path", "medium_path", "ol_thumbnail_path", "ol_medium_path" }) |name| {
        const path: []const u8 = @field(spec, name);
        // The longest path an id can name is 44 bytes, so the NUL fits.
        @memcpy(@field(o, name)[0..path.len], path);
    }
    o.thumbnail_width = spec.thumbnail_resolution.width;
    o.thumbnail_height = spec.thumbnail_resolution.height;
    o.medium_width = spec.medium_resolution.width;
    o.medium_height = spec.medium_resolution.height;
    return .ok;
}

// --- header checks -----------------------------------------------------------

/// `name` in upper case, for the header's constant names.
fn upper(comptime name: []const u8) []const u8 {
    comptime {
        var buf: [name.len]u8 = undefined;
        for (&buf, name) |*dst, c| dst.* = std.ascii.toUpper(c);
        const result = buf;
        return &result;
    }
}

/// A `CamelCase` type name as `UPPER_SNAKE`.
fn upperSnake(comptime name: []const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (name, 0..) |c, i| {
            if (i > 0 and std.ascii.isUpper(c) and !std.ascii.isUpper(name[i - 1])) out = out ++ "_";
            out = out ++ [1]u8{std.ascii.toUpper(c)};
        }
        return out;
    }
}

/// The last component of a type's name.
fn shortTypeName(comptime T: type) []const u8 {
    comptime {
        const full = @typeName(T);
        const dot = std.mem.lastIndexOfScalar(u8, full, '.') orelse return full;
        return full[dot + 1 ..];
    }
}

/// The header's name of a setting file, as its constants spell it.
fn settingKindName(comptime kind: de.SettingKind) []const u8 {
    return switch (kind) {
        .dev_setting => "DEV",
        .djm_my_setting => "DJM",
        .my_setting => "MY",
        .my_setting2 => "MY2",
    };
}

fn expectConstant(comptime name: []const u8, comptime value: comptime_int) void {
    if (!@hasDecl(h, name)) @compileError("the C header lacks " ++ name);
    if (@field(h, name) != value) @compileError("the C header's " ++ name ++ " has another value");
}

/// Fails the build unless the header's struct `C` has exactly the fields of
/// `Z`: the same names, in the same order, at the same offsets and sizes.
fn expectStruct(comptime Z: type, comptime c_name: []const u8) void {
    if (!@hasDecl(h, c_name)) @compileError("the C header lacks " ++ c_name);
    const C = @field(h, c_name);
    const z = bin.fieldsOf(Z);
    const c = bin.fieldsOf(C);
    if (z.len != c.len) @compileError(c_name ++ ": the C header has another number of fields");
    for (z, c) |zf, cf| {
        if (!std.mem.eql(u8, zf.name, cf.name))
            @compileError(c_name ++ ": expected field " ++ zf.name ++ ", the C header has " ++ cf.name);
        if (@offsetOf(Z, zf.name) != @offsetOf(C, cf.name) or @sizeOf(zf.type) != @sizeOf(cf.type))
            @compileError(c_name ++ ": field " ++ zf.name ++ " differs in the C header");
    }
    if (@sizeOf(Z) != @sizeOf(C)) @compileError(c_name ++ ": the C header has another size");
}

/// Fails the build unless every `rl_*` function here is declared by the
/// header, and the other way round, with parameters and results of the same
/// number and size.
fn expectFunctions() void {
    const self = @This();
    for (std.meta.declarations(self)) |name| {
        if (!std.mem.startsWith(u8, name, "rl_")) continue;
        if (!@hasDecl(h, name)) @compileError("the C header lacks " ++ name);
        const z = @typeInfo(@TypeOf(@field(self, name))).@"fn";
        const c = @typeInfo(@TypeOf(@field(h, name))).@"fn";
        if (z.param_types.len != c.param_types.len)
            @compileError(name ++ ": the C header has another number of parameters");
        for (z.param_types, c.param_types) |zp, cp| {
            if (@sizeOf(zp.?) != @sizeOf(cp.?))
                @compileError(name ++ ": a parameter differs in the C header");
        }
        if (@sizeOf(z.return_type.?) != @sizeOf(c.return_type.?))
            @compileError(name ++ ": the result differs in the C header");
    }
    for (std.meta.declarations(h)) |name| {
        if (!std.mem.startsWith(u8, name, "rl_")) continue;
        // Defined by the header itself.
        if (std.mem.eql(u8, name, "rl_str_c")) continue;
        if (@typeInfo(@TypeOf(@field(h, name))) != .@"fn") continue;
        if (!@hasDecl(self, name)) @compileError("the C header declares " ++ name ++ ", which nothing exports");
    }
}

comptime {
    @setEvalBranchQuota(200_000);

    expectStruct(Str, "rl_str");
    expectStruct(CreateOptions, "rl_create_options");
    expectStruct(Track, "rl_track");
    expectStruct(TrackInput, "rl_track_input");
    expectStruct(TrackPatch, "rl_track_patch");
    expectStruct(PlaylistNode, "rl_playlist_node");
    expectStruct(HistorySession, "rl_history_session");
    expectStruct(Tag, "rl_tag");
    expectStruct(Beat, "rl_beat");
    expectStruct(Cue, "rl_cue");
    expectStruct(BeatMarker, "rl_beat_marker");
    expectStruct(CueInput, "rl_cue_input");
    expectStruct(PerformanceData, "rl_performance_data");
    expectStruct(Pcm, "rl_pcm");
    expectStruct(Band, "rl_band");
    expectStruct(ArtworkSpec, "rl_artwork_spec");
    expectFunctions();

    for (std.enums.values(Status)) |status| {
        expectConstant("RL_" ++ upper(@tagName(status)), @backingInt(status));
    }
    for (std.enums.values(WaveformKind)) |kind| {
        expectConstant("RL_WAVEFORM_KIND_" ++ upper(@tagName(kind)), @backingInt(kind));
    }
    for (std.enums.values(PcmLayout)) |layout| {
        expectConstant("RL_PCM_" ++ upper(@tagName(layout)), @backingInt(layout));
    }
    for (std.enums.values(TempoRange)) |range| {
        expectConstant("RL_TEMPO_RANGE_" ++ @tagName(range), @backingInt(range));
        // The C values are the analysis' own.
        const own = std.enums.fromInt(anlz.TempoRange, @backingInt(range)).?;
        const bounds = own.bounds();
        if (!std.mem.eql(u8, @tagName(range), std.fmt.comptimePrint("{d}_{d}", .{ bounds.low, bounds.high })))
            @compileError("tempo range " ++ @tagName(range) ++ " names another range than the analysis");
    }
    for (bin.fieldsOf(de.TrackPatch), 0..) |f, i| {
        expectConstant("RL_PATCH_" ++ upper(f.name), patchBit(i));
    }
    for (std.enums.values(rekordlib.util.ColorIndex)) |color| {
        expectConstant("RL_COLOR_" ++ upper(@tagName(color)), @backingInt(color));
    }
    for (std.enums.values(rekordlib.pdb.FileType)) |file_type| {
        expectConstant("RL_FILE_TYPE_" ++ upper(@tagName(file_type)), @backingInt(file_type));
    }
    expectConstant("RL_PLAYLIST_ROOT", de.PlaylistNodeId.root.int());

    // The generated settings header: one id per patchable field, one
    // constant per value.
    for (setting_kinds) |kind| {
        for (bin.fieldsOf(de.SettingPatch(kind)), 0..) |f, i| {
            expectConstant("RL_SETTING_" ++ settingKindName(kind) ++ "_" ++ upper(f.name), settingId(kind, i));
            const Value = @typeInfo(f.type).optional.child;
            for (std.enums.values(Value)) |value| {
                expectConstant(
                    "RL_" ++ upperSnake(shortTypeName(Value)) ++ "_" ++ upper(@tagName(value)),
                    @backingInt(value),
                );
            }
        }
    }
}
