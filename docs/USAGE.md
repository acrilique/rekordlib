# Usage

All snippets assume `root` (the export's directory, as a host path), `io: std.Io`, and `alloc: std.mem.Allocator` in scope. `open` and `create` take the directory `root` is relative to; the snippets pass `std.Io.Dir.cwd()`, and an absolute `root` ignores it. The handle opens that directory again for itself, so you can close yours right after the call.

## Device export

The library provides ways to create and open a Rekordbox USB export. For instance, you could modify a track inside an existing export:

```zig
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
```

The above code opens a Rekordbox export from `root`, finds a track by title, and updates its title. `save` writes the changes back to the export. `tracks()` iterates the same views when you need them all. A view's strings live until the iterator's next `next` call, so dupe anything that must outlive it. Mutating the export invalidates the iterator.

Reads allocate by what they return. A result with its own `deinit` (a tree, a list, a record, an iterator) is built with the allocator given to `open` or `create` and frees itself. A read that returns a bare slice, such as `playlistTrackIds`, takes the allocator you free it with.

Renaming goes through the same patch: if `updateTrack` gets a non-null `file_path`, the track is renamed. `save` carries the analysis along: the ANLZ siblings are re-serialized into the USBANLZ folder the new path hashes to, and the old folder is deleted.

Re-analysing goes through the patch too: a non-null `analysis` (built like the one `addTrack` takes, shown below) replaces the track's ANLZ files at the next `save`, and the track keeps its id, playlists and tags. The replacement is wholesale. A sibling the new analysis has no data for is deleted, and nothing of the old files is kept: a section the new `Analysis` leaves null (say Rekordbox's `PVBR` or `PQT2`, which `buildAnalysis` does not produce) is gone.

To read a track's analysis, or to change part of it and keep the rest, use `trackAnalysis`. It reads the three ANLZ siblings into one `Analysis`, and what it returns can go straight back through the patch:

```zig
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
```

Hot and memory cues are separate lists, each in a plain form (`hot_cues`, `memory_cues`) and an extended one that carries labels and colors (`hot_cues_extended`, `memory_cues_extended`); the example touches only the plain list, so a real edit would add the cue to both. The read keeps every section of the files, including the ones this library has no type for, so a file Rekordbox wrote comes back out byte for byte when nothing was changed. An unsaved change counts: a queued analysis is what `trackAnalysis` returns, before `save` as after.

`save` lands everything, in an order a crash cannot corrupt:

1. the default directory tree (created exports)
2. queued setting files
3. queued ANLZ files
4. relocated ANLZ
5. `exportExt.pdb`
6. the OneLibrary (OL) db (`exportLibrary.db`)
7. `export.pdb` (last)

A crash leaves the old index naming a consistent export. A failed save keeps its queues for a retry.

A track can also be removed:

```zig
// The analysis directory is kept by default — another track's path may
// hash onto it; pass .{ .delete_analysis_files = true } to delete it too.
try ex.removeTrack(id, .{});
```

You can also create a new export from scratch:

```zig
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
```

Here we created a new export. `buildColumnsFromPcm` obtained the anlz waveform data from the PCM samples. `buildAnalysis` copied those columns into an `AnalysisRecord`, the same type `trackAnalysis` returns: it owns its `analysis` and frees it in `deinit`, while the columns stay yours to free. We added a new track to the export, and added that track to a playlist. The audio file itself is yours to place — `addTrack` only writes the database rows and the ANLZ files. If you add a `file_path` the export already carries, the track is not duplicated: the existing track comes back, with `is_new = false` in the outcome.

The `buildColumnsFromPcm` function does give you a very good approximation of what Rekordbox would compute. The DSP pipeline it invokes was implemented through black-box reverse engineering, plus a few rounds of AI-assisted static analysis of the Rekordbox binary using Ghidra. It has helped me get a better idea of what the different sections of the ANLZ files actually mean, and I intend to contribute this information to the Pioneer reverse engineering community.

An alternative to `buildColumnsFromPcm` is `buildColumnsFromBands`, which builds the anlz columns from your own 3-band data. This is useful if you have already analyzed the track with another tool and want to use that data instead of passing the PCM samples around. It's an approach closer to what `libdjinterop` does. The input is one `Band` per 150 Hz column of the track — low/mid/high band energies plus an optional overall peak, each 0-255:

```zig
const bands = [_]rekordlib.anlz.Band{
    .{ .low = 96, .mid = 160, .high = 20, .peak = 190 },
    .{ .low = 88, .mid = 171, .high = 24, .peak = 195 },
    // ...
};

var columns = try rekordlib.anlz.buildColumnsFromBands(alloc, &bands);
defer columns.deinit(alloc);
```

The result feeds `buildAnalysis` exactly like `buildColumnsFromPcm`'s does. Rolling your own DSP pipeline means filling a `WaveformColumns` (or a whole `Analysis`) yourself.

The beat grid can come from the audio as well. `buildBeatgridFromPcm` runs Rekordbox's beat analysis on the samples and returns the grid it lays: one tempo for the whole track and evenly spaced beats, each with its place in the bar.

```zig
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
```

This one is not an approximation. The analyzer of Rekordbox 6.8.6 was transcribed function by function from the binary, and every stage was compared with the binary's own output, run in an emulator, until the two agreed bit for bit: on lossless files the grid is the one Rekordbox writes, `PQTZ` and `PQT2` alike. It covers the Normal analysis mode, where the tempo is constant; the Dynamic mode is not implemented. Mind lossy files: an MP3 decodes with a delay that depends on the decoder, and the grid moves with the samples (see `mp3_analysis_offset_samples`).

An empty grid is a result too: Rekordbox finds no beat in silence, in a plain tone, or in a sample too short to hold a few beats, and writes no grid for those.

One result is deliberately not Rekordbox's. When a tempo lies just under the BPM range and its double just over it (127.8 BPM in the 128-255 range), Rekordbox writes a doubled grid followed by a quarter-tempo one, with beat times that run backwards. `buildBeatgridFromPcm` leaves such a grid as it found it.

`renamePlaylistNode` renames a playlist or a folder, keeping its id, its place in the tree and its entries. `movePlaylistNode` puts a node under another folder, or at another position among its siblings. `removePlaylistNode` removes a playlist with its entries, or a folder with everything under it; the tracks themselves stay in the export.

A playlist's entries can be changed afterwards. `removeTrackFromPlaylist` drops every entry of one track, and `setPlaylistTracks` replaces the whole list, which is how entries are reordered:

```zig
try ex.removeTrackFromPlaylist(playlist, track.id);
try ex.setPlaylistTracks(playlist, &.{ track.id, other.id });
```

Tags live in the tag database (`exportExt.pdb`), which loads lazily on first use. Both this db and the OneLibrary one organize them as the same tree — categories at the top, tags as the leaves under a category, each row pointing at its parent by id:

```zig
const category = try ex.getOrCreateTagCategory("Mood");
const warm_up = try ex.getOrCreateTag(category, "Warm-up");
const vocal = try ex.getOrCreateTag(category, "Vocal");
try ex.addTagsToTrack(track.id, &.{ warm_up, vocal });
```

`tags` reads the tree back — every category with its tags, unsaved ones included — and `trackTagIds` lists the tags a track carries. `getOrCreateTagCategory` returns the existing category when one already carries the name, so it is safe to call on a reopened export. `getOrCreateTag(category, "Warm-up")` does the same for a single tag and returns its id, so a tag tree can be built before any track carries it. `addTagsToTrack` then puts tags on a track by id, and is idempotent too: adding a tag a track already carries changes nothing. It adds none of its tags when one id is not a tag (`UnknownTag`, or `NotATag` for a category's id). A tag or category cannot have an empty name: the `getOrCreate` calls and `renameTag` fail with `EmptyName`.

```zig
var tree = try ex.tags();
defer tree.deinit();
for (tree.categories) |c| {
    std.debug.print("{s}: {d} tags\n", .{ c.name, c.tags.len });
}
const tag_ids = try ex.trackTagIds(alloc, track.id);
defer alloc.free(tag_ids);
```

`renameTag` renames a tag, keeping its id and the tracks that carry it; a tag cannot take a name already used in its category (`DuplicateName`). `removeTagsFromTrack` takes tags off a track again, by the ids `trackTagIds` returns; the tags themselves stay in the tree, and an id the track does not carry is skipped (an unknown track is `UnknownTrack`). `moveTag` reorders a tag within its category. `moveTagToCategory` moves a tag under another category at a given position, keeping its id and its tracks; the destination cannot already have a tag of that name (`DuplicateName`). `removeTag` removes a tag from the tree and from every track.

Categories have their own id type, `TagCategoryId`, and their own three methods: `renameTagCategory`, `moveTagCategory` (among the categories) and `removeTagCategory` (with all of its tags). Tags and categories share one id space on disk, so an id built with `fromInt` can name the other kind; the tag methods then fail with `NotATag` and the category ones with `NotATagCategory`.

Reading tags never makes `save` write `exportExt.pdb`.

When the export carries a OneLibrary db (explained in the next section), tags that exist only in its `myTag` tree get the same recovery as tags recovered from `exportExt.pdb`. That covers an export with no `exportExt.pdb` at all, and one whose `exportExt.pdb` is missing tags the OneLibrary db already has. If a tag exists only in the `myTag` tree, its category is validated, its name is deduped, and it gets a new id minted clear of the tree (a minted id is allocated fresh, past every id the tree already uses). The next `save` also writes these tags into the tag database under their own ids, keeping both stores in the shape Rekordbox writes.

## Play history

Players record what was played: `export.pdb` keeps one history playlist per session (a `HISTORY 001`-style row, recorded every time a player mounts the device), and newer exports keep the same sessions in the OneLibrary db's `history` tables. The history methods read and write both, like the track and playlist ones do — an export carrying both stores keeps them in step, and an OL-only export (no `export.pdb`) works through the OL db outright.

```zig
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
```

`trackById` turns each returned id into a track record, the same shape `trackByPath` returns; `playlistTrackIds` ids resolve the same way.

`renameHistorySession` renames a session, keeping its id and entries. `removeHistorySession` removes a session with its entries; the tracks stay in the export.

`addTrackToHistory` validates both keys (`UnknownHistorySession` or `UnknownTrack` for one the export does not carry) and does not deduplicate: recording the same track twice stacks two entries, like a real play log.

## OneLibrary

Newer exports carry a second database next to `export.pdb` — `exportLibrary.db`, the OneLibrary store — and every `create`d export builds one. `oneLibrary` hands it back, or null when the export carries none. OneLibrary support is only compiled in with an sqlcipher backend (`-Donelibrary=vendored-sqlcipher` or `=system-sqlcipher`; see the README).

Reading the db writes nothing, so a write-protected device reads like any other. The one exception is a db left with a non-empty `exportLibrary.db-wal` beside it by an interrupted writer: its first read recovers that WAL into the db, which needs write access.

A SQLite failure surfaces as `error.Sqlite` from whichever call hit it, a read or `save`. `ex.lastSqliteError()` returns SQLite's own message for the most recent one ("unable to open database file", "file is not a database", "attempt to write a readonly database"), or null when there is none; read it right after the failed call.

```zig
var ex = try rekordlib.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
defer ex.deinit();

const lib = (try ex.oneLibrary()) orelse return;

// The join to the pdb side is by device file path: content.path holds
// the same values as the pdb Track rows' file_path.
const content = lib.contentByPath("/Contents/Some artist/01 Some track.mp3") orelse return;

std.debug.print("played {d} times\n", .{content.djPlayCount orelse 0});
```

There's also a `tracks()` iterator, which already joins these content rows into its views. Whenever the path join hits, the views carry the OL-only columns too: `subtitle`, kuvo flags, and update counts. `oneLibrary` is for what no view or method carries: the store's other tables (cue and hot cue bank rows) and raw columns (per-role artist ids, the stored `djPlayCount`, master fields). Play histories have their own high-level API (the previous section); the raw `history`/`history_content` rows are what it reads and writes underneath. Dimension rows are reachable through `lib.byId(rekordlib.onelibrary.Artist, id)`.

You don't need to know this in order to use the library's high-level API, but the OL db consolidates some data that the pdb side splits across files. There, tags live in a separate `exportExt.pdb`, and cues only in the ANLZ files; the OL db carries both in a single file, containing the tag tree in its `myTag` table, and cues (per-track points and loops, plus hot cue banks) in its `cue` tables. For tags, the calls in the previous section already keep the `myTag` tree in step, so the raw table is all `oneLibrary` adds. For cues, this library currently writes ANLZ only and skips the OL cue tables. Whether a real player prefers the OL cue rows over the ANLZ ones when both exist is unverified.

An export with no `export.pdb` at all (an OL-only export) works too. Every track or playlist method resolves the database it goes through: `export.pdb` when present, else the OL store (in `-Donelibrary` builds). So `tracks()` iterates `content` rows, and the mutating calls land on them. A root carrying neither database fails with `DatabaseNotFound`. So does an OL-only export in a `-Donelibrary=off` build, which cannot read the OL db. A view's `in_one_library` field says whether an OL row backs it: always on an OL-only export, otherwise when one joins by path.

## Settings

An export also carries the player's preference files — the four `*SETTING.DAT` under `PIONEER`. `settings` parses them into typed payloads. A missing or unparseable file leaves its field null (old exports genuinely lack some of them):

```zig
var ex = try rekordlib.DeviceExport.open(alloc, io, std.Io.Dir.cwd(), root);
defer ex.deinit();

const settings = try ex.settings();

if (settings.my_setting) |s| {
    std.debug.print("quantize {s}, jog mode {s}\n", .{
        @tagName(s.quantize),
        @tagName(s.jog_mode),
    });
}
```

Every preference is a typed enum (`Quantize`, `JogMode`, `Language`, `LcdBrightness`, ...). Writes go through `updateSettings`, the write side of `settings`; it takes the same patch shape as `updateTrack`. A null field leaves that file untouched. A patch names only the values that change, and each one is merged onto the file's current value: a previous patch if there is one, else the disk copy, else the Rekordbox default. Brand/software/version strings and the checksum are the library's. The write lands at `save`.

```zig
try ex.updateSettings(.{ .my_setting = .{ .jog_mode = .cdj } });
```

`wholeSetting(payload)` covers the load-modify-write form — every field set, from a payload you built or edited yourself. A `create`d export writes the four defaults at `save()`.

## Low level access to inner formats

You can also access and manipulate the inner files of an export directly, through lower level APIs. For instance, you can read the `export.pdb` file directly:

```zig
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
```

The same goes for the per-track analysis files, whose location derives from the audio path (players recompute it from the path hash, not from the database):

```zig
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
```

`Anlz` is one file. `parseAnalysis` reads a track's siblings together into the `Analysis` that `addTrack` and `trackAnalysis` use, and `serializeAnalysis` turns one back into file images:

```zig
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
```

The other snippets above only read, but the same tools can be used to write: parse, edit the rows, serialize, then land the image with `rekordlib.device_export.writeFileAtomic`, so a crash cannot leave a half-written database.
