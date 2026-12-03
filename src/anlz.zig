// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

//! Parser and writer for Rekordbox analysis files, which are found inside
//! nested subdirectories of the `PIONEER/USBANLZ` directory of a device
//! export and can have the extensions `.DAT`, `.EXT`, or `.2EX`. They are
//! also used for local Rekordbox databases. The files contain track data
//! that is not part of the [pdb](#rekordlib.pdb) file, such as beatgrids,
//! cue points, waveforms, and song structure information.
//!
//! The file starts with a `PMAI` header followed by a sequence of sections,
//! each prefixed with a fourcc tag and size fields. With each hardware
//! generation new section types were added; to avoid issues with older
//! players, the newer sections are only written to copies of the file with
//! a different extension (`.EXT`, then `.2EX`).
//!
//! Initially ported from rekordcrate's `src/anlz.rs`
//!
//! - <https://djl-analysis.deepsymmetry.org/rekordbox-export-analysis/anlz.html>

const std = @import("std");
const beatgrid = @import("beatgrid.zig");
const bin = @import("bin.zig");
const util = @import("util.zig");
const xor = @import("xor.zig");

/// Error of the parsers ([Anlz.parse](#rekordlib.anlz.Anlz.parse),
/// [parseAnalysis](#rekordlib.anlz.parseAnalysis)): the input ends inside
/// a section (`UnexpectedEof`), a section's sizes contradict each other
/// (`InvalidFormat`), a field holds a value its section cannot carry
/// (`UnexpectedValue`), or an allocation failed.
pub const ParseError = error{ UnexpectedEof, OutOfMemory, InvalidFormat, UnexpectedValue };

/// Error of the serializers
/// ([Anlz.serialize](#rekordlib.anlz.Anlz.serialize),
/// [serializeFile](#rekordlib.anlz.serializeFile)): an allocation failed,
/// or a count or size does not fit its wire field (`Overflow`).
pub const WriteError = bin.WriteError || error{Overflow};

/// Narrows `n` to `T`, failing with `Overflow` instead of truncating.
fn narrow(comptime T: type, n: usize) WriteError!T {
    return std.math.cast(T, n) orelse error.Overflow;
}

/// Packs a four character code into a big-endian u32 tag.
pub fn fourcc(comptime tag: *const [4]u8) u32 {
    return (@as(u32, tag[0]) << 24) | (@as(u32, tag[1]) << 16) | (@as(u32, tag[2]) << 8) | tag[3];
}

/// The kind of a section, identified by its fourcc tag. Unknown tags are
/// kept and roundtrip verbatim through the [Unknown](#rekordlib.anlz.Unknown)
/// content.
pub const Kind = enum(u32) {
    /// File header that contains all other sections.
    file = fourcc("PMAI"),
    /// All beats found in the track.
    beat_grid = fourcc("PQTZ"),
    /// Memory points/loops or hot cues/loops of the track. Since the Nexus 2
    /// series there also is the `extended_cue_list` section, which can carry
    /// additional information.
    cue_list = fourcc("PCOB"),
    /// Extended version of the cue list (since the Nexus 2 series).
    extended_cue_list = fourcc("PCO2"),
    /// Extended version of the beat grid, in `.EXT` files. Carries no
    /// payload type: it parses as [Unknown](#rekordlib.anlz.Unknown).
    extended_beat_grid = fourcc("PQT2"),
    /// Single cue entry inside an extended cue list.
    extended_cue = fourcc("PCP2"),
    /// Single cue entry inside a cue list.
    cue = fourcc("PCPT"),
    /// File path of the audio file.
    path = fourcc("PPTH"),
    /// Seek information for variable bitrate files.
    vbr = fourcc("PVBR"),
    /// Fixed-width monochrome preview of the track waveform.
    waveform_preview = fourcc("PWAV"),
    /// Smaller version of the waveform preview (for the CDJ-900).
    tiny_waveform_preview = fourcc("PWV2"),
    /// Variable-width large monochrome version of the track waveform, in
    /// `.EXT` files.
    waveform_detail = fourcc("PWV3"),
    /// Fixed-width colored preview of the track waveform, in `.EXT` files.
    waveform_color_preview = fourcc("PWV4"),
    /// Variable-width large colored version of the track waveform, in `.EXT`
    /// files.
    waveform_color_detail = fourcc("PWV5"),
    /// Fixed-width 3-band preview of the track waveform, in `.2EX` files.
    waveform_3band_preview = fourcc("PWV6"),
    /// Variable-width large 3-band version of the track waveform, in `.2EX`
    /// files.
    waveform_3band_detail = fourcc("PWV7"),
    /// Auto-gain scales of the 3-band waveform sections, in `.2EX` files.
    waveform_3band_scales = fourcc("PWVC"),
    /// Describes the structure of a song (Intro, Chorus, Verse, ...), in
    /// `.EXT` files.
    song_structure = fourcc("PSSI"),
    _,
};

/// Header of a section: type and size information. Validated on parse and
/// derived on write, so a modified file re-serializes with consistent
/// headers. The size accessors may only be used after validation
/// (`size >= 12`, `total_size >= size`).
pub const Header = struct {
    /// Kind of content in this section.
    kind: Kind = .file,
    /// Length of the header, including `kind`, `size`, and `total_size`.
    size: u32 = 0,
    /// Length of the whole section, including the header.
    total_size: u32 = 0,

    /// Bytes between the fixed 12-byte header prefix and the start of the
    /// content: the length of the per-section header preamble.
    pub fn remainingSize(h: Header) u32 {
        return h.size - 12;
    }

    /// Bytes of payload that follow the header.
    pub fn contentSize(h: Header) u32 {
        return h.total_size - h.size;
    }
};

/// A single beat inside the beat grid.
pub const Beat = struct {
    /// Beat number inside the bar (1-4).
    beat_number: u16 = 0,
    /// Current tempo in centi-BPM (= 1/100 BPM).
    tempo: u16 = 0,
    /// Time in milliseconds after which this beat would occur (at normal
    /// playback speed). The write side works in samples:
    /// [BeatMarker](#rekordlib.anlz.BeatMarker).`sample_offset`, converted
    /// by `samplesToMs`.
    time: u32 = 0,
};

/// All beats in the track.
pub const BeatGrid = struct {
    /// Unknown field, zero in all known files (stored verbatim).
    unknown1: u32 = 0,
    /// Unknown field, `0x00080000` in all known files (stored verbatim).
    unknown2: u32 = 0x0008_0000,
    /// Beats of this beatgrid. The `len_beats` count is recomputed from this
    /// slice on write.
    beats: []Beat = &.{},

    const kind: Kind = .beat_grid;
    const header_size: u32 = 24;

    fn parse(c: *bin.Cursor, alloc: std.mem.Allocator, header: Header) ParseError!BeatGrid {
        if (header.size != header_size) return error.UnexpectedValue;
        const unknown1 = try c.takeInt(u32, .big);
        const unknown2 = try c.takeInt(u32, .big);
        const len_beats = try c.takeInt(u32, .big);
        if (@as(u64, len_beats) * bin.serializedLen(Beat) != header.contentSize()) return error.InvalidFormat;
        const beats = try bin.takeStructSlice(alloc, c, Beat, .big, len_beats);
        return .{ .unknown1 = unknown1, .unknown2 = unknown2, .beats = beats };
    }

    fn contentLen(bg: *const BeatGrid) usize {
        return bin.serializedLen(Beat) * bg.beats.len;
    }

    fn writeTo(bg: *const BeatGrid, e: *bin.Emitter) WriteError!void {
        try e.putInt(u32, bg.unknown1, .big);
        try e.putInt(u32, bg.unknown2, .big);
        try e.putInt(u32, try narrow(u32, bg.beats.len), .big);
        for (bg.beats) |*beat| try bin.putStruct(e, beat, .big);
    }
};

/// The extended beat grid (`PQT2`), in `.EXT`: the sub-millisecond half of
/// the [BeatGrid](#rekordlib.anlz.BeatGrid) of the same track. Rekordbox
/// places a beat on a sample and writes its time as whole milliseconds
/// into `PQTZ` and the microseconds past them here, one entry per beat.
/// The header repeats the first and the last beat and carries a checksum
/// of the whole `PQTZ` grid. A track without beats has no such section.
pub const ExtendedBeatGrid = struct {
    /// Unknown field, zero in all known files (stored verbatim).
    unknown1: u32 = 0,
    /// Unknown field, `0x01000002` in all known files (stored verbatim).
    unknown2: u32 = 0x0100_0002,
    /// Unknown field, zero in all known files (stored verbatim).
    unknown3: u32 = 0,
    /// The first beat of the `PQTZ` grid.
    first: Beat = .{},
    /// The last beat of the `PQTZ` grid.
    last: Beat = .{},
    /// Sum over the `PQTZ` grid of each beat's `beat_number`, `tempo` and
    /// `time`, wrapping; [beatChecksum](#rekordlib.anlz.beatChecksum)
    /// computes it.
    checksum: u32 = 0,
    /// Unknown field, zero in all known files (stored verbatim).
    unknown4: u32 = 0,
    /// Unknown field, zero in all known files (stored verbatim).
    unknown5: u32 = 0,
    /// Microseconds of each beat past its `PQTZ` millisecond: 0-999,
    /// except that Rekordbox adds two remainders without carrying on a
    /// last beat its BPM-range fix appends, which can then hold up to
    /// 1998. The `len_beats` count is recomputed from this slice on write.
    micros: []u16 = &.{},

    const kind: Kind = .extended_beat_grid;
    const header_size: u32 = 56;

    /// Whether a `PQT2` section has the layout above; one that does not
    /// is kept verbatim as [Unknown](#rekordlib.anlz.Unknown).
    pub fn isCanonical(header: Header, region: []const u8) bool {
        if (header.size != header_size or region.len < header_size - 12) return false;
        const len_beats = std.mem.readInt(u32, region[28..32], .big);
        return @as(u64, len_beats) * 2 == header.contentSize();
    }

    fn parse(c: *bin.Cursor, alloc: std.mem.Allocator, header: Header) ParseError!ExtendedBeatGrid {
        if (header.size != header_size) return error.UnexpectedValue;
        var grid: ExtendedBeatGrid = .{};
        grid.unknown1 = try c.takeInt(u32, .big);
        grid.unknown2 = try c.takeInt(u32, .big);
        grid.unknown3 = try c.takeInt(u32, .big);
        grid.first = try bin.takeStruct(c, Beat, .big);
        grid.last = try bin.takeStruct(c, Beat, .big);
        const len_beats = try c.takeInt(u32, .big);
        grid.checksum = try c.takeInt(u32, .big);
        grid.unknown4 = try c.takeInt(u32, .big);
        grid.unknown5 = try c.takeInt(u32, .big);
        if (@as(u64, len_beats) * 2 != header.contentSize()) return error.InvalidFormat;
        const micros = try alloc.alloc(u16, len_beats);
        for (micros) |*m| m.* = try c.takeInt(u16, .big);
        grid.micros = micros;
        return grid;
    }

    fn contentLen(grid: *const ExtendedBeatGrid) usize {
        return 2 * grid.micros.len;
    }

    fn writeTo(grid: *const ExtendedBeatGrid, e: *bin.Emitter) WriteError!void {
        try e.putInt(u32, grid.unknown1, .big);
        try e.putInt(u32, grid.unknown2, .big);
        try e.putInt(u32, grid.unknown3, .big);
        try bin.putStruct(e, &grid.first, .big);
        try bin.putStruct(e, &grid.last, .big);
        try e.putInt(u32, try narrow(u32, grid.micros.len), .big);
        try e.putInt(u32, grid.checksum, .big);
        try e.putInt(u32, grid.unknown4, .big);
        try e.putInt(u32, grid.unknown5, .big);
        for (grid.micros) |m| try e.putInt(u16, m, .big);
    }
};

/// The checksum an [ExtendedBeatGrid](#rekordlib.anlz.ExtendedBeatGrid)
/// carries for the `PQTZ` grid `beats`.
pub fn beatChecksum(beats: []const Beat) u32 {
    var sum: u32 = 0;
    for (beats) |beat| sum +%= @as(u32, beat.beat_number) +% beat.tempo +% beat.time;
    return sum;
}

/// The types of entries found in a cue list section.
pub const CueListType = enum(u32) {
    /// Memory cues or loops.
    memory_cues = 0,
    /// Hot cues or loops.
    hot_cues = 1,
    _,
};

/// Indicates if a cue is a point or a loop.
pub const CueType = enum(u8) {
    /// Cue is a single point.
    point = 1,
    /// Cue is a loop.
    loop = 2,
    _,
};

/// A memory or hot cue (or loop), a single entry of a cue list. Preceded on
/// the wire by a nested 12-byte entry header (tag `PCPT`, total entry
/// length [wire_len](#rekordlib.anlz.Cue.wire_len)).
pub const Cue = struct {
    /// Hot cue number (0 = not a hot cue, 1 = A, 2 = B, ...).
    hot_cue: u32 = 0,
    /// Loop status: `4` if this cue is an active loop, `0` otherwise.
    status: u32 = 0,
    /// Unknown field, `0x00010000` in all known files (stored verbatim).
    unknown1: u32 = 0x0001_0000,
    /// Somehow used for sorting cues (`0xFFFF` for the first cue).
    order_first: u16 = 0xFFFF,
    /// Somehow used for sorting cues (`0xFFFF` for the last cue).
    order_last: u16 = 0xFFFF,
    /// Type of this cue (`loop` if this cue is a loop).
    cue_type: CueType = .point,
    /// Unknown field, zero in all known files (stored verbatim).
    unknown2: u8 = 0,
    /// Unknown field, `0x03E8` (= decimal 1000) in all known files (stored
    /// verbatim).
    unknown3: u16 = 0x03E8,
    /// Time in milliseconds after which this cue would occur (at normal
    /// playback speed).
    time: u32 = 0,
    /// Time in milliseconds at which the loop jumps back to `time` (at
    /// normal playback speed).
    loop_time: u32 = 0xFFFF_FFFF,
    unknown4: u32 = 0,
    unknown5: u32 = 0,
    unknown6: u32 = 0,
    unknown7: u32 = 0,

    /// Length of a serialized entry, its nested header included.
    pub const wire_len = 12 + bin.serializedLen(Cue);

    /// Parses one entry. `header_size` learns the nested header's `size`
    /// style from the first entry; later entries must share it.
    pub fn parse(c: *bin.Cursor, header_size: *?u32) ParseError!Cue {
        const header = try bin.takeStruct(c, Header, .big);
        if (header.kind != .cue or header.total_size != wire_len) return error.UnexpectedValue;
        if (header.size != 16 and header.size != 28) return error.UnexpectedValue;
        if (header_size.*) |size| {
            if (size != header.size) return error.UnexpectedValue;
        } else {
            header_size.* = header.size;
        }
        return bin.takeStruct(c, Cue, .big);
    }

    fn writeTo(cue: *const Cue, e: *bin.Emitter, header_size: u32) WriteError!void {
        try bin.putStruct(e, Header{ .kind = .cue, .size = header_size, .total_size = wire_len }, .big);
        try bin.putStruct(e, cue, .big);
    }
};

/// Entry count that a [CueList](#rekordlib.anlz.CueList)'s `memory_count`
/// field must hold: the number of cues in a non-empty memory cue list, the
/// `0xFFFFFFFF` sentinel in hot cue lists and empty lists.
fn derivedMemoryCount(list_type: CueListType, len_cues: usize) usize {
    return if (list_type == .memory_cues and len_cues > 0) len_cues else 0xFFFF_FFFF;
}

/// List of cue points or loops (either hot cues or memory cues).
pub const CueList = struct {
    /// The types of cues (memory or hot) that this list contains.
    list_type: CueListType = .memory_cues,
    /// Unknown field, zero in all known files (stored verbatim).
    unknown: u16 = 0,
    /// Entry count of a non-empty memory cue list; the `0xFFFFFFFF`
    /// sentinel in hot cue lists and empty lists. Validated on parse and
    /// derived on write, so the count stays consistent when `cues` is
    /// edited.
    memory_count: u32 = 0xFFFF_FFFF,
    /// Cues of this list. The `len_cues` count is recomputed from this slice
    /// on write.
    cues: []Cue = &.{},
    /// The `size` recorded in the nested `PCPT` entry headers: `16` in older
    /// files, `28` in files written by newer Rekordbox versions (the entry
    /// body is identical either way). A virtual field, not present in the
    /// file outside the entries; stored verbatim so files roundtrip
    /// byte-identical.
    entry_header_size: u32 = 16,

    const kind: Kind = .cue_list;
    const header_size: u32 = 24;

    fn parse(c: *bin.Cursor, alloc: std.mem.Allocator, header: Header) ParseError!CueList {
        if (header.size != header_size) return error.UnexpectedValue;
        const list_type: CueListType = @fromBackingInt(@intCast(try c.takeInt(u32, .big)));
        const unknown = try c.takeInt(u16, .big);
        const len_cues = try c.takeInt(u16, .big);
        const memory_count = try c.takeInt(u32, .big);
        if (memory_count != derivedMemoryCount(list_type, len_cues)) return error.UnexpectedValue;
        if (@as(u64, len_cues) * Cue.wire_len > c.remaining()) return error.UnexpectedEof;
        const cues = try alloc.alloc(Cue, len_cues);
        var entry_header_size: ?u32 = null;
        for (cues) |*cue| cue.* = try Cue.parse(c, &entry_header_size);
        return .{
            .list_type = list_type,
            .unknown = unknown,
            .memory_count = memory_count,
            .cues = cues,
            .entry_header_size = entry_header_size orelse 16,
        };
    }

    fn contentLen(cl: *const CueList) usize {
        return Cue.wire_len * cl.cues.len;
    }

    fn writeTo(cl: *const CueList, e: *bin.Emitter) WriteError!void {
        try e.putInt(u32, @backingInt(cl.list_type), .big);
        try e.putInt(u16, cl.unknown, .big);
        try e.putInt(u16, try narrow(u16, cl.cues.len), .big);
        try e.putInt(u32, try narrow(u32, derivedMemoryCount(cl.list_type, cl.cues.len)), .big);
        for (cl.cues) |*cue| try cue.writeTo(e, cl.entry_header_size);
    }
};

/// A length-prefixed wide (UTF-16BE) string: a big-endian `u32` byte
/// count (NUL terminator included, zero when empty) followed by that many
/// bytes of UTF-16BE text.
///
/// Diverging from rekordcrate, the payload is stored as raw bytes (NUL
/// included) so roundtrips are byte-identical even for unusual data; use
/// [utf8](#rekordlib.anlz.LenPrefixedWideString.utf8) and
/// [fromUtf8](#rekordlib.anlz.LenPrefixedWideString.fromUtf8) to convert.
pub const LenPrefixedWideString = struct {
    /// Raw payload bytes, exactly as found on disk.
    raw: []const u8 = &.{},

    /// Number of payload bytes this string occupies beyond its length
    /// prefix (zero when empty).
    pub fn byteLen(s: *const LenPrefixedWideString) u32 {
        return @intCast(s.raw.len);
    }

    /// Decodes the payload (minus trailing NULs) into UTF-8.
    pub fn utf8(s: *const LenPrefixedWideString, alloc: std.mem.Allocator) ![]u8 {
        if (s.raw.len % 2 != 0) return error.UnexpectedValue;
        const units = try alloc.alloc(u16, s.raw.len / 2);
        defer alloc.free(units);
        for (units, 0..) |*unit, i| {
            unit.* = (@as(u16, s.raw[2 * i]) << 8) | s.raw[2 * i + 1];
        }
        var end = units.len;
        while (end > 0 and units[end - 1] == 0) end -= 1;
        return std.unicode.utf16LeToUtf8Alloc(alloc, units[0..end]);
    }

    /// Encodes `text` as UTF-16BE with a trailing NUL, the inverse of
    /// [utf8](#rekordlib.anlz.LenPrefixedWideString.utf8).
    pub fn fromUtf8(alloc: std.mem.Allocator, text: []const u8) !LenPrefixedWideString {
        const units = try std.unicode.utf8ToUtf16LeAlloc(alloc, text);
        defer alloc.free(units);
        const raw = try alloc.alloc(u8, (units.len + 1) * 2);
        for (units, 0..) |unit, i| {
            raw[2 * i] = @intCast(unit >> 8);
            raw[2 * i + 1] = @intCast(unit & 0xFF);
        }
        raw[raw.len - 2] = 0;
        raw[raw.len - 1] = 0;
        return .{ .raw = raw };
    }

    /// Custom codec hook for [takeStruct](#rekordlib.bin.takeStruct)/
    /// [putStruct](#rekordlib.bin.putStruct).
    pub fn decode(c: *bin.Cursor) bin.ReadError!LenPrefixedWideString {
        const len = try c.takeInt(u32, .big);
        if (len == 0) return .{};
        const alloc = c.alloc orelse return bin.ReadError.OutOfMemory;
        return .{ .raw = try alloc.dupe(u8, try c.takeBytes(len)) };
    }

    /// Custom codec hook for [takeStruct](#rekordlib.bin.takeStruct)/
    /// [putStruct](#rekordlib.bin.putStruct).
    pub fn encode(s: LenPrefixedWideString, e: *bin.Emitter) bin.WriteError!void {
        try e.putInt(u32, s.byteLen(), .big);
        try e.putBytes(s.raw);
    }
};

/// A memory or hot cue (or loop), a single entry of an extended cue list.
/// Preceded on the wire by a nested 16-byte entry header (tag `PCP2`),
/// with `total_size` derived on write from the comment and trailing
/// lengths.
pub const ExtendedCue = struct {
    /// Hot cue number (0 = not a hot cue, 1 = A, 2 = B, ...).
    hot_cue: u32 = 0,
    /// Type of this cue (`loop` if this cue is a loop).
    cue_type: CueType = .point,
    /// Unknown field, zero in all known files (stored verbatim).
    unknown1: u8 = 0,
    /// Unknown field, `0x03E8` (= decimal 1000) in all known files (stored
    /// verbatim).
    unknown2: u16 = 0x03E8,
    /// Time in milliseconds after which this cue would occur (at normal
    /// playback speed).
    time: u32 = 0,
    /// Time in milliseconds at which the loop jumps back to `time` (at
    /// normal playback speed).
    loop_time: u32 = 0xFFFF_FFFF,
    /// Color assigned to this cue. Only used by memory cues; hot cues use a
    /// different value (see `hot_cue_color_index`).
    color: util.ColorIndex = .none,
    /// Unknown field, `1` in all known files (stored verbatim).
    unknown3: u8 = 1,
    unknown4: u16 = 0,
    unknown5: u32 = 0,
    /// Loop size numerator (if this is a quantized loop).
    loop_numerator: u16 = 0,
    /// Loop size denominator (if this is a quantized loop).
    loop_denominator: u16 = 0,
    /// Comment assigned to this cue.
    comment: LenPrefixedWideString = .{},
    /// Rekordbox hotcue color index:
    ///
    /// | Value  | Color                       |
    /// | ------ | --------------------------- |
    /// | `0x00` | None (Green on older CDJs). |
    /// | `0x01` | `#305aff`                   |
    /// | `0x02` | `#5073ff`                   |
    /// | `0x03` | `#508cff`                   |
    /// | `0x04` | `#50a0ff`                   |
    /// | `0x05` | `#50b4ff`                   |
    /// | `0x06` | `#50b0f2`                   |
    /// | `0x07` | `#50aee8`                   |
    /// | `0x08` | `#45acdb`                   |
    /// | `0x09` | `#00e0ff`                   |
    /// | `0x0a` | `#19daf0`                   |
    /// | `0x0b` | `#32d2e6`                   |
    /// | `0x0c` | `#21b4b9`                   |
    /// | `0x0d` | `#20aaa0`                   |
    /// | `0x0e` | `#1fa392`                   |
    /// | `0x0f` | `#19a08c`                   |
    /// | `0x10` | `#14a584`                   |
    /// | `0x11` | `#14aa7d`                   |
    /// | `0x12` | `#10b176`                   |
    /// | `0x13` | `#30d26e`                   |
    /// | `0x14` | `#37de5a`                   |
    /// | `0x15` | `#3ceb50`                   |
    /// | `0x16` | `#28e214`                   |
    /// | `0x17` | `#7dc13d`                   |
    /// | `0x18` | `#8cc832`                   |
    /// | `0x19` | `#9bd723`                   |
    /// | `0x1a` | `#a5e116`                   |
    /// | `0x1b` | `#a5dc0a`                   |
    /// | `0x1c` | `#aad208`                   |
    /// | `0x1d` | `#b4c805`                   |
    /// | `0x1e` | `#b4be04`                   |
    /// | `0x1f` | `#bab404`                   |
    /// | `0x20` | `#c3af04`                   |
    /// | `0x21` | `#e1aa00`                   |
    /// | `0x22` | `#ffa000`                   |
    /// | `0x23` | `#ff9600`                   |
    /// | `0x24` | `#ff8c00`                   |
    /// | `0x25` | `#ff7500`                   |
    /// | `0x26` | `#e0641b`                   |
    /// | `0x27` | `#e0461e`                   |
    /// | `0x28` | `#e0301e`                   |
    /// | `0x29` | `#e02823`                   |
    /// | `0x2a` | `#e62828`                   |
    /// | `0x2b` | `#ff376f`                   |
    /// | `0x2c` | `#ff2d6f`                   |
    /// | `0x2d` | `#ff127b`                   |
    /// | `0x2e` | `#f51e8c`                   |
    /// | `0x2f` | `#eb2da0`                   |
    /// | `0x30` | `#e637b4`                   |
    /// | `0x31` | `#de44cf`                   |
    /// | `0x32` | `#de448d`                   |
    /// | `0x33` | `#e630b4`                   |
    /// | `0x34` | `#e619dc`                   |
    /// | `0x35` | `#e600ff`                   |
    /// | `0x36` | `#dc00ff`                   |
    /// | `0x37` | `#cc00ff`                   |
    /// | `0x38` | `#b432ff`                   |
    /// | `0x39` | `#b93cff`                   |
    /// | `0x3a` | `#c542ff`                   |
    /// | `0x3b` | `#aa5aff`                   |
    /// | `0x3c` | `#aa72ff`                   |
    /// | `0x3d` | `#8272ff`                   |
    /// | `0x3e` | `#6473ff`                   |
    hot_cue_color_index: u8 = 0,
    /// Rekordbox hotcue color RGB value. Similar but not identical to the
    /// color Rekordbox displays, possibly used to illuminate the RGB LEDs
    /// of a player that has loaded the cue. `(0, 0, 0)` if no color is
    /// associated with this hot cue.
    hot_cue_color_rgb: [3]u8 = .{ 0, 0, 0 },
    unknown6: u32 = 0,
    /// Unknown field, `0x00C17000` in all known files (stored verbatim).
    unknown7: u32 = 0x00C1_7000,
    unknown8: u32 = 0,
    unknown9: u32 = 0,
    unknown10: u32 = 0,
    /// Trailing unknown bytes after `unknown10` to the end of the entry:
    /// `total_size - 68 - comment byteLen` bytes.
    trailing: []const u8 = &.{},

    /// Fixed size of a serialized entry: the 12-byte nested `PCP2` header
    /// plus 56 bytes of fields, the comment's 4-byte length prefix included
    /// (its payload and the trailing bytes are variable).
    const fixed_wire_len = 68;

    /// Length of a serialized entry, its nested header, comment payload,
    /// and trailing bytes included.
    fn wireLen(cue: *const ExtendedCue) usize {
        return fixed_wire_len + cue.comment.raw.len + cue.trailing.len;
    }

    pub fn parse(c: *bin.Cursor, alloc: std.mem.Allocator) ParseError!ExtendedCue {
        const header = try bin.takeStruct(c, Header, .big);
        if (header.kind != .extended_cue or header.size != 16) return error.UnexpectedValue;
        var cue = try bin.takeStruct(c, ExtendedCue, .big);
        const fixed_len: usize = fixed_wire_len + cue.comment.raw.len;
        if (header.total_size < fixed_len) return error.InvalidFormat;
        cue.trailing = try alloc.dupe(u8, try c.takeBytes(@as(usize, header.total_size) - fixed_len));
        return cue;
    }

    pub fn writeTo(cue: *const ExtendedCue, e: *bin.Emitter) WriteError!void {
        try bin.putStruct(e, Header{
            .kind = .extended_cue,
            .size = 16,
            .total_size = try narrow(u32, cue.wireLen()),
        }, .big);
        try bin.putStruct(e, cue, .big);
        try e.putBytes(cue.trailing);
    }
};

/// List of cue points or loops (either hot cues or memory cues, extended
/// version). Variation of the cue list that adds support for more metadata
/// such as comments and colors; introduced with the Nexus 2 series players.
pub const ExtendedCueList = struct {
    /// The types of cues (memory or hot) that this list contains.
    list_type: CueListType = .memory_cues,
    /// Unknown field, zero in all known files.
    unknown: u16 = 0,
    /// Cues of this list. The `len_cues` count is recomputed from this slice
    /// on write.
    cues: []ExtendedCue = &.{},

    const kind: Kind = .extended_cue_list;
    const header_size: u32 = 20;

    /// Fields that must hold their default value in all known files;
    /// other values are rejected on parse (see
    /// [validateConstantFields](#rekordlib.bin.validateConstantFields)).
    pub const constant_fields = .{.unknown};

    fn parse(c: *bin.Cursor, alloc: std.mem.Allocator, header: Header) ParseError!ExtendedCueList {
        if (header.size != header_size) return error.UnexpectedValue;
        const list_type: CueListType = @fromBackingInt(@intCast(try c.takeInt(u32, .big)));
        const len_cues = try c.takeInt(u16, .big);
        const unknown = try c.takeInt(u16, .big);
        try bin.validateConstantFields(ExtendedCueList, .{ .list_type = list_type, .unknown = unknown });
        // Entries are at least `fixed_wire_len` bytes each; their comment
        // payload and trailing bytes add more.
        if (@as(u64, len_cues) * ExtendedCue.fixed_wire_len > c.remaining()) return error.UnexpectedEof;
        const cues = try alloc.alloc(ExtendedCue, len_cues);
        for (cues) |*cue| cue.* = try ExtendedCue.parse(c, alloc);
        return .{ .list_type = list_type, .unknown = unknown, .cues = cues };
    }

    fn contentLen(cl: *const ExtendedCueList) usize {
        var len: usize = 0;
        for (cl.cues) |*cue| len += cue.wireLen();
        return len;
    }

    fn writeTo(cl: *const ExtendedCueList, e: *bin.Emitter) WriteError!void {
        try e.putInt(u32, @backingInt(cl.list_type), .big);
        try e.putInt(u16, try narrow(u16, cl.cues.len), .big);
        try e.putInt(u16, cl.unknown, .big);
        for (cl.cues) |*cue| try cue.writeTo(e);
    }
};

/// Path of the audio file that this analysis belongs to.
pub const Path = struct {
    /// Path of the audio file. The length prefix in the section preamble
    /// must equal the section's [contentSize](#rekordlib.anlz.Header.contentSize).
    path: LenPrefixedWideString = .{},

    const kind: Kind = .path;
    const header_size: u32 = 16;

    fn parse(c: *bin.Cursor, alloc: std.mem.Allocator, header: Header) ParseError!Path {
        _ = alloc;
        if (header.size != header_size) return error.UnexpectedValue;
        const p = try bin.takeStruct(c, Path, .big);
        if (p.path.raw.len != header.contentSize()) return error.InvalidFormat;
        return p;
    }

    fn contentLen(p: *const Path) usize {
        return p.path.byteLen();
    }

    fn writeTo(p: *const Path, e: *bin.Emitter) WriteError!void {
        try bin.putStruct(e, p, .big);
    }
};

/// Seek information for variable bitrate files.
pub const Vbr = struct {
    unknown1: u32 = 0,
    /// Unknown data blob, the raw section content.
    data: []const u8 = &.{},

    const kind: Kind = .vbr;
    const header_size: u32 = 16;

    fn parse(c: *bin.Cursor, alloc: std.mem.Allocator, header: Header) ParseError!Vbr {
        if (header.size != header_size) return error.UnexpectedValue;
        const unknown1 = try c.takeInt(u32, .big);
        const data = try alloc.dupe(u8, try c.takeBytes(header.contentSize()));
        return .{ .unknown1 = unknown1, .data = data };
    }

    fn contentLen(v: *const Vbr) usize {
        return v.data.len;
    }

    fn writeTo(v: *const Vbr, e: *bin.Emitter) WriteError!void {
        try e.putInt(u32, v.unknown1, .big);
        try e.putBytes(v.data);
    }
};

/// Single column of a `waveform_preview`/`waveform_detail` section.
///
/// The wire byte packs the height into the five least significant bits and
/// the whiteness into the three most significant bits; because Zig packs
/// struct fields starting at the least significant bit, the fields are
/// declared in wire bit order.
pub const WaveformPreviewColumn = packed struct(u8) {
    /// Height of the column; the scale is section-specific (see
    /// [WaveformPreview](#rekordlib.anlz.WaveformPreview) and
    /// [WaveformDetail](#rekordlib.anlz.WaveformDetail)).
    height: u5 = 0,
    /// Section-specific: display brightness in
    /// [WaveformDetail](#rekordlib.anlz.WaveformDetail), spectral class in
    /// [WaveformPreview](#rekordlib.anlz.WaveformPreview).
    whiteness: u3 = 0,
};

/// Single column of a `tiny_waveform_preview` section. The wire byte packs
/// the height into the four least significant bits (see
/// [WaveformPreviewColumn](#rekordlib.anlz.WaveformPreviewColumn) for the
/// field order); the upper four bits are unused.
pub const TinyWaveformPreviewColumn = packed struct(u8) {
    /// Bass-band loudness of the column (see
    /// [TinyWaveformPreview](#rekordlib.anlz.TinyWaveformPreview)).
    height: u4 = 0,
    unused: u4 = 0,
};

/// Single column of a `waveform_color_preview` section: a signed extent
/// pair that draws the column, plus the band energies that color it.
pub const WaveformColorPreviewColumn = struct {
    /// Signed top extent of the column (window maximum of the mono signal).
    mono_max: u8 = 0,
    /// Signed bottom extent of the column (window minimum).
    mono_min: u8 = 0,
    /// Peak energy of the wide low band (≤400 Hz).
    energy_low_wide: u8 = 0,
    /// Sound energy in the low band (≤200 Hz).
    energy_low: u8 = 0,
    /// Sound energy in the mid band (200–2000 Hz).
    energy_mid: u8 = 0,
    /// Sound energy in the high band (≥2 kHz).
    energy_high: u8 = 0,
};

/// Single column of a `waveform_color_detail` section. The wire bytes pack
/// the fields big-endian, starting with `red` in the three most significant
/// bits (see [WaveformPreviewColumn](#rekordlib.anlz.WaveformPreviewColumn)
/// for the field order). Each channel is
/// its band's share of the column's loudest band, so the channels carry
/// color balance rather than absolute level.
pub const WaveformColorDetailColumn = packed struct(u16) {
    unknown: u2 = 0,
    /// Height of the column, on
    /// [WaveformDetail](#rekordlib.anlz.WaveformDetail)'s track-relative
    /// scale.
    height: u5 = 0,
    /// Highs (≥1500 Hz).
    blue: u3 = 0,
    /// Mids (300–3000 Hz).
    green: u3 = 0,
    /// Bass (≤100 Hz).
    red: u3 = 0,
};

/// Single column of a `waveform_3band_preview` or `waveform_3band_detail`
/// section: the low/mid/high band intensities, serialized in field order.
pub const Waveform3BandColumn = struct {
    /// Low band (≤300 Hz) intensity.
    energy_low: u8 = 0,
    /// Mid band (250–1200 Hz) intensity.
    energy_mid: u8 = 0,
    /// High band (3–9 kHz) intensity.
    energy_high: u8 = 0,
};

/// Comptime shape of a waveform section, as consumed by `WaveformSection`.
const WaveformSpec = struct {
    /// Kind of the generated section.
    kind: Kind,
    /// Type of a single waveform column.
    column: type,
    /// Value of the `len_entry_bytes` preamble field, the wire size of one
    /// column. `null` for the two oldest preview sections, whose preamble
    /// carries only the column count (their columns are one byte each).
    entry_bytes: ?u32 = null,
    /// Default value of the trailing unknown preamble field. `null` if the
    /// section has no such field.
    unknown: ?u32 = null,
    /// Whether the unknown preamble field must hold its default value;
    /// other values are rejected on parse. Otherwise the field is stored
    /// verbatim.
    constant_unknown: bool = false,
};

/// Generates one of the waveform section types: the preamble described by
/// `spec`, followed by a run of `spec.column` entries. The waveform kinds
/// differ only in their column type and preamble shape; all parse and write
/// logic is shared here.
///
/// The sections come in three visual styles (monochrome, color, 3-band) at
/// two tiers: a fixed-width whole-track overview, and a scrolling detail
/// stream of 150 columns per second. Scaling differs per tier: the mono
/// overview heights quantize loudness against fixed thresholds, the detail
/// heights are relative to the track's loudest column, and the 3-band
/// sections apply a per-track auto-gain that equalizes the three bands
/// (recorded once per track by
/// [Waveform3BandScales](#rekordlib.anlz.Waveform3BandScales)).
fn WaveformSection(comptime spec: WaveformSpec) type {
    const Column = spec.column;
    if (spec.entry_bytes) |entry_bytes| {
        if (entry_bytes != bin.serializedLen(Column))
            @compileError("WaveformSection: entry_bytes must match the serialized length of column");
    } else if (bin.serializedLen(Column) != 1) {
        @compileError("WaveformSection: sections without entry_bytes need one-byte columns");
    }
    return struct {
        const Self = @This();

        const kind: Kind = spec.kind;
        const header_size: u32 = 12 + 4 + (if (spec.entry_bytes != null) 4 else 0) + (if (spec.unknown != null) 4 else 0);

        /// Unknown preamble field, stored verbatim (for the value found in
        /// known files, see the section alias's initializer, for example
        /// [WaveformDetail](#rekordlib.anlz.WaveformDetail)). Virtual when
        /// the spec has no such field: it stays at its default and is never
        /// serialized.
        unknown: u32 = spec.unknown orelse 0,
        /// Waveform column data; the entry count is recomputed from this
        /// slice on write.
        data: []Column = &.{},

        fn parse(c: *bin.Cursor, alloc: std.mem.Allocator, header: Header) ParseError!Self {
            if (header.size != header_size) return error.UnexpectedValue;
            if (spec.entry_bytes) |entry_bytes| {
                const len_entry_bytes = try c.takeInt(u32, .big);
                if (len_entry_bytes != entry_bytes) return error.UnexpectedValue;
            }
            const len_entries = try c.takeInt(u32, .big);
            const column_bytes: u64 = spec.entry_bytes orelse 1;
            if (column_bytes * len_entries != header.contentSize()) return error.InvalidFormat;
            const unknown: u32 = if (spec.unknown != null) try c.takeInt(u32, .big) else 0;
            if (spec.unknown) |default| {
                if (spec.constant_unknown and unknown != default) return error.UnexpectedValue;
            }
            return .{
                .unknown = unknown,
                .data = try bin.takeStructSlice(alloc, c, Column, .big, len_entries),
            };
        }

        fn contentLen(w: *const Self) usize {
            return bin.serializedLen(Column) * w.data.len;
        }

        fn writeTo(w: *const Self, e: *bin.Emitter) WriteError!void {
            if (spec.entry_bytes) |entry_bytes| try e.putInt(u32, entry_bytes, .big);
            try e.putInt(u32, try narrow(u32, w.data.len), .big);
            if (spec.unknown != null) try e.putInt(u32, w.unknown, .big);
            for (w.data) |*column| try bin.putStruct(e, column, .big);
        }
    };
}

/// Fixed-width monochrome preview of the track waveform: the whole-track
/// loudness strip. `height` is an absolute loudness code: the span's mean
/// level, quantized against fixed thresholds, so quiet tracks render low
/// (never below 2). `whiteness` holds a 6-way spectral class — which of
/// bass/mid/high leads the span (values 6–7 are never written).
pub const WaveformPreview = WaveformSection(.{
    .kind = .waveform_preview,
    .column = WaveformPreviewColumn,
    .unknown = 0x0001_0000,
});

/// Smaller version of the fixed-width monochrome preview of the track
/// waveform (for the CDJ-900): 100 columns of the smoothed bass-band
/// envelope, quantized against its own fixed thresholds; heights floor at
/// 2, and digital silence at 1 (see [Silence](#rekordlib.anlz.Silence)).
pub const TinyWaveformPreview = WaveformSection(.{
    .kind = .tiny_waveform_preview,
    .column = TinyWaveformPreviewColumn,
    .unknown = 0x0001_0000,
});

/// Variable-width large monochrome version of the track waveform (the
/// classic blue scrolling display), in `.EXT` files, at
/// [detail_hz](#rekordlib.anlz.detail_hz) columns per second. `height` is
/// the column's peak power relative to the track's loudest column;
/// `whiteness` is brightness — how much of that peak survives a 150 Hz
/// low-pass, 0 for all-bass columns to 7 for no lows (or silence).
pub const WaveformDetail = WaveformSection(.{
    .kind = .waveform_detail,
    .column = WaveformPreviewColumn,
    .entry_bytes = 1,
    .unknown = 0x0096_0000,
    .constant_unknown = true,
});

/// Fixed-width colored preview of the track waveform (the whole-track RGB
/// strip), in `.EXT` files. Per column, a signed extent pair for drawing
/// plus the low/mid/high energy balance that sets the color.
pub const WaveformColorPreview = WaveformSection(.{
    .kind = .waveform_color_preview,
    .column = WaveformColorPreviewColumn,
    .entry_bytes = 6,
    .unknown = 0,
});

/// Variable-width large colored version of the track waveform (the
/// scrolling RGB display), in `.EXT` files, at
/// [detail_hz](#rekordlib.anlz.detail_hz) columns per second.
/// Red/green/blue carry the bass/mid/high balance (silence renders
/// white), while `height` matches
/// [WaveformDetail](#rekordlib.anlz.WaveformDetail)'s track-relative
/// scale.
pub const WaveformColorDetail = WaveformSection(.{
    .kind = .waveform_color_detail,
    .column = WaveformColorDetailColumn,
    .entry_bytes = 2,
    .unknown = 0x0096_0305,
});

/// Fixed-width 3-band preview of the track waveform (whole-track strip of
/// the 3-band view), in `.2EX` files. Per column, smoothed low/mid/high
/// intensities after a per-track auto-gain that equalizes the three bands
/// (see [Waveform3BandScales](#rekordlib.anlz.Waveform3BandScales)).
pub const Waveform3BandPreview = WaveformSection(.{
    .kind = .waveform_3band_preview,
    .column = Waveform3BandColumn,
    .entry_bytes = 3,
});

/// Variable-width large 3-band version of the track waveform (the scrolling
/// 3-band display), in `.2EX` files, at
/// [detail_hz](#rekordlib.anlz.detail_hz) columns per second. Each band is
/// an attack-decay envelope with its own release time (perceptual curve on
/// the high band), on the auto-gain scales stored ×100 in the
/// [Waveform3BandScales](#rekordlib.anlz.Waveform3BandScales) section.
pub const Waveform3BandDetail = WaveformSection(.{
    .kind = .waveform_3band_detail,
    .column = Waveform3BandColumn,
    .entry_bytes = 3,
    .unknown = 0x0096_0000,
    .constant_unknown = true,
});

/// The per-track auto-gain scales of the 3-band waveforms, in `.2EX`
/// files: one gain per band (low/mid/high), in hundredths — 100 is
/// neutral. The 3-band columns are stored already scaled by these gains.
pub const Waveform3BandScales = struct {
    /// Unknown field; zero in every known file, and any other value is
    /// rejected on parse.
    unknown: u16 = 0,
    /// The gains, in low/mid/high order.
    scales: [3]u16 = .{ 100, 100, 100 },

    const kind: Kind = .waveform_3band_scales;
    const header_size: u32 = 14;

    fn parse(c: *bin.Cursor, alloc: std.mem.Allocator, header: Header) ParseError!Waveform3BandScales {
        _ = alloc;
        if (header.size != header_size) return error.UnexpectedValue;
        const unknown = try c.takeInt(u16, .big);
        if (unknown != 0) return error.UnexpectedValue;
        return .{ .scales = .{
            try c.takeInt(u16, .big),
            try c.takeInt(u16, .big),
            try c.takeInt(u16, .big),
        } };
    }

    fn contentLen(s: *const Waveform3BandScales) usize {
        _ = s;
        return 6;
    }

    fn writeTo(s: *const Waveform3BandScales, e: *bin.Emitter) WriteError!void {
        try e.putInt(u16, s.unknown, .big);
        for (s.scales) |scale| try e.putInt(u16, scale, .big);
    }
};

/// Music classification used for Lighting mode, based on rhythm, tempo,
/// kick drum, and sound density.
pub const Mood = enum(u16) {
    /// Phrase types consist of "Intro", "Up", "Down", "Chorus", and "Outro".
    /// Other values in each phrase entry cause the intro, chorus, and outro
    /// phrases to have their labels subdivided into styles "1" or "2" (for
    /// example, "Intro 1"), and "up" is subdivided into "Up 1", "Up 2", or
    /// "Up 3".
    high = 1,
    /// Phrase types are labeled "Intro", "Verse 1" through "Verse 6",
    /// "Chorus", "Bridge", and "Outro".
    mid = 2,
    /// Phrase types are labeled "Intro", "Verse 1", "Verse 2", "Chorus",
    /// "Bridge", and "Outro". There are three different phrase type values
    /// for each of "Verse 1" and "Verse 2", but Rekordbox makes no
    /// distinction between them.
    low = 3,
    _,
};

/// Stylistic track bank for Lighting mode.
pub const Bank = enum(u8) {
    /// Default bank variant, treated as `cool`.
    default = 0,
    /// "Cool" bank variant.
    cool = 1,
    /// "Natural" bank variant.
    natural = 2,
    /// "Hot" bank variant.
    hot = 3,
    /// "Subtle" bank variant.
    subtle = 4,
    /// "Warm" bank variant.
    warm = 5,
    /// "Vivid" bank variant.
    vivid = 6,
    /// "Club 1" bank variant.
    club1 = 7,
    /// "Club 2" bank variant.
    club2 = 8,
    _,
};

/// A song structure entry that represents a phrase in the track (24 bytes
/// on the wire).
pub const Phrase = struct {
    /// Phrase number (starting at 1).
    index: u16 = 0,
    /// Beat number where this phrase begins.
    beat: u16 = 0,
    /// Kind of phrase that Rekordbox has identified (?).
    kind: u16 = 0,
    unknown1: u8 = 0,
    /// Flag byte used for numbered variations (in case of the `high` mood).
    ///
    /// See <https://djl-analysis.deepsymmetry.org/rekordbox-export-analysis/anlz.html#high-phrase-variants>
    k1: u8 = 0,
    unknown2: u8 = 0,
    /// Flag byte used for numbered variations (in case of the `high` mood).
    ///
    /// See <https://djl-analysis.deepsymmetry.org/rekordbox-export-analysis/anlz.html#high-phrase-variants>
    k2: u8 = 0,
    unknown3: u8 = 0,
    /// Flag that determines if only `beat2` is used (0), or if `beat2`,
    /// `beat3` and `beat4` are used (1).
    b: u8 = 0,
    /// Beat number.
    beat2: u16 = 0,
    /// Beat number.
    beat3: u16 = 0,
    /// Beat number.
    beat4: u16 = 0,
    unknown4: u8 = 0,
    /// Flag byte used for numbered variations (in case of the `high` mood).
    ///
    /// See <https://djl-analysis.deepsymmetry.org/rekordbox-export-analysis/anlz.html#high-phrase-variants>
    k3: u8 = 0,
    unknown5: u8 = 0,
    /// Indicates if there are fill (non-phrase) beats at the end of the
    /// phrase.
    fill: u8 = 0,
    /// Beat number where the fill begins (if `fill` is non-zero).
    beat_fill: u16 = 0,
};

/// The data part of a `song_structure` section, which may be encrypted
/// (Rekordbox 6 and newer).
pub const SongStructureData = struct {
    /// Overall type of phrase structure.
    mood: Mood = .high,
    unknown1: u32 = 0,
    unknown2: u16 = 0,
    /// Number of the beat at which the last recognized phrase ends.
    end_beat: u16 = 0,
    unknown3: u16 = 0,
    /// Stylistic bank assigned in Lighting Mode.
    bank: Bank = .default,
    unknown4: u8 = 0,
    /// Phrase entries. The `len_entries` count is recomputed from this
    /// slice on write (and feeds the XOR key).
    phrases: []Phrase = &.{},

    fn parse(c: *bin.Cursor, alloc: std.mem.Allocator, len_entries: u16) ParseError!SongStructureData {
        var out = try bin.takeStruct(c, SongStructureData, .big);
        out.phrases = try bin.takeStructSlice(alloc, c, Phrase, .big, len_entries);
        return out;
    }

    fn writeTo(d: *const SongStructureData, e: *bin.Emitter) WriteError!void {
        try bin.putStruct(e, d, .big);
        for (d.phrases) |*phrase| try bin.putStruct(e, phrase, .big);
    }
};

/// Key table for the song-structure obfuscation (Rekordbox 6 and newer).
const KEY_DATA = [19]u8{
    0xCB, 0xE1, 0xEE, 0xFA, 0xE5, 0xEE, 0xAD, 0xEE, 0xE9, 0xD2,
    0xE9, 0xEB, 0xE1, 0xE9, 0xF3, 0xE8, 0xE9, 0xF4, 0xE1,
};

/// Repeating XOR key derived from the number of phrase entries: each key
/// byte is the table entry offset by `len_entries`, modulo 256.
pub fn getKey(len_entries: u16) [19]u8 {
    var key: [19]u8 = undefined;
    for (KEY_DATA, 0..) |byte, i| key[i] = @truncate(@as(u16, byte) +% len_entries);
    return key;
}

/// A song structure is considered encrypted when the first two key bytes
/// XOR-decode the raw `mood` field to a valid mood.
pub fn checkIfEncrypted(span: []const u8, len_entries: u16) bool {
    if (span.len < 2) return false;
    const key = getKey(len_entries);
    const raw_mood = (@as(u16, span[0]) << 8) | span[1];
    const decoded_mood = raw_mood ^ (@as(u16, key[0]) << 8 | key[1]);
    return switch (decoded_mood) {
        1...3 => true,
        else => false,
    };
}

/// Describes the structure of a song (Intro, Chorus, Verse, ...), in `.EXT`
/// files.
///
/// The section preamble (`len_entry_bytes`, `len_entries`, and everything
/// up to `mood` included) is stored in the clear; the data span starting at
/// `mood` may be XOR-obfuscated. Encryption is detected on parse by
/// decoding the `mood` field, and applied again on write when
/// `is_encrypted` is set, so encrypted files roundtrip byte-identical.
pub const SongStructure = struct {
    /// Indicates if the data part is encrypted (a virtual field, not
    /// present in the file).
    is_encrypted: bool = false,
    /// Song structure data.
    data: SongStructureData = .{},

    const kind: Kind = .song_structure;
    const header_size: u32 = 32;

    fn parse(c: *bin.Cursor, alloc: std.mem.Allocator, header: Header) ParseError!SongStructure {
        if (header.size != header_size) return error.UnexpectedValue;
        const len_entry_bytes = try c.takeInt(u32, .big);
        if (len_entry_bytes != bin.serializedLen(Phrase)) return error.UnexpectedValue;
        const len_entries = try c.takeInt(u16, .big);
        if (@as(u64, len_entry_bytes) * len_entries != header.contentSize()) return error.InvalidFormat;
        // The data span starts at `mood`, inside the section preamble, and
        // extends to the end of the section.
        const span: []u8 = try alloc.dupe(u8, try c.takeBytes(c.remaining()));
        const is_encrypted = checkIfEncrypted(span, len_entries);
        if (is_encrypted) xor.apply(span, &getKey(len_entries));
        var data_cursor = bin.Cursor.init(span);
        const data = try SongStructureData.parse(&data_cursor, alloc, len_entries);
        if (!data_cursor.atEnd()) return error.InvalidFormat;
        return .{ .is_encrypted = is_encrypted, .data = data };
    }

    fn contentLen(ss: *const SongStructure) usize {
        return bin.serializedLen(Phrase) * ss.data.phrases.len;
    }

    fn writeTo(ss: *const SongStructure, e: *bin.Emitter) WriteError!void {
        const len_entries: u16 = try narrow(u16, ss.data.phrases.len);
        try e.putInt(u32, @intCast(bin.serializedLen(Phrase)), .big);
        try e.putInt(u16, len_entries, .big);
        var data_out = bin.Emitter.init(e.alloc);
        defer data_out.deinit();
        try ss.data.writeTo(&data_out);
        const bytes = try data_out.toOwnedSlice();
        defer e.alloc.free(bytes);
        if (ss.is_encrypted) xor.apply(bytes, &getKey(len_entries));
        try e.putBytes(bytes);
    }
};

/// Unknown content: a section whose tag this library does not recognize
/// (or a `file`/`cue`/`extended_cue` header, which only appear nested or
/// by mistake). The tag and the section's raw bytes are stored verbatim
/// and re-emitted as-is, with header sizes derived from the blob lengths.
pub const Unknown = struct {
    /// Kind of the unknown section.
    kind: Kind,
    /// Unknown header preamble bytes (between the 12-byte header prefix and
    /// the content).
    header_data: []const u8 = &.{},
    /// Unknown content bytes.
    content_data: []const u8 = &.{},

    fn parse(c: *bin.Cursor, alloc: std.mem.Allocator, header: Header) ParseError!Unknown {
        const header_data = try alloc.dupe(u8, try c.takeBytes(header.remainingSize()));
        const content_data = try alloc.dupe(u8, try c.takeBytes(header.contentSize()));
        return .{ .kind = header.kind, .header_data = header_data, .content_data = content_data };
    }

    fn writeTo(u: *const Unknown, e: *bin.Emitter) WriteError!void {
        try e.putBytes(u.header_data);
        try e.putBytes(u.content_data);
    }
};

/// Section content, one variant per known section type; the variants carry
/// their payload types' docs, and [Kind](#rekordlib.anlz.Kind) documents
/// the wire tags.
pub const Content = union(enum) {
    beat_grid: BeatGrid,
    extended_beat_grid: ExtendedBeatGrid,
    cue_list: CueList,
    extended_cue_list: ExtendedCueList,
    path: Path,
    vbr: Vbr,
    waveform_preview: WaveformPreview,
    tiny_waveform_preview: TinyWaveformPreview,
    waveform_detail: WaveformDetail,
    waveform_color_preview: WaveformColorPreview,
    waveform_color_detail: WaveformColorDetail,
    waveform_3band_preview: Waveform3BandPreview,
    waveform_3band_detail: Waveform3BandDetail,
    waveform_3band_scales: Waveform3BandScales,
    song_structure: SongStructure,
    unknown: Unknown,
};

// Content types must declare pairwise distinct `kind`s: `parseContent`
// dispatches on first match, so a duplicate would silently parse one
// type's bytes as another while `sectionHeader` still writes the kind and
// sizes of the type that declared it.
comptime {
    const fields = bin.fieldsOf(Content);
    for (fields, 0..) |a, i| {
        if (a.type == Unknown) continue;
        for (fields[i + 1 ..]) |b| {
            if (b.type == Unknown) continue;
            if (a.type.kind == b.type.kind)
                @compileError(
                    "content types " ++ @typeName(a.type) ++ " and " ++
                        @typeName(b.type) ++ " declare the same section kind",
                );
        }
    }
}

/// Parses the content of one section from `c` (positioned right after the
/// section's 12-byte header). The section's bytes are bounded to its
/// declared `total_size` and must be consumed exactly; a mismatch is
/// reported as `InvalidFormat`. A `kind` that names no payload type (see
/// [ContentOf](#rekordlib.anlz.ContentOf)) parses as `unknown`, verbatim.
fn parseContent(c: *bin.Cursor, alloc: std.mem.Allocator, header: Header) ParseError!Content {
    if (header.size < 12 or header.total_size < header.size) return error.InvalidFormat;
    const region = try c.takeBytes(header.total_size - 12);
    var sub = bin.Cursor.initAlloc(alloc, region);
    const content: Content = inline for (bin.fieldsOf(Content)) |field| {
        const T = field.type;
        if (T == Unknown) continue;
        // A known tag in a layout its type does not cover stays verbatim
        // rather than failing the file.
        const covered = !@hasDecl(T, "isCanonical") or T.isCanonical(header, region);
        if (T.kind == header.kind and covered) break @unionInit(Content, field.name, try T.parse(&sub, alloc, header));
    } else .{ .unknown = try Unknown.parse(&sub, alloc, header) };
    if (!sub.atEnd()) return error.InvalidFormat;
    return content;
}

/// The kind a section's content serializes as: every content type declares
/// its `kind` (unknown content keeps the kind it was parsed with).
pub fn sectionKind(content: *const Content) Kind {
    return switch (content.*) {
        .unknown => |u| u.kind,
        inline else => |x| @TypeOf(x).kind,
    };
}

/// The content type a section of `kind` carries: every known section kind
/// names exactly one [Content](#rekordlib.anlz.Content) variant (the
/// uniqueness check above `parseContent` enforces it), so the map is a
/// bijection over the section kinds. The entry kinds (`file`, `cue`,
/// `extended_cue`) only ever appear
/// as the file header or nested inside cue lists, and unknown values parse
/// as the shared `unknown` variant — none of them name a payload type, so
/// they fail to compile here.
pub fn ContentOf(comptime kind: Kind) type {
    inline for (bin.fieldsOf(Content)) |field| {
        if (field.type != Unknown and field.type.kind == kind) return field.type;
    }
    @compileError("no section content carries this kind; the entry kinds (file, cue, extended_cue) and unknown values never appear as top-level sections");
}

/// Derives the wire header of `content`: every section type declares its
/// `kind` and canonical `header_size` and provides a `contentLen` method;
/// unknown sections keep their parsed kind and follow the blob lengths.
pub fn sectionHeader(content: Content) WriteError!Header {
    return switch (content) {
        .unknown => |x| .{
            .kind = x.kind,
            .size = try narrow(u32, 12 + x.header_data.len),
            .total_size = try narrow(u32, 12 + x.header_data.len + x.content_data.len),
        },
        inline else => |x| blk: {
            const T = @TypeOf(x);
            break :blk .{
                .kind = T.kind,
                .size = T.header_size,
                .total_size = try narrow(u32, T.header_size + x.contentLen()),
            };
        },
    };
}

/// Writes one section: its derived header followed by the content.
fn writeSection(content: Content, e: *bin.Emitter) WriteError!void {
    try bin.putStruct(e, try sectionHeader(content), .big);
    switch (content) {
        inline else => |x| try x.writeTo(e),
    }
}

/// The 16-byte preamble following the 12-byte `PMAI` prefix; Rekordbox
/// writes this exact sequence in every known file. Meaning unknown.
pub const file_header_data = [16]u8{
    0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00,
    0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
};

/// Writes a whole file: the `PMAI` header, `header_data`, and the sections.
/// The file header's `total_size` is patched in after the sections, since
/// only then is it known.
fn writeFile(e: *bin.Emitter, header_data: []const u8, sections: []const Content) WriteError!void {
    const file_start = e.pos();
    try bin.putStruct(e, Header{
        .kind = .file,
        .size = try narrow(u32, 12 + header_data.len),
        .total_size = 0,
    }, .big);
    try e.putBytes(header_data);
    for (sections) |content| try writeSection(content, e);
    // `total_size` sits eight bytes into the header, behind `kind` and `size`.
    e.patchIntAt(file_start + 8, u32, try narrow(u32, e.pos() - file_start), .big);
}

/// Serializes a whole file into an owned ANLZ image; the caller owns the
/// returned bytes.
pub fn serializeFile(alloc: std.mem.Allocator, header_data: []const u8, sections: []const Content) WriteError![]u8 {
    var e = bin.Emitter.init(alloc);
    defer e.deinit();
    try writeFile(&e, header_data, sections);
    return e.toOwnedSlice();
}

const Image = struct {
    header_data: []const u8,
    sections: []Content,
};

/// Parses an ANLZ image, every value copied into `a` (an arena).
fn parseImage(a: std.mem.Allocator, buf: []const u8) ParseError!Image {
    var c = bin.Cursor.initAlloc(a, buf);
    const header = try bin.takeStruct(&c, Header, .big);
    if (header.kind != .file) return error.InvalidFormat;
    if (header.size < 12 or header.total_size < header.size) return error.InvalidFormat;
    const header_data = try a.dupe(u8, try c.takeBytes(header.remainingSize()));
    const sections_region = try c.takeBytes(header.contentSize());
    if (!c.atEnd()) return error.InvalidFormat;

    var sections = std.ArrayList(Content).empty;
    var sc = bin.Cursor.initAlloc(a, sections_region);
    while (!sc.atEnd()) {
        const section_header = try bin.takeStruct(&sc, Header, .big);
        try sections.append(a, try parseContent(&sc, a, section_header));
    }
    return .{ .header_data = header_data, .sections = sections.items };
}

/// Represents a whole `ANLZ0000.{DAT,EXT,2EX}` file.
pub const Anlz = struct {
    /// Arena that owns every variable-size value reachable from this
    /// instance; freed by [deinit](#rekordlib.anlz.Anlz.deinit).
    arena: *std.heap.ArenaAllocator,
    /// Unknown preamble bytes following the file header (16 bytes in all
    /// known files). The `PMAI` header itself is fully derived on write.
    header_data: []const u8,
    /// The content sections; section headers are derived on write.
    sections: []Content,

    /// Parses an ANLZ image. All data is copied into an arena owned by the
    /// returned instance, so `buf` may be freed afterwards. Headers are
    /// validated against the values derived on write, so any file that
    /// parses re-serializes byte-identical. Call
    /// [deinit](#rekordlib.anlz.Anlz.deinit) when done.
    pub fn parse(alloc: std.mem.Allocator, buf: []const u8) ParseError!Anlz {
        const arena = try alloc.create(std.heap.ArenaAllocator);
        errdefer alloc.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const image = try parseImage(arena.allocator(), buf);
        return .{
            .arena = arena,
            .header_data = image.header_data,
            .sections = image.sections,
        };
    }

    /// Frees the instance and every value parsed into it.
    pub fn deinit(m: *Anlz) void {
        const child = m.arena.child_allocator;
        m.arena.deinit();
        child.destroy(m.arena);
    }

    /// Serializes the file; the caller owns the returned bytes. All header
    /// sizes and count fields are derived from the data, so parsed files
    /// serialize byte-identical and modified files stay well-formed. A count
    /// or size that does not fit its wire field fails with `error.Overflow`.
    pub fn serialize(m: *const Anlz, alloc: std.mem.Allocator) WriteError![]u8 {
        return serializeFile(alloc, m.header_data, m.sections);
    }

    /// Returns the first section of the given kind, or null if the file
    /// contains none. The kind selects the return type through
    /// [ContentOf](#rekordlib.anlz.ContentOf) — `.beat_grid` yields
    /// `?*[BeatGrid](#rekordlib.anlz.BeatGrid)`, `.path` yields
    /// `?*[Path](#rekordlib.anlz.Path)`.
    /// Sections are matched by their active variant, not their stored
    /// kind, so a hand-built `.unknown` section cannot be misread as a
    /// typed payload. The pointer reaches into this instance, so
    /// mutations through it are picked up by
    /// [serialize](#rekordlib.anlz.Anlz.serialize).
    pub fn findSection(m: *const Anlz, comptime kind: Kind) ?*ContentOf(kind) {
        const T = ContentOf(kind);
        for (m.sections) |*section| {
            switch (section.*) {
                inline else => |*payload| {
                    if (comptime @TypeOf(payload.*) == T) return payload;
                },
            }
        }
        return null;
    }
};

// ---------------------------------------------------------------------------
// Building ANLZ files from scratch
// ---------------------------------------------------------------------------

/// Error of the builders
/// ([expandBeatgrid](#rekordlib.anlz.expandBeatgrid),
/// [buildColumnsFromBands](#rekordlib.anlz.buildColumnsFromBands),
/// [buildCues](#rekordlib.anlz.buildCues),
/// [buildAnalysis](#rekordlib.anlz.buildAnalysis)): an allocation
/// failed, or a cue label is not valid UTF-8.
pub const BuildError = error{ OutOfMemory, InvalidUtf8 };

/// Detail section columns per second (PWV3/PWV5/PWV7). Pinned by the
/// format: 75 frames/sec × 2.
pub const detail_hz: f64 = 150.0;

/// Columns of the mono preview (`PWAV`), fixed by the format whatever the
/// track length.
pub const mono_preview_columns: usize = 400;

/// Columns of the tiny mono preview (`PWV2`). Fixed by the format, like
/// [mono_preview_columns](#rekordlib.anlz.mono_preview_columns).
pub const tiny_preview_columns: usize = 100;

/// Columns of the color (`PWV4`) and 3-band (`PWV6`) previews, which share
/// one width. Fixed by the format, like
/// [mono_preview_columns](#rekordlib.anlz.mono_preview_columns).
pub const color_preview_columns: usize = 1200;

/// The size of a waveform in libdjinterop's terms: how many columns it has,
/// and how many audio samples each column spans.
const WaveformExtents = struct {
    /// Number of columns.
    size: u64,
    /// Audio samples represented by one column.
    samples_per_entry: f64,
};

/// The extents of the 150 Hz band vector
/// [buildColumnsFromBands](#rekordlib.anlz.buildColumnsFromBands) wants for
/// a track, at [detail_hz](#rekordlib.anlz.detail_hz) columns per second:
/// `size = ceil(sample_count / (sample_rate / detail_hz))` columns of
/// `sample_rate / detail_hz` samples each. Null when `sample_rate` is 0.
fn detailExtents(sample_count: u64, sample_rate: u32) ?WaveformExtents {
    if (sample_rate == 0) return null;
    const samples_per_entry = @as(f64, @floatFromInt(sample_rate)) / detail_hz;
    const columns = @as(f64, @floatFromInt(sample_count)) / samples_per_entry;
    return .{
        .size = @intFromFloat(@ceil(columns)),
        .samples_per_entry = samples_per_entry,
    };
}

/// The preview companion of `detailExtents`:
/// previews are fixed-width, so the size is
/// [color_preview_columns](#rekordlib.anlz.color_preview_columns) whatever
/// the track, and each column spans `sample_count / color_preview_columns`
/// samples. The color tier is the one reported because libdjinterop's
/// rekordbox adapter maps its own fixed-size 3-band overview onto `PWV6`.
/// Null when `sample_rate` is 0, mirroring
/// `detailExtents`.
fn previewExtents(sample_count: u64, sample_rate: u32) ?WaveformExtents {
    if (sample_rate == 0) return null;
    return .{
        .size = color_preview_columns,
        .samples_per_entry = @as(f64, @floatFromInt(sample_count)) /
            @as(f64, @floatFromInt(color_preview_columns)),
    };
}

/// Rekordbox's quantization of a waveform detail column height from the
/// peak sample magnitude of its 150 Hz window: `min(31, floor(31.5·p²))`,
/// with full scale (≥ 0.992) reaching 31.
/// `detailHeightCode` is the exact
/// integer-domain form Rekordbox itself computes.
fn detailHeight(peak: f64) u5 {
    const level = 31.5 * peak * peak;
    if (!(level < 31.0)) return 31; // saturates; also maps NaN to 31
    return @intFromFloat(level);
}

/// Rekordbox's mono downmix for the s16 paths (PWV3/PWAV/PWV2): the
/// arithmetic mean `(L + R) / 2`, not a max-channel pick — anti-phase
/// input cancels. See `waveMonoMix` for the
/// different float-path mix.
fn monoMix(left: f64, right: f64) f64 {
    return (left + right) / 2.0;
}

/// Rekordbox's quantizer for the 3-band sections (`PWV7`/`PWV6` band
/// values and the `PWV5` color channels): `min(127, floor(127·env))` for
/// a per-band envelope in 0..1 — linear in amplitude.
fn bandValue(envelope: f64) u7 {
    const level = 127.0 * envelope;
    if (!(level < 127.0)) return 127; // saturates; also maps NaN to 127
    if (level > 0.0) return @intFromFloat(level);
    return 0; // maps NaN and negatives to the silence value
}

/// Rekordbox's 3-bit log-pitch "whiteness" code for a pure tone of the
/// given frequency (the top bits of `PWV3`/`PWAV` columns; DC encodes 0,
/// digital silence 7): a monotone step function thresholding at 111.1,
/// 139.7, 168.7, 197.5, 238.6, 297.4 and 420.5 Hz. On program material
/// the code tracks an internal filterbank;
/// `whitenessRatio` is the coded column
/// law.
fn whitenessTone(freq_hz: f64) u3 {
    if (freq_hz < 0.0 or freq_hz != freq_hz) return 7;
    const thresholds = [7]f64{ 111.06, 139.69, 168.74, 197.51, 238.59, 297.42, 420.54 };
    var code: u8 = 7;
    for (thresholds, 0..) |t, i| {
        if (freq_hz < t) {
            code = @intCast(i);
            break;
        }
    }
    return @intCast(code);
}

/// Rekordbox's 3-bit quantizer for a `PWV5` color channel: given the
/// channel's amplitude divided by the reference amplitude,
/// `min(7, floor(7·ratio))` — the dominant channel (ratio 1) codes
/// exactly 7. The reference is a maximum over Rekordbox's internal color
/// filterbank, which has more channels than the three visible ones.
/// Scale-free: unlike the 3-band path there is no adaptive gain.
/// `pwv5Colors` is the complete coded law.
fn colorShare(ratio: f64) u3 {
    const level = 7.0 * ratio;
    if (!(level < 7.0)) return 7; // saturates; also maps NaN to 7
    if (level > 0.0) return @intFromFloat(level);
    return 0;
}

// ------------------------------------------------------------------------
// Rekordbox's quantizers, as pure functions of caller-supplied
// filtered/enveloped statistics. `buildColumnsFromPcm` drives them end
// to end from raw audio.
// ------------------------------------------------------------------------

/// Rekordbox's "whiteness" code: the 8-level quantization of how much of
/// a column's peak survives a 150 Hz lowpass. `filtered_peak` is the
/// column peak of `|LPF150(mono)|` and `peak` the column peak of the s16
/// mono mix; the code is the smallest `w` in 0..7 with
/// `0.875 − 0.125·w ≤ ratio`, and a silent column (peak 0) encodes 7.
fn whitenessRatio(filtered_peak: u16, peak: u16) u3 {
    if (peak == 0) return 7;
    const ratio = @as(f64, @floatFromInt(filtered_peak)) /
        @as(f64, @floatFromInt(peak));
    if (ratio >= 0.875) return 0;
    var k: u8 = 1;
    while (k < 8) : (k += 1) {
        const threshold = 0.875 - 0.125 * @as(f64, @floatFromInt(k));
        if (ratio >= threshold) return @intCast(k);
    }
    return 7;
}

/// The detail-height quantizer exactly as coded: `u = trunc(peak /
/// track_peak · 32767)` then `h = trunc(u² · 2.9327451233027466e-08)` —
/// the constant is 31.488/32767². `peak` and `track_peak` are s16
/// column / track peaks of the truncated `(L+R)/2` mix.
fn detailHeightCode(peak: u16, track_peak: u16) u5 {
    if (track_peak == 0) return 0;
    const scaled = @as(f64, @floatFromInt(peak)) /
        @as(f64, @floatFromInt(track_peak)) * 32767.0;
    const u: u32 = @intFromFloat(@min(scaled, 32767.0));
    const uf: f64 = @floatFromInt(u);
    const level = uf * uf * 2.9327451233027466e-08;
    if (level < 32.0) return @intFromFloat(level);
    return 31;
}

/// The low/mid quantizer of `PWV7`: with `envelope` the band's
/// per-millisecond peak (u16) and `scale_hundredths` the per-track
/// adaptive scale stored as u16·100, the byte is
/// `trunc(env · 2⁻¹⁵ · scale/100 · 128)` — all factors in float32.
/// Quiet tracks pin the scale at the 0.8 clamp floor.
fn pwv7BandLinear(envelope: u16, scale_hundredths: u16) u8 {
    const env: f32 = @floatFromInt(envelope);
    const scale: f32 = @as(f32, @floatFromInt(scale_hundredths)) * 0.01;
    const v = env * (1.0 / 32768.0) * scale * 128.0;
    const i: u32 = @intFromFloat(v);
    return @truncate(i);
}

/// The high band of `PWV7`: `trunc((64 − cos(π·env·2⁻¹⁵)·64) · scale/100)`
/// — quadratic for small envelopes, saturating. The envelope reduces to
/// float32 before the float64 `cos`.
fn pwv7BandQuadratic(envelope: u16, scale_hundredths: u16) u8 {
    const env: f32 = @floatFromInt(envelope);
    const scale: f32 = @as(f32, @floatFromInt(scale_hundredths)) * 0.01;
    const arg: f64 = @as(f64, env * (1.0 / 32768.0)) * std.math.pi;
    const v: f64 = (64.0 - @cos(arg) * 64.0) * @as(f64, scale);
    const i: u32 = @intFromFloat(@max(v, 0.0));
    return @truncate(i);
}

/// The `PWV5` color codes, complete law: the three color-channel values
/// (u16 record peaks of the red/green/blue bands) are scaled by 255/max,
/// then the two suppression corrections and the 1.3 blue boost are
/// applied in float32, and the codes are `byte >> 5` — not
/// `min(7, floor(7·A/A_ref))` (see
/// `colorShare`): the >>5 quantizer lets
/// non-dominant channels pin at 7 already at A/A_ref ≥ 0.878. All-zero
/// input is digital silence and encodes (7,7,7).
const ColorCodes = struct { red: u3, green: u3, blue: u3 };

fn pwv5Colors(red: u16, green: u16, blue: u16) ColorCodes {
    if (red == 0 and green == 0 and blue == 0)
        return .{ .red = 7, .green = 7, .blue = 7 };
    const aref: f32 = @floatFromInt(@max(red, @max(green, blue)));
    const inv: f32 = 1.0 / aref;
    var b_blue: f32 = inv * @as(f32, @floatFromInt(blue)) * 255.0;
    var b_red: f32 = inv * @as(f32, @floatFromInt(red)) * 255.0;
    var b_green: f32 = inv * @as(f32, @floatFromInt(green)) * 255.0;
    b_blue = @min(@max(b_blue, 0.0), 255.0);
    b_red = @min(@max(b_red, 0.0), 255.0);
    if (b_blue < 64.0) {
        const t = (0.00130718958 - b_blue * 2.04248372e-05) * b_green * b_red;
        b_red -= t;
        b_green -= t;
    }
    const m = @min(@max(b_blue, b_red), 128.0);
    b_green = @min(@max(b_green - m * b_green * 0.00234375, 0.0), 255.0);
    b_blue = @min(@max(b_blue * 1.29999995, 0.0), 255.0);
    b_red = @min(@max(b_red, 0.0), 255.0);
    const r_byte: u8 = @intFromFloat(b_red);
    const g_byte: u8 = @intFromFloat(b_green);
    const b_byte: u8 = @intFromFloat(b_blue);
    var codes = ColorCodes{
        .red = @intCast(r_byte >> 5),
        .green = @intCast(g_byte >> 5),
        .blue = @intCast(b_byte >> 5),
    };
    if (r_byte >> 5 == 0 and g_byte >> 5 == 0 and b_byte >> 5 == 0) {
        const mx = @max(r_byte, @max(g_byte, b_byte));
        if (r_byte == mx) codes.red = 1;
        if (g_byte == mx) codes.green = 1;
        if (b_byte == mx) codes.blue = 1;
    }
    return codes;
}

/// The WaveCreator's mono downmix — the mix behind
/// `PWV4`/`PWV5`/`PWV7`, distinct from `monoMix`
/// (the s16 paths, a plain mean). The branch operands are bit-masked
/// absolutes, so the law is:
/// if `||L|−|R|| ≥ 0.001` take the mean, else take the channel with the
/// larger magnitude — anti-phase content survives here.
fn waveMonoMix(left: f64, right: f64) f64 {
    const dl = @abs(left);
    const dr = @abs(right);
    if (@abs(dl - dr) >= 0.001) return (left + right) * 0.5;
    return if (dl <= dr) right else left;
}

/// Rekordbox's encoding of digital silence: the mono previews floor at
/// (height 2, whiteness 5) and 1 rather than 0, detail silence is
/// (height 0, whiteness 7), the 3-band sections are all zero, and the
/// color detail encodes colors (7, 7, 7) with height 0 — silence codes
/// as "all bands 7", not 0. These are the values callers should emit for
/// silent spans.
pub const Silence = struct {
    /// `PWAV` byte: height 2, whiteness 5.
    pub const preview_byte: u8 = (5 << 5) | 2;
    /// `PWV2` byte: height 1.
    pub const tiny_byte: u8 = 1;
    /// `PWV3` byte: height 0, whiteness 7.
    pub const detail_byte: u8 = (7 << 5) | 0;
    /// `PWV5` column: colors (7, 7, 7), height 0, unknown bits 0.
    pub const color_detail_column: u16 = (7 << 13) | (7 << 10) | (7 << 7);
};

/// Samples by which Rekordbox's analysis windows lead a gapless-aware
/// MP3 decode: column k of an MP3 import covers source samples
/// `[294·k − 2257, 294·k + 294 − 2257)` instead of `[294·k, …)`.
/// 1105 samples of LAME encoder delay plus one 1152-sample MDCT frame
/// of decoder priming that Rekordbox does not strip. Gapless-tagged
/// encodes decode without priming and align at ~0; WAV imports sit at
/// exactly 0.
pub const mp3_analysis_offset_samples: i32 = -2257;

/// A marker of a sparse beatgrid: a beat number (possibly negative —
/// Rekordbox grids start at -4) at a sample offset.
pub const BeatMarker = struct {
    /// Beat number, anchored so a grid starting at -4 still places bar
    /// downbeats correctly.
    index: i32,
    /// Sample offset within the track, in samples at
    /// [PerformanceData](#rekordlib.anlz.PerformanceData).`sample_rate`.
    /// The wire grid stores milliseconds
    /// ([Beat](#rekordlib.anlz.Beat).`time`);
    /// `samplesToMs` is the bridge, and
    /// integer offsets land here cleanly when exact.
    sample_offset: f64,
};

/// One 150 Hz waveform detail column: peak band energies. The input of
/// [buildColumnsFromBands](#rekordlib.anlz.buildColumnsFromBands) and the
/// shape foreign waveform data maps onto — libdjinterop's `waveform_entry`
/// (low/mid/high values; its per-band opacity fields are render alphas,
/// not levels, and do not qualify) resampled to
/// [detail_hz](#rekordlib.anlz.detail_hz).
pub const Band = struct {
    /// Sound energy of the low frequency band (0-255).
    low: u8 = 0,
    /// Sound energy of the mid frequency band (0-255).
    mid: u8 = 0,
    /// Sound energy of the high frequency band (0-255).
    high: u8 = 0,
    /// The column's overall amplitude (0-255) when the source format
    /// carries one; 0 = not supplied, and the band max stands in — a lower
    /// bound, since band energies spread a peak across bands. Drives the
    /// mono heights and PWAV/PWV2 levels when present.
    peak: u8 = 0,
};

/// A cue (point or loop) in sample units, before ANLZ encoding.
pub const CueInput = struct {
    /// Hot-cue slot, 1-based (1=A … 8=H). 0 = memory cue.
    hot_cue: u32 = 0,
    /// Point position in samples.
    sample_offset: f64 = 0,
    /// Loop end in samples; null makes this a point cue.
    loop_end: ?f64 = null,
    /// Label (only stored on the extended cue).
    label: []const u8 = "",
    /// Cue color as red, green, blue; alpha is dropped (ANLZ stores RGB
    /// plus a palette index).
    rgb: [3]u8 = .{ 0, 0, 0 },
};

/// Format-agnostic performance data for one track: the metadata half of an
/// ANLZ build — beats, cues, and the rates that place them in time. All
/// positions are sample offsets interpreted at `sample_rate`. The waveform
/// half travels separately in a
/// [WaveformColumns](#rekordlib.anlz.WaveformColumns);
/// [buildAnalysis](#rekordlib.anlz.buildAnalysis) joins the two.
pub const PerformanceData = struct {
    /// Audio sample rate in Hz, used for sample→ms conversion. Zero makes
    /// beat and cue times come out as zero.
    sample_rate: u32,
    /// Total number of samples in the track; clips beats past the end.
    sample_count: u64,
    /// Track tempo in BPM — `tempo`, not `bpm`'s wire sense: the high-level
    /// vocabulary says `tempo` in plain BPM
    /// ([TrackInput](#rekordlib.device_export.TrackInput).`tempo`), the raw
    /// mirrors ([Beat](#rekordlib.anlz.Beat).`tempo`,
    /// [Track](#rekordlib.pdb.Track).`tempo`) carry centi-BPM. When set,
    /// it is applied uniformly to every beat, even for a variable-tempo
    /// grid (a Rekordbox-era simplification kept from rekordcrate); `null`
    /// derives the tempo per grid segment.
    tempo: ?f64 = null,
    /// Sparse beatgrid markers, in any order.
    beatgrid: []const BeatMarker = &.{},
    /// A grid from
    /// [buildBeatgridFromPcm](#rekordlib.anlz.buildBeatgridFromPcm),
    /// written as it is — `PQTZ` and, with it, `PQT2` — in place of
    /// `beatgrid` and `tempo`, which are then not read. Its `beats` and
    /// `micros` must be of one length (`BeatgridMismatch`).
    analyzed_beatgrid: ?*const AnalyzedBeatgrid = null,
    /// Sample offset of the main (memory) cue; null = none. Prepended as a
    /// colorless memory point cue.
    main_cue: ?f64 = null,
    /// Cues (memory or hot, point or loop).
    cues: []const CueInput = &.{},
};

/// The analysis content of one track — the sections of its `ANLZ0000`
/// siblings — built by [buildAnalysis](#rekordlib.anlz.buildAnalysis) or
/// read by [parseAnalysis](#rekordlib.anlz.parseAnalysis), and written by
/// [serializeAnalysis](#rekordlib.anlz.serializeAnalysis) and the device
/// writer ([TrackInput](#rekordlib.device_export.TrackInput).`analysis`).
/// An optional field is a section: null leaves it out, an empty slice
/// writes it empty. A sibling is written when it carries any section
/// beyond its path. The struct is plain data and owns nothing: an
/// [AnalysisRecord](#rekordlib.anlz.AnalysisRecord) owns the slices of
/// one that was built or read.
pub const Analysis = struct {
    /// Beat grid (`PQTZ`), in `.DAT`.
    beats: ?[]Beat = null,
    /// Hot cue list (`PCOB`) of `.DAT`.
    hot_cues: ?[]Cue = null,
    /// Memory cue list (`PCOB`) of `.DAT`.
    memory_cues: ?[]Cue = null,
    /// Hot cue list (`PCOB`) of `.EXT`. Rekordbox writes it next to the
    /// extended lists, and it is not a copy of the `.DAT` one.
    hot_cues_in_ext: ?[]Cue = null,
    /// Memory cue list (`PCOB`) of `.EXT`.
    memory_cues_in_ext: ?[]Cue = null,
    /// Extended hot cue list (`PCO2`), in `.EXT`.
    hot_cues_extended: ?[]ExtendedCue = null,
    /// Extended memory cue list (`PCO2`), in `.EXT`.
    memory_cues_extended: ?[]ExtendedCue = null,
    /// [CueList](#rekordlib.anlz.CueList).`entry_header_size` of the four
    /// `PCOB` lists.
    cue_entry_header_size: u32 = 16,
    /// Seek information for variable bitrate files (`PVBR`), in `.DAT`.
    vbr: ?Vbr = null,
    /// Extended beat grid (`PQT2`), in `.EXT`: the microsecond remainders
    /// of `beats`.
    beats_extended: ?ExtendedBeatGrid = null,
    /// Song structure (`PSSI`), in `.EXT`.
    song_structure: ?SongStructure = null,
    /// Fixed-width mono preview (`PWAV`), in `.DAT`.
    preview_mono: ?[]WaveformPreviewColumn = null,
    /// Fixed-width tiny mono preview (`PWV2`), in `.DAT`.
    tiny_preview: ?[]TinyWaveformPreviewColumn = null,
    /// Variable-width mono detail (`PWV3`, 150 Hz), in `.EXT`.
    detail_mono: ?[]WaveformPreviewColumn = null,
    /// Fixed-width color preview (`PWV4`), in `.EXT`.
    color_preview: ?[]WaveformColorPreviewColumn = null,
    /// Variable-width color detail (`PWV5`, 150 Hz), in `.EXT`.
    color_detail: ?[]WaveformColorDetailColumn = null,
    /// Fixed-width 3-band preview (`PWV6`), in `.2EX`.
    band3_preview: ?[]Waveform3BandColumn = null,
    /// Variable-width 3-band detail (`PWV7`, 150 Hz), in `.2EX`.
    band3_detail: ?[]Waveform3BandColumn = null,
    /// 3-band auto-gain scales (`PWVC`), in `.2EX` files.
    band3_scales: ?[3]u16 = null,
    /// Sections of `.DAT` that the fields above cannot reproduce, written
    /// verbatim after them: a tag this library does not know, a second
    /// section of a kind, or one whose unknown fields differ from the
    /// values the writer emits.
    dat_other: []Content = &.{},
    /// The same for `.EXT`.
    ext_other: []Content = &.{},
    /// The same for `.2EX`.
    two_ex_other: []Content = &.{},
};

/// The serialized `ANLZ0000` siblings of one track: what
/// [serializeAnalysis](#rekordlib.anlz.serializeAnalysis) builds and
/// [parseAnalysis](#rekordlib.anlz.parseAnalysis) reads. A sibling is null
/// where the analysis carries nothing for it, or the track has no such
/// file.
pub const AnalysisFiles = struct {
    dat: ?[]const u8 = null,
    ext: ?[]const u8 = null,
    two_ex: ?[]const u8 = null,

    /// Frees the images
    /// [serializeAnalysis](#rekordlib.anlz.serializeAnalysis) returned.
    pub fn deinit(files: *AnalysisFiles, alloc: std.mem.Allocator) void {
        if (files.dat) |image| alloc.free(image);
        if (files.ext) |image| alloc.free(image);
        if (files.two_ex) |image| alloc.free(image);
    }
};

/// Error of [serializeAnalysis](#rekordlib.anlz.serializeAnalysis): the
/// [WriteError](#rekordlib.anlz.WriteError) reasons, or a file path that
/// is not valid UTF-8.
pub const SerializeAnalysisError = WriteError || error{InvalidUtf8};

fn cueListSection(list_type: CueListType, cues: ?[]Cue, entry_header_size: u32) ?Content {
    return .{ .cue_list = .{
        .list_type = list_type,
        .cues = cues orelse return null,
        .entry_header_size = entry_header_size,
    } };
}

fn extendedCueListSection(list_type: CueListType, cues: ?[]ExtendedCue) ?Content {
    return .{ .extended_cue_list = .{ .list_type = list_type, .cues = cues orelse return null } };
}

/// One sibling's image from its present `sections` followed by `other`,
/// or null when nothing follows the leading path section.
fn serializeSibling(
    alloc: std.mem.Allocator,
    sections: []const ?Content,
    other: []const Content,
) WriteError!?[]u8 {
    var list: std.ArrayList(Content) = .empty;
    defer list.deinit(alloc);
    for (sections) |section| {
        if (section) |content| try list.append(alloc, content);
    }
    try list.appendSlice(alloc, other);
    if (list.items.len <= 1) return null;
    return try serializeFile(alloc, &file_header_data, list.items);
}

/// Serializes `analysis` into the sibling images of the track at
/// `file_path` (its device path, which leads every sibling as the `PPTH`
/// section). Sections are written in the order Rekordbox writes them. The
/// caller owns the images.
pub fn serializeAnalysis(
    alloc: std.mem.Allocator,
    analysis: *const Analysis,
    file_path: []const u8,
) SerializeAnalysisError!AnalysisFiles {
    const path_str = try LenPrefixedWideString.fromUtf8(alloc, file_path);
    defer alloc.free(path_str.raw);
    const path_section = Content{ .path = .{ .path = path_str } };
    const entry_size = analysis.cue_entry_header_size;

    var files: AnalysisFiles = .{};
    errdefer files.deinit(alloc);

    files.dat = try serializeSibling(alloc, &.{
        path_section,
        if (analysis.vbr) |vbr| Content{ .vbr = vbr } else null,
        if (analysis.beats) |beats| Content{ .beat_grid = .{ .beats = beats } } else null,
        if (analysis.preview_mono) |cols| Content{ .waveform_preview = .{ .data = cols } } else null,
        if (analysis.tiny_preview) |cols| Content{ .tiny_waveform_preview = .{ .data = cols } } else null,
        cueListSection(.hot_cues, analysis.hot_cues, entry_size),
        cueListSection(.memory_cues, analysis.memory_cues, entry_size),
    }, analysis.dat_other);

    files.ext = try serializeSibling(alloc, &.{
        path_section,
        if (analysis.detail_mono) |cols| Content{ .waveform_detail = .{ .data = cols } } else null,
        cueListSection(.hot_cues, analysis.hot_cues_in_ext, entry_size),
        cueListSection(.memory_cues, analysis.memory_cues_in_ext, entry_size),
        extendedCueListSection(.hot_cues, analysis.hot_cues_extended),
        extendedCueListSection(.memory_cues, analysis.memory_cues_extended),
        if (analysis.beats_extended) |grid| Content{ .extended_beat_grid = grid } else null,
        if (analysis.color_detail) |cols| Content{ .waveform_color_detail = .{ .data = cols } } else null,
        if (analysis.color_preview) |cols| Content{ .waveform_color_preview = .{ .data = cols } } else null,
        if (analysis.song_structure) |ss| Content{ .song_structure = ss } else null,
    }, analysis.ext_other);

    files.two_ex = try serializeSibling(alloc, &.{
        path_section,
        if (analysis.band3_detail) |cols| Content{ .waveform_3band_detail = .{ .data = cols } } else null,
        if (analysis.band3_preview) |cols| Content{ .waveform_3band_preview = .{ .data = cols } } else null,
        if (analysis.band3_scales) |scales| Content{ .waveform_3band_scales = .{ .scales = scales } } else null,
    }, analysis.two_ex_other);

    return files;
}

/// An [Analysis](#rekordlib.anlz.Analysis) that owns its slices, from
/// [buildAnalysis](#rekordlib.anlz.buildAnalysis),
/// [parseAnalysis](#rekordlib.anlz.parseAnalysis) or
/// [DeviceExport.trackAnalysis](#rekordlib.device_export.DeviceExport.trackAnalysis).
/// The arena owns every slice `analysis` reaches, and serves edits too:
/// allocate a replacement slice from it and
/// [deinit](#rekordlib.anlz.AnalysisRecord.deinit) frees it with the
/// rest.
pub const AnalysisRecord = struct {
    arena: *std.heap.ArenaAllocator,
    analysis: Analysis,

    pub fn deinit(record: *AnalysisRecord) void {
        const child = record.arena.child_allocator;
        record.arena.deinit();
        child.destroy(record.arena);
    }
};

/// Whether a waveform section's unknown preamble field holds the value
/// the writer emits.
fn hasDefaultUnknown(section: anytype) bool {
    return section.unknown == (@TypeOf(section){}).unknown;
}

/// Files `list` into `slot`, unless the slot is taken or writing it back
/// from there would not reproduce the list.
fn takeCueList(slot: *?[]Cue, list: CueList, entry_size: *?u32) bool {
    if (slot.* != null or list.unknown != 0) return false;
    if (list.cues.len > 0) {
        if (entry_size.*) |size| {
            if (size != list.entry_header_size) return false;
        } else entry_size.* = list.entry_header_size;
    }
    slot.* = list.cues;
    return true;
}

/// Reads the sibling images of one track into an
/// [Analysis](#rekordlib.anlz.Analysis), copying everything, so the
/// images may be freed afterwards. Nothing but the leading path section
/// is dropped: a section the fields cannot reproduce exactly lands in the
/// sibling's `_other` list (see
/// [Analysis](#rekordlib.anlz.Analysis).`dat_other`). Passing the result
/// to [serializeAnalysis](#rekordlib.anlz.serializeAnalysis) with the
/// same path rebuilds a file Rekordbox wrote byte for byte; a file with
/// its sections in another order comes back in Rekordbox's order.
pub fn parseAnalysis(alloc: std.mem.Allocator, files: AnalysisFiles) ParseError!AnalysisRecord {
    const arena = try alloc.create(std.heap.ArenaAllocator);
    errdefer alloc.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();

    var out: Analysis = .{};
    var entry_size: ?u32 = null;

    if (files.dat) |buf| {
        var other: std.ArrayList(Content) = .empty;
        var seen_path = false;
        for ((try parseImage(a, buf)).sections) |section| {
            const placed = switch (section) {
                .path => !seen_path,
                .vbr => out.vbr == null,
                .beat_grid => |grid| out.beats == null and
                    grid.unknown1 == (BeatGrid{}).unknown1 and grid.unknown2 == (BeatGrid{}).unknown2,
                .cue_list => |list| switch (list.list_type) {
                    .hot_cues => takeCueList(&out.hot_cues, list, &entry_size),
                    .memory_cues => takeCueList(&out.memory_cues, list, &entry_size),
                    _ => false,
                },
                .waveform_preview => |w| out.preview_mono == null and hasDefaultUnknown(w),
                .tiny_waveform_preview => |w| out.tiny_preview == null and hasDefaultUnknown(w),
                else => false,
            };
            if (!placed) {
                try other.append(a, section);
                continue;
            }
            switch (section) {
                .path => seen_path = true,
                .vbr => |vbr| out.vbr = vbr,
                .beat_grid => |grid| out.beats = grid.beats,
                .waveform_preview => |w| out.preview_mono = w.data,
                .tiny_waveform_preview => |w| out.tiny_preview = w.data,
                else => {},
            }
        }
        out.dat_other = other.items;
    }

    if (files.ext) |buf| {
        var other: std.ArrayList(Content) = .empty;
        var seen_path = false;
        for ((try parseImage(a, buf)).sections) |section| {
            const placed = switch (section) {
                .path => !seen_path,
                .cue_list => |list| switch (list.list_type) {
                    .hot_cues => takeCueList(&out.hot_cues_in_ext, list, &entry_size),
                    .memory_cues => takeCueList(&out.memory_cues_in_ext, list, &entry_size),
                    _ => false,
                },
                .extended_cue_list => |list| switch (list.list_type) {
                    .hot_cues => out.hot_cues_extended == null,
                    .memory_cues => out.memory_cues_extended == null,
                    _ => false,
                },
                .extended_beat_grid => out.beats_extended == null,
                .waveform_detail => out.detail_mono == null,
                .waveform_color_detail => |w| out.color_detail == null and hasDefaultUnknown(w),
                .waveform_color_preview => |w| out.color_preview == null and hasDefaultUnknown(w),
                .song_structure => out.song_structure == null,
                else => false,
            };
            if (!placed) {
                try other.append(a, section);
                continue;
            }
            switch (section) {
                .path => seen_path = true,
                .extended_cue_list => |list| if (list.list_type == .hot_cues) {
                    out.hot_cues_extended = list.cues;
                } else {
                    out.memory_cues_extended = list.cues;
                },
                .extended_beat_grid => |grid| out.beats_extended = grid,
                .waveform_detail => |w| out.detail_mono = w.data,
                .waveform_color_detail => |w| out.color_detail = w.data,
                .waveform_color_preview => |w| out.color_preview = w.data,
                .song_structure => |ss| out.song_structure = ss,
                else => {},
            }
        }
        out.ext_other = other.items;
    }

    if (files.two_ex) |buf| {
        var other: std.ArrayList(Content) = .empty;
        var seen_path = false;
        for ((try parseImage(a, buf)).sections) |section| {
            const placed = switch (section) {
                .path => !seen_path,
                .waveform_3band_detail => out.band3_detail == null,
                .waveform_3band_preview => out.band3_preview == null,
                .waveform_3band_scales => out.band3_scales == null,
                else => false,
            };
            if (!placed) {
                try other.append(a, section);
                continue;
            }
            switch (section) {
                .path => seen_path = true,
                .waveform_3band_detail => |w| out.band3_detail = w.data,
                .waveform_3band_preview => |w| out.band3_preview = w.data,
                .waveform_3band_scales => |scales| out.band3_scales = scales.scales,
                else => {},
            }
        }
        out.two_ex_other = other.items;
    }

    if (entry_size) |size| out.cue_entry_header_size = size;
    return .{ .arena = arena, .analysis = out };
}

/// The seven waveform column groups of an ANLZ file plus the 3-band
/// auto-gain scales: the waveform half of an
/// [Analysis](#rekordlib.anlz.Analysis) build, with field names matching
/// [Analysis](#rekordlib.anlz.Analysis) one-to-one. Produced by
/// [buildColumnsFromPcm](#rekordlib.anlz.buildColumnsFromPcm) (byte-exact,
/// from decoded PCM) or
/// [buildColumnsFromBands](#rekordlib.anlz.buildColumnsFromBands)
/// (approximate, from foreign 3-band data), and copied by
/// [buildAnalysis](#rekordlib.anlz.buildAnalysis). All slices are owned by
/// the caller's allocator and freed by
/// [deinit](#rekordlib.anlz.WaveformColumns.deinit).
pub const WaveformColumns = struct {
    /// Fixed-width mono preview (`PWAV`, 400 columns).
    preview_mono: []WaveformPreviewColumn = &.{},
    /// Fixed-width tiny mono preview (`PWV2`, 100 columns).
    tiny_preview: []TinyWaveformPreviewColumn = &.{},
    /// Variable-width mono detail (`PWV3`, `ceil(samples/294)` columns).
    detail_mono: []WaveformPreviewColumn = &.{},
    /// Fixed-width color preview (`PWV4`, 1200 columns).
    color_preview: []WaveformColorPreviewColumn = &.{},
    /// Variable-width color detail (`PWV5`, `ceil(samples/294)` columns).
    color_detail: []WaveformColorDetailColumn = &.{},
    /// Fixed-width 3-band preview (`PWV6`, 1200 columns).
    band3_preview: []Waveform3BandColumn = &.{},
    /// Variable-width 3-band detail (`PWV7`, `ceil(samples/294)` columns).
    band3_detail: []Waveform3BandColumn = &.{},
    /// 3-band auto-gain scales (`PWVC`), in hundredths.
    band3_scales: [3]u16 = .{ 100, 100, 100 },

    pub fn deinit(columns: *WaveformColumns, alloc: std.mem.Allocator) void {
        alloc.free(columns.preview_mono);
        alloc.free(columns.tiny_preview);
        alloc.free(columns.detail_mono);
        alloc.free(columns.color_preview);
        alloc.free(columns.color_detail);
        alloc.free(columns.band3_preview);
        alloc.free(columns.band3_detail);
    }
};

/// Frees the comment payloads of the extended cues built by
/// [buildCues](#rekordlib.anlz.buildCues).
fn freeExtendedCues(alloc: std.mem.Allocator, cues: []const ExtendedCue) void {
    for (cues) |cue| alloc.free(cue.comment.raw);
}

/// The cue lists of [buildCues](#rekordlib.anlz.buildCues): hot and
/// memory cues apart, each in its plain and its extended form.
pub const CueLists = struct {
    hot: []Cue = &.{},
    memory: []Cue = &.{},
    hot_extended: []ExtendedCue = &.{},
    memory_extended: []ExtendedCue = &.{},

    pub fn deinit(lists: *CueLists, alloc: std.mem.Allocator) void {
        freeExtendedCues(alloc, lists.hot_extended);
        freeExtendedCues(alloc, lists.memory_extended);
        alloc.free(lists.hot);
        alloc.free(lists.memory);
        alloc.free(lists.hot_extended);
        alloc.free(lists.memory_extended);
    }
};

/// Converts a sample offset to milliseconds at `sample_rate`, rounded;
/// zero when `sample_rate` is zero.
fn samplesToMs(samples: f64, sample_rate: u32) u32 {
    if (sample_rate == 0) return 0;
    const rate: f64 = @floatFromInt(sample_rate);
    return std.math.lossyCast(u32, @round(samples / rate * 1000.0));
}

/// Rounds `bpm` to centi-BPM, saturating at the `u16` format ceiling of
/// 655.35 BPM; non-finite or non-positive values become zero.
fn centiBpm(bpm: f64) u16 {
    if (std.math.isFinite(bpm) and bpm > 0.0) {
        const centis = std.math.lossyCast(u64, @round(bpm * 100.0));
        return @intCast(@min(centis, std.math.maxInt(u16)));
    }
    return 0;
}

/// Maps a (possibly negative) global beat index to its 1-4 position in the
/// bar: `@mod` is the Euclidean remainder, so a grid starting at beat -4
/// still places the first bar downbeat at position 1.
fn barPosition(global_beat: i64) u16 {
    return @intCast(@mod(global_beat - 1, 4) + 1);
}

/// Expands a sparse marker beatgrid into one `Beat` per beat, assuming
/// **constant tempo between markers** (linear interpolation of sample
/// offsets). Markers need not be sorted (they are sorted first; the wire
/// grid requires ascending offsets) and markers sharing a sample offset
/// are skipped. `tempo` seeds [Beat](#rekordlib.anlz.Beat).`tempo` (see
/// [PerformanceData](#rekordlib.anlz.PerformanceData).`tempo`).
/// No beat is emitted before the track start or past `sample_count`, and
/// none at or past the final marker — the tempo beyond it is unknown, so
/// it only ends the last segment.
pub fn expandBeatgrid(
    alloc: std.mem.Allocator,
    markers: []const BeatMarker,
    sample_rate: u32,
    tempo: ?f64,
    sample_count: u64,
) BuildError![]Beat {
    if (markers.len == 0 or sample_rate == 0) return &.{};

    const sorted = try alloc.dupe(BeatMarker, markers);
    defer alloc.free(sorted);
    std.mem.sort(BeatMarker, sorted, {}, struct {
        fn lessThan(_: void, a: BeatMarker, b: BeatMarker) bool {
            return a.sample_offset < b.sample_offset;
        }
    }.lessThan);

    const rate: f64 = @floatFromInt(sample_rate);
    const limit: f64 = @floatFromInt(sample_count);
    var beats: std.ArrayList(Beat) = .empty;
    errdefer beats.deinit(alloc);

    for (sorted[0 .. sorted.len - 1], sorted[1..]) |a, b| {
        const index_a: i64 = a.index;
        const beat_span: i64 = @max(@as(i64, b.index) - index_a, 1);
        const span: f64 = @floatFromInt(beat_span);
        const samples_per_beat = (b.sample_offset - a.sample_offset) / span;
        if (samples_per_beat <= 0.0) continue;

        const local_bpm = 60.0 * rate / samples_per_beat;
        const centi = centiBpm(tempo orelse local_bpm);
        const ms_per_beat = samples_per_beat / rate * 1000.0;
        const start_ms = a.sample_offset / rate * 1000.0;
        for (0..@intCast(beat_span)) |k| {
            const offset = a.sample_offset + @as(f64, @floatFromInt(k)) * samples_per_beat;
            if (offset < 0.0) continue;
            if (offset > limit) break;
            try beats.append(alloc, .{
                .beat_number = barPosition(index_a + @as(i64, @intCast(k))),
                .tempo = centi,
                .time = std.math.lossyCast(u32, @round(start_ms + @as(f64, @floatFromInt(k)) * ms_per_beat)),
            });
        }
    }
    return beats.toOwnedSlice(alloc);
}

/// The PWV7 envelope replay over the stats grid. The analyzer reseeds at
/// each column's first record minus W and samples at its last record, the
/// recursion being `env = x if x ≥ env else (1−α)·x + α·env` per record;
/// the column-grid form runs the same recursion once per column with the
/// constants converted from the record grid (294 samples per column /
/// 44.1 per record = 20/3 records per column): α per column =
/// α per record ^ 20/3, and the 300/200/100-record windows are exactly
/// 45/30/15 columns.
fn statsEnvelopeAt(vals: []const [3]u16, band: usize, col: usize, win: usize, alpha: f64) f64 {
    const seed: i64 = @as(i64, @intCast(col)) - @as(i64, @intCast(win));
    var env: f64 = if (seed >= 0) @floatFromInt(vals[@intCast(seed)][band]) else 0.0;
    var j = seed + 1;
    while (j <= col) : (j += 1) {
        const x: f64 = if (j >= 0) @floatFromInt(vals[@intCast(j)][band]) else 0.0;
        env = if (x >= env) x else (1.0 - alpha) * x + alpha * env;
    }
    return env;
}

/// Builds the seven waveform column groups from a single 150 Hz 3-band
/// detail vector. This is the route for callers holding foreign waveform
/// data (e.g. an Engine overview resampled to
/// [detail_hz](#rekordlib.anlz.detail_hz)), not decoded audio;
/// [buildColumnsFromPcm](#rekordlib.anlz.buildColumnsFromPcm) is that
/// route, byte-exact. The input must be sampled at exactly
/// [detail_hz](#rekordlib.anlz.detail_hz): the detail sections track the
/// input columns one-to-one, so if the rate differs, every output
/// waveform silently stretches or squashes;
/// `detailExtents` and
/// `previewExtents` report the target
/// shape. Band energies map onto the analyzer's s16 record peaks as
/// `value · 128`. What band data cannot supply is proxied per group, as
/// documented at each group's site in the body. Digital silence encodes
/// as [Silence](#rekordlib.anlz.Silence) documents. Empty `bands` produce
/// empty sections.
pub fn buildColumnsFromBands(
    alloc: std.mem.Allocator,
    bands: []const Band,
) BuildError!WaveformColumns {
    if (bands.len == 0) return .{};

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const n = bands.len;

    // The domain mapping: 0-255 energies onto the s16 record peaks
    // (255 → 32640, full scale through the quantizers). `peaks` carries
    // the mono peak proxy — `Band.peak` when supplied, the band max
    // otherwise.
    const vals = try a.alloc([3]u16, n);
    const peaks = try a.alloc(u16, n);
    for (bands, 0..) |band, i| {
        vals[i] = .{ @as(u16, band.low) * 128, @as(u16, band.mid) * 128, @as(u16, band.high) * 128 };
        const p: u8 = if (band.peak != 0) band.peak else @max(@max(band.low, band.mid), band.high);
        peaks[i] = @as(u16, p) * 128;
    }
    var track_peak: u16 = 0;
    for (peaks) |p| track_peak = @max(track_peak, p);

    const scales = try bandScalesAndPreview(a, vals, 150);

    var out: WaveformColumns = .{ .band3_scales = scales.scale_u16 };
    errdefer out.deinit(alloc);
    out.color_preview = try alloc.alloc(WaveformColorPreviewColumn, color_preview_columns);
    for (out.color_preview) |*col| col.* = .{}; // empty spans keep zeros
    out.color_detail = try alloc.alloc(WaveformColorDetailColumn, n);
    out.band3_preview = try alloc.alloc(Waveform3BandColumn, color_preview_columns);
    out.band3_detail = try alloc.alloc(Waveform3BandColumn, n);
    out.preview_mono = try alloc.alloc(WaveformPreviewColumn, mono_preview_columns);
    out.tiny_preview = try alloc.alloc(TinyWaveformPreviewColumn, tiny_preview_columns);
    out.detail_mono = try alloc.alloc(WaveformPreviewColumn, n);

    // The analyzer's PWV7 constants converted to the column grid.
    const rec_per_col: f64 = 20.0 / 3.0;
    const alphas = [3]f64{
        std.math.pow(f64, 0.99, rec_per_col),
        std.math.pow(f64, 0.98, rec_per_col),
        std.math.pow(f64, 0.97, rec_per_col),
    };
    const windows = [3]usize{ 45, 30, 15 };

    for (0..n) |c| {
        // PWV3: the mono height law and the whiteness ratio ladder.
        out.detail_mono[c] = .{
            .height = detailHeightCode(peaks[c], track_peak),
            .whiteness = whitenessRatio(vals[c][0], peaks[c]),
        };
        // PWV5: the share-law colors over the low-widened bands, the same
        // height law underneath.
        var redw: u16 = 0;
        const rlo = if (c >= 2) c - 2 else 0;
        const rhi = @min(c + 2, n - 1);
        var k = rlo;
        while (k <= rhi) : (k += 1) redw = @max(redw, vals[k][0]);
        const codes = pwv5Colors(redw, vals[c][1], vals[c][2]);
        out.color_detail[c] = .{
            .red = codes.red,
            .green = codes.green,
            .blue = codes.blue,
            .height = detailHeightCode(peaks[c], track_peak),
        };
        // PWV7: the envelope replay through the linear (low/mid) and
        // cosine (high) quantizers.
        out.band3_detail[c] = .{
            .energy_low = pwv7QuantLinear(@floatCast(statsEnvelopeAt(
                vals,
                0,
                c,
                windows[0],
                alphas[0],
            )), scales.scale_u16[0]),
            .energy_mid = pwv7QuantLinear(@floatCast(statsEnvelopeAt(
                vals,
                1,
                c,
                windows[1],
                alphas[1],
            )), scales.scale_u16[1]),
            .energy_high = pwv7QuantQuadratic(@floatCast(statsEnvelopeAt(
                vals,
                2,
                c,
                windows[2],
                alphas[2],
            )), scales.scale_u16[2]),
        };
    }

    // PWV6 from the shared scale derivation; wire order low/mid/high.
    for (0..color_preview_columns) |j| {
        out.band3_preview[j] = .{
            .energy_low = scales.pwv6[j][0],
            .energy_mid = scales.pwv6[j][1],
            .energy_high = scales.pwv6[j][2],
        };
    }

    // PWV4: per-span maxima of the mono peak, the low band (the LPF400
    // proxy), and the share-weighted bands, the low share widened ±2
    // columns as the analyzer's ±12-record LOW window.
    {
        const share = try a.alloc([3]u16, n);
        for (bands, 0..) |band, i| {
            const energies = [3]u8{ band.low, band.mid, band.high };
            const sum: u32 = @as(u32, band.low) + band.mid + band.high;
            for (energies, 0..) |e, b| share[i][b] = if (sum == 0) 0 else @intCast(@as(u64, e) * e * 128 / sum);
        }
        for (0..color_preview_columns) |j| {
            const rs = spanStartOf(n, j, color_preview_columns);
            const re = spanEndOf(n, j, color_preview_columns);
            if (re < rs) continue; // empty span: zeros, as the analyzer leaves them
            var mono_max: u16 = 0;
            var low_max: u16 = 0;
            var mid_share: u16 = 0;
            var high_share: u16 = 0;
            for (rs..re + 1) |c| {
                mono_max = @max(mono_max, peaks[c]);
                low_max = @max(low_max, vals[c][0]);
                mid_share = @max(mid_share, share[c][1]);
                high_share = @max(high_share, share[c][2]);
            }
            var low_share: u16 = 0;
            const wlo = if (rs >= 2) rs - 2 else 0;
            const whi = @min(re + 2, n - 1);
            var c2 = wlo;
            while (c2 <= whi) : (c2 += 1) low_share = @max(low_share, share[c2][0]);
            const top: u8 = @intCast(mono_max / 256);
            out.color_preview[j] = .{
                .mono_max = top,
                .mono_min = @truncate(@as(u16, 256) -% top),
                .energy_low_wide = @intCast(low_max / 256),
                .energy_low = @intCast(low_share / 256),
                .energy_mid = @intCast(mid_share / 256),
                .energy_high = @intCast(high_share / 256),
            };
        }
    }

    // PWAV: the height ladder over a span-mean level, calibrated so the
    // loudest span reaches the fixtures' AGC ceiling (23); the class bits
    // from the band dB codes.
    {
        // Between pwav_ladder[20] and [21], clear of both boundaries.
        const pwav_target: f32 = 35000;
        var levels: [mono_preview_columns]f32 = @splat(0);
        var max_level: f32 = 0;
        for (0..mono_preview_columns) |j| {
            const rs = spanStartOf(n, j, mono_preview_columns);
            const re = spanEndOf(n, j, mono_preview_columns);
            if (re < rs) continue;
            var sum: f64 = 0;
            for (rs..re + 1) |c| sum += @floatFromInt(peaks[c]);
            levels[j] = @floatCast(sum / @as(f64, @floatFromInt(re + 1 - rs)));
            max_level = @max(max_level, levels[j]);
        }
        const cal: f32 = if (max_level > 0) pwav_target / max_level else 0;
        for (0..mono_preview_columns) |j| {
            const rs = spanStartOf(n, j, mono_preview_columns);
            const re = spanEndOf(n, j, mono_preview_columns);
            var band_max = [3]u16{ 0, 0, 0 };
            if (re >= rs) {
                for (rs..re + 1) |c| {
                    for (0..3) |b| band_max[b] = @max(band_max[b], vals[c][b]);
                }
            }
            out.preview_mono[j] = .{
                .height = @intCast(pwavLadder(levels[j] * cal)),
                .whiteness = pwavClass(
                    dbcode(@as(f32, @floatFromInt(band_max[0])) * 0.5),
                    dbcode(@as(f32, @floatFromInt(band_max[1])) * 0.25),
                    dbcode(@as(f32, @floatFromInt(band_max[2]))),
                ),
            };
        }
    }

    // PWV2: its ladder over the span max of the low band, calibrated to 13
    // at the loudest span; a zero accumulator encodes 1 (2 when the mid
    // band is nonzero), the analyzer's band-2 tiebreak.
    {
        const acc = try a.alloc(u16, tiny_preview_columns);
        const mid_max = try a.alloc(u16, tiny_preview_columns);
        @memset(acc, 0);
        @memset(mid_max, 0);
        var max_acc: u16 = 0;
        for (0..tiny_preview_columns) |j| {
            const rs = spanStartOf(n, j, tiny_preview_columns);
            const re = spanEndOf(n, j, tiny_preview_columns);
            if (re < rs) continue;
            for (rs..re + 1) |c| {
                acc[j] = @max(acc[j], vals[c][0]);
                mid_max[j] = @max(mid_max[j], vals[c][1]);
            }
            max_acc = @max(max_acc, acc[j]);
        }
        const cal: f64 = if (max_acc > 0) 15000.0 / @as(f64, @floatFromInt(max_acc)) else 0;
        for (0..tiny_preview_columns) |j| {
            const v: i64 = @intFromFloat(@trunc(@as(f64, @floatFromInt(acc[j])) * cal));
            const code: i64 = if (v == 0) (if (mid_max[j] != 0) 2 else 1) else pwv2LadderVal(v);
            out.tiny_preview[j] = .{ .height = @intCast(code) };
        }
    }

    return out;
}

/// Builds the plain (`PCOB`) and extended (`PCO2`) cue lists from one set
/// of cues, hot cues (`hot_cue != 0`) and memory cues each in their own
/// list as Rekordbox files them, in input order. Memory-cue colors default
/// to [ColorIndex](#rekordlib.util.ColorIndex).none and hot-cue palette
/// indices to zero (the RGBA→palette mapping is a known gap). A point
/// cue's loop time is the `0xFFFF_FFFF` sentinel.
pub fn buildCues(alloc: std.mem.Allocator, cues: []const CueInput, sample_rate: u32) BuildError!CueLists {
    var hot_count: usize = 0;
    for (cues) |cue| {
        if (cue.hot_cue != 0) hot_count += 1;
    }
    const memory_count = cues.len - hot_count;

    var lists: CueLists = .{};
    var hot_built: usize = 0;
    var memory_built: usize = 0;
    errdefer {
        freeExtendedCues(alloc, lists.hot_extended[0..hot_built]);
        freeExtendedCues(alloc, lists.memory_extended[0..memory_built]);
        alloc.free(lists.hot);
        alloc.free(lists.memory);
        alloc.free(lists.hot_extended);
        alloc.free(lists.memory_extended);
    }
    lists.hot = try alloc.alloc(Cue, hot_count);
    lists.memory = try alloc.alloc(Cue, memory_count);
    lists.hot_extended = try alloc.alloc(ExtendedCue, hot_count);
    lists.memory_extended = try alloc.alloc(ExtendedCue, memory_count);

    for (cues) |*in| {
        const is_hot = in.hot_cue != 0;
        const cue_type: CueType = if (in.loop_end != null) .loop else .point;
        const time = samplesToMs(in.sample_offset, sample_rate);
        const loop_time = if (in.loop_end) |end| samplesToMs(end, sample_rate) else 0xFFFF_FFFF;
        const built = if (is_hot) &hot_built else &memory_built;
        const plain = if (is_hot) lists.hot else lists.memory;
        const extended = if (is_hot) lists.hot_extended else lists.memory_extended;
        plain[built.*] = .{
            .hot_cue = in.hot_cue,
            .cue_type = cue_type,
            .time = time,
            .loop_time = loop_time,
        };
        extended[built.*] = .{
            .hot_cue = in.hot_cue,
            .cue_type = cue_type,
            .time = time,
            .loop_time = loop_time,
            .comment = try LenPrefixedWideString.fromUtf8(alloc, in.label),
            .hot_cue_color_rgb = in.rgb,
        };
        built.* += 1;
    }
    return lists;
}

/// Assembles a complete [Analysis](#rekordlib.anlz.Analysis) from
/// format-agnostic performance data and a waveform column set: the single
/// composition entry point. The beatgrid is densified by
/// [expandBeatgrid](#rekordlib.anlz.expandBeatgrid), `pd.main_cue` is
/// prepended to `pd.cues` as a colorless memory point cue before
/// [buildCues](#rekordlib.anlz.buildCues) sees one list, and the seven
/// waveform column groups are copied, so `waveforms` stays the caller's
/// (see [WaveformColumns](#rekordlib.anlz.WaveformColumns) for how to
/// produce them). An empty beat grid, mono preview or tiny preview
/// leaves its section out; the other waveform sections are written even
/// when empty, as a default `WaveformColumns{}` has them. With any cue,
/// the hot and the memory lists are both written, one of them possibly
/// empty; without cues there are no cue sections. The result owns
/// everything it reaches, in an arena on `alloc`.
pub fn buildAnalysis(
    alloc: std.mem.Allocator,
    pd: PerformanceData,
    waveforms: *const WaveformColumns,
) (BuildError || error{BeatgridMismatch})!AnalysisRecord {
    if (pd.analyzed_beatgrid) |grid| {
        if (grid.micros.len != grid.beats.len) return error.BeatgridMismatch;
    }
    const arena = try alloc.create(std.heap.ArenaAllocator);
    errdefer alloc.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();

    const beats = if (pd.analyzed_beatgrid) |grid|
        try a.dupe(Beat, grid.beats)
    else
        try expandBeatgrid(a, pd.beatgrid, pd.sample_rate, pd.tempo, pd.sample_count);
    const beats_extended: ?ExtendedBeatGrid = if (pd.analyzed_beatgrid) |grid|
        if (beats.len > 0) .{
            .first = beats[0],
            .last = beats[beats.len - 1],
            .checksum = beatChecksum(beats),
            .micros = try a.dupe(u16, grid.micros),
        } else null
    else
        null;

    const lists = if (pd.main_cue) |main_cue| blk: {
        const head = [1]CueInput{.{ .sample_offset = main_cue }};
        const combined = try std.mem.concat(alloc, CueInput, &.{ &head, pd.cues });
        defer alloc.free(combined);
        break :blk try buildCues(a, combined, pd.sample_rate);
    } else try buildCues(a, pd.cues, pd.sample_rate);
    const has_cues = lists.hot.len + lists.memory.len > 0;

    return .{ .arena = arena, .analysis = .{
        .beats = if (beats.len > 0) beats else null,
        .beats_extended = beats_extended,
        .hot_cues = if (has_cues) lists.hot else null,
        .memory_cues = if (has_cues) lists.memory else null,
        .hot_cues_extended = if (has_cues) lists.hot_extended else null,
        .memory_cues_extended = if (has_cues) lists.memory_extended else null,
        .preview_mono = if (waveforms.preview_mono.len > 0)
            try a.dupe(WaveformPreviewColumn, waveforms.preview_mono)
        else
            null,
        .tiny_preview = if (waveforms.tiny_preview.len > 0)
            try a.dupe(TinyWaveformPreviewColumn, waveforms.tiny_preview)
        else
            null,
        .detail_mono = try a.dupe(WaveformPreviewColumn, waveforms.detail_mono),
        .color_preview = try a.dupe(WaveformColorPreviewColumn, waveforms.color_preview),
        .color_detail = try a.dupe(WaveformColorDetailColumn, waveforms.color_detail),
        .band3_preview = try a.dupe(Waveform3BandColumn, waveforms.band3_preview),
        .band3_detail = try a.dupe(Waveform3BandColumn, waveforms.band3_detail),
        .band3_scales = waveforms.band3_scales,
    } };
}

// ---------------------------------------------------------------------------
// PCM analysis route
// ---------------------------------------------------------------------------

/// Error of [buildColumnsFromPcm](#rekordlib.anlz.buildColumnsFromPcm):
/// an allocation failed, or the two channels differ in length — planar
/// slices of unequal length, or an interleaved buffer with an odd sample
/// count (`ChannelMismatch`).
pub const AnalyzeError = error{ OutOfMemory, ChannelMismatch };

/// Raw decoded PCM input: f32 samples in [−1, 1) (NaN/inf are a contract
/// violation — the analyzer's saturating casts assume finite samples) at
/// 44 100 Hz, the only rate Rekordbox's analysis supports. This library
/// doesn't resample or decode. `planar` hands the two channels over,
/// `interleaved` (frame order L R L R …, even length) deinterleaves on
/// the fly, and `mono` is duplicated to both channels — Rekordbox's
/// decode path always delivers stereo.
pub const PcmInput = union(enum) {
    planar: struct { left: []const f32, right: []const f32 },
    interleaved: []const f32,
    mono: []const f32,
};

// ---------------------------------------------------------------------------
// Numerics
// ---------------------------------------------------------------------------

/// Pairwise summation (128-sample blocks split in half, 8-accumulator
/// unroll). The association order is observable at truncation boundaries
/// downstream, so the exact order matters.
fn npSum(a: []const f64) f64 {
    const n = a.len;
    if (n < 8) {
        var res: f64 = 0.0;
        for (a) |v| res += v;
        return res;
    }
    if (n <= 128) {
        var r = [8]f64{ a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7] };
        var i: usize = 8;
        const lim = n - (n % 8);
        while (i < lim) : (i += 8) {
            r[0] += a[i];
            r[1] += a[i + 1];
            r[2] += a[i + 2];
            r[3] += a[i + 3];
            r[4] += a[i + 4];
            r[5] += a[i + 5];
            r[6] += a[i + 6];
            r[7] += a[i + 7];
        }
        var res: f64 = ((r[0] + r[1]) + (r[2] + r[3])) + ((r[4] + r[5]) + (r[6] + r[7]));
        while (i < n) : (i += 1) res += a[i];
        return res;
    }
    var n2 = n / 2;
    n2 -= n2 % 8;
    return npSum(a[0..n2]) + npSum(a[n2..]);
}

/// Record-write saturation: `trunc(v·32768)`, with v ≥ 1 → 0x7fff and
/// v < −1 → 0x8000.
fn sat16(v: f64) i16 {
    if (v >= 1.0) return 32767;
    if (v < -1.0) return -32768;
    return @intFromFloat(@trunc(v * 32768.0));
}

/// `sat16` for the non-negative |window max| record fields.
fn sat16u(v: f64) u16 {
    return @intCast(sat16(v));
}

/// One direct-form-II-transposed biquad in float64; the exact operation
/// order (`y = b0·x + z0; z0 = (z1 + b1·x) − a1·y; z1 = b2·x − a2·y`)
/// is part of the bit-exact contract.
const Biquad = struct {
    b0: f64,
    b1: f64,
    b2: f64,
    a1: f64,
    a2: f64,
    z0: f64 = 0.0,
    z1: f64 = 0.0,

    fn proc(q: *Biquad, x: f64) f64 {
        const y = q.b0 * x + q.z0;
        q.z0 = (q.z1 + q.b1 * x) - q.a1 * y;
        q.z1 = q.b2 * x - q.a2 * y;
        return y;
    }
};

const fs: f64 = 44100.0;
/// Q = 1/√2 — the stored literal, one ulp below `sqrt(2)/2`.
const inv_sqrt2: f64 = 0.70710678118654746;
/// 31.488/32767², the coded height constant.
const height_c: f64 = 2.9327451233027466e-08;

/// RBJ lowpass, Q = 1/√2.
fn cookLpf(fc: f64) Biquad {
    const w0 = 2.0 * std.math.pi * fc / fs;
    const s = @sin(w0);
    const c = @cos(w0);
    const a = s * inv_sqrt2;
    const d = 1.0 / (1.0 + a);
    const b0 = (1.0 - c) * 0.5 * d;
    return .{ .b0 = b0, .b1 = 2.0 * b0, .b2 = b0, .a1 = -2.0 * c * d, .a2 = (1.0 - a) * d };
}

/// RBJ highpass, Q = 1/√2.
fn cookHpf(fc: f64) Biquad {
    const w0 = 2.0 * std.math.pi * fc / fs;
    const s = @sin(w0);
    const c = @cos(w0);
    const a = s * inv_sqrt2;
    const d = 1.0 / (1.0 + a);
    const b0 = (1.0 + c) * 0.5 * d;
    return .{ .b0 = b0, .b1 = -2.0 * b0, .b2 = b0, .a1 = -2.0 * c * d, .a2 = (1.0 - a) * d };
}

/// LPF@150 in bilinear/tan form: fc from tan(π·150/fs), not sin/cos.
fn cookLpf150Tan() Biquad {
    const t = @tan(std.math.pi * 150.0 / fs);
    const d = 1.0 / (t * @sqrt(2.0) + 1.0 + t * t);
    const b0 = t * t * d;
    return .{
        .b0 = b0,
        .b1 = 2.0 * b0,
        .b2 = b0,
        .a1 = (2.0 * t * t - 2.0) * d,
        .a2 = (1.0 - @sqrt(2.0) * t + t * t) * d,
    };
}

/// ceil(a/b) for non-negative integers.
fn ceilDiv(a: usize, b: usize) usize {
    if (b == 0) return 0;
    return (a + b - 1) / b;
}

/// The PWV7 b0/b1 quantizer of
/// `pwv7BandLinear`'s law, on the
/// fractional f32 envelope: the engine's envelope decays between record
/// values, so it needs the untruncated input.
fn pwv7QuantLinear(env: f32, scale_hundredths: u16) u8 {
    const scale: f32 = @as(f32, @floatFromInt(scale_hundredths)) * 0.01;
    const v = env * (1.0 / 32768.0) * scale * 128.0;
    const i: u32 = @intFromFloat(v);
    return @truncate(i);
}

/// The PWV7 b2 transform of
/// `pwv7BandQuadratic`'s law, on the
/// fractional f32 envelope.
fn pwv7QuantQuadratic(env: f32, scale_hundredths: u16) u8 {
    const scale: f32 = @as(f32, @floatFromInt(scale_hundredths)) * 0.01;
    const arg: f64 = @as(f64, env * (1.0 / 32768.0)) * std.math.pi;
    const v: f64 = (64.0 - @cos(arg) * 64.0) * @as(f64, scale);
    const i: u32 = @intFromFloat(@max(v, 0.0));
    return @truncate(i);
}

// ---------------------------------------------------------------------------
// WaveCreator: PWV4/PWV5/PWV6/PWV7 record bank and finalizers
// ---------------------------------------------------------------------------

/// The per-millisecond record bank. Record r covers samples
/// [starts[r], starts[r+1]) of the track.
const Rec = struct {
    /// PWV7: per-band window |max|, sat16.
    b: [3]u16 = .{ 0, 0, 0 },
    /// Signed window max/min of the mono mix, sat16.
    mmax: i16 = 0,
    mmin: i16 = 0,
    /// PWV5: per-band window |max|, sat16.
    red: u16 = 0,
    green: u16 = 0,
    blue: u16 = 0,
    /// PWV4: LPF400 window |max|, then the share-weighted band peaks
    /// `sat16(cnt_k · peak_k / win)` over the raw pre-sat16 signals.
    w400: u16 = 0,
    s3: i16 = 0,
    s4: i16 = 0,
    s5: i16 = 0,
};

/// Accumulators of the currently open record window.
const RecAcc = struct {
    mmax: f64 = -std.math.inf(f64),
    mmin: f64 = std.math.inf(f64),
    w7b0: f64 = 0,
    w7b1: f64 = 0,
    w7b2: f64 = 0,
    wred: f64 = 0,
    wgreen: f64 = 0,
    wblue: f64 = 0,
    ww400: f64 = 0,
    raw_lo: f64 = 0,
    raw_mi: f64 = 0,
    raw_hi: f64 = 0,
    cnt_l: i64 = 0,
    cnt_m: i64 = 0,
    cnt_h: i64 = 0,
};

/// Record-window grid: starts[r] = min((441·r + 9)/10, n) — 44.1 samples
/// per record.
fn startsGrid(alloc: std.mem.Allocator, d: usize, n: usize) ![]usize {
    const starts = try alloc.alloc(usize, d + 1);
    for (starts, 0..) |*s, r| s.* = @min((441 * r + 9) / 10, n);
    return starts;
}

/// Flush-to-zero of denormals, mirroring the analyzer's SSE FTZ/DAZ mode.
fn ftz(x: f64) f64 {
    return if (@abs(x) < 2.2250738585072014e-308) 0.0 else x;
}

/// The PWV4 share-field store: a window peak at or above 1.0 stores
/// 0x7fff regardless of the count; otherwise
/// `trunc(cnt·peak/win·32768)` with no product clamp (cnt ≤ win and
/// peak < 1 keep the value under 32768).
fn shareSat(cnt: i64, peak: f64, win: f64) i16 {
    if (peak >= 1.0) return 32767;
    return @intFromFloat(@trunc(@as(f64, @floatFromInt(cnt)) * peak / win * 32768.0));
}

/// The float-path WaveCreator: `push` streams one sample through the
/// 18-biquad filterbank and folds it into the open record window;
/// `closeRecord` seals a window at each boundary; the finalizers below
/// consume the closed records.
const WaveCreator = struct {
    n: usize,
    d: usize,
    starts: []usize,
    recs: []Rec,
    acc: RecAcc = .{},
    open: usize = 0,

    // PWV7 bank: b0 = LPF300, b1 = HPF250∘LPF1200, b2 = HPF3000∘LPF9000.
    f_v7b0: Biquad,
    f_v7b1a: Biquad,
    f_v7b1b: Biquad,
    f_v7b2a: Biquad,
    f_v7b2b: Biquad,
    // PWV5 bank: red = LPF100, green = HPF300∘LPF3000, blue = HPF1500.
    f_red: Biquad,
    f_greena: Biquad,
    f_greenb: Biquad,
    f_blue: Biquad,
    // PWV4 bank: wide = LPF400, LOW = LPF200², MID = HPF200²∘LPF2000², HIGH = HPF2000².
    f_w400: Biquad,
    f_lowa: Biquad,
    f_lowb: Biquad,
    f_mida: Biquad,
    f_midb: Biquad,
    f_midc: Biquad,
    f_midd: Biquad,
    f_higha: Biquad,
    f_highb: Biquad,

    fn init(alloc: std.mem.Allocator, n: usize) !WaveCreator {
        const d = ceilDiv(n * 1000, 44100);
        return .{
            .n = n,
            .d = d,
            .starts = try startsGrid(alloc, d, n),
            .recs = try alloc.alloc(Rec, d),
            .f_v7b0 = cookLpf(300),
            .f_v7b1a = cookHpf(250),
            .f_v7b1b = cookLpf(1200),
            .f_v7b2a = cookHpf(3000),
            .f_v7b2b = cookLpf(9000),
            .f_red = cookLpf(100),
            .f_greena = cookHpf(300),
            .f_greenb = cookLpf(3000),
            .f_blue = cookHpf(1500),
            .f_w400 = cookLpf(400),
            .f_lowa = cookLpf(200),
            .f_lowb = cookLpf(200),
            .f_mida = cookHpf(200),
            .f_midb = cookHpf(200),
            .f_midc = cookLpf(2000),
            .f_midd = cookLpf(2000),
            .f_higha = cookHpf(2000),
            .f_highb = cookHpf(2000),
        };
    }

    fn push(w: *WaveCreator, mono: f64) void {
        const a = &w.acc;
        if (mono > a.mmax) a.mmax = mono;
        if (mono < a.mmin) a.mmin = mono;
        const v7b0 = w.f_v7b0.proc(mono);
        const v7b1 = w.f_v7b1b.proc(w.f_v7b1a.proc(mono));
        const v7b2 = w.f_v7b2b.proc(w.f_v7b2a.proc(mono));
        const red = w.f_red.proc(mono);
        const green = w.f_greenb.proc(w.f_greena.proc(mono));
        const blue = w.f_blue.proc(mono);
        const w400 = w.f_w400.proc(mono);
        a.w7b0 = @max(a.w7b0, @abs(v7b0));
        a.w7b1 = @max(a.w7b1, @abs(v7b1));
        a.w7b2 = @max(a.w7b2, @abs(v7b2));
        a.wred = @max(a.wred, @abs(red));
        a.wgreen = @max(a.wgreen, @abs(green));
        a.wblue = @max(a.wblue, @abs(blue));
        a.ww400 = @max(a.ww400, @abs(w400));
        // The analyzer's SSE runs FTZ/DAZ: denormal band samples flush to
        // zero, so decaying RBJ tails in digital silence tie at ±0 and the
        // tie order hands the count to LOW.
        const lo = ftz(w.f_lowb.proc(w.f_lowa.proc(mono)));
        const mi = ftz(w.f_midd.proc(w.f_midc.proc(w.f_midb.proc(w.f_mida.proc(mono)))));
        const hi = ftz(w.f_highb.proc(w.f_higha.proc(mono)));
        a.raw_lo = @max(a.raw_lo, @abs(lo));
        a.raw_mi = @max(a.raw_mi, @abs(mi));
        a.raw_hi = @max(a.raw_hi, @abs(hi));
        // Share counts: argmax over the SIGNED band samples, ties LOW > HIGH > MID.
        const m3 = @max(@max(lo, mi), hi);
        if (lo == m3) {
            a.cnt_l += 1;
        } else if (hi == m3) {
            a.cnt_h += 1;
        } else {
            a.cnt_m += 1;
        }
    }

    /// Seals record `r` from the accumulators and reopens the next window.
    fn closeRecord(w: *WaveCreator, r: usize) void {
        var mmax = w.acc.mmax;
        var mmin = w.acc.mmin;
        if (std.math.isNegativeInf(mmax)) {
            // Empty window: the zero-filled pad slot is its only content.
            mmax = 0.0;
            mmin = 0.0;
        } else if (r == w.d - 1) {
            // The final window extends one pad sample (0.0) past EOF.
            mmax = @max(mmax, 0.0);
            mmin = @min(mmin, 0.0);
        }
        const win: f64 = @floatFromInt(@max(w.starts[r + 1] - w.starts[r], 1));
        const a = &w.acc;
        w.recs[r] = .{
            .b = .{ sat16u(a.w7b0), sat16u(a.w7b1), sat16u(a.w7b2) },
            .mmax = sat16(mmax),
            .mmin = sat16(mmin),
            .red = sat16u(a.wred),
            .green = sat16u(a.wgreen),
            .blue = sat16u(a.wblue),
            .w400 = sat16u(a.ww400),
            .s3 = shareSat(a.cnt_l, a.raw_lo, win),
            .s4 = shareSat(a.cnt_m, a.raw_mi, win),
            .s5 = shareSat(a.cnt_h, a.raw_hi, win),
        };
        w.acc = .{};
        w.open = r + 1;
    }

    // ---- adaptive scales + PWV6 ----

    /// The derivation over the record bank (`per_second = 1000` records);
    /// `bandScalesAndPreview` carries the law.
    fn scalesAndPwv6(w: *const WaveCreator, alloc: std.mem.Allocator) !AdaptiveScales {
        const vals = try alloc.alloc([3]u16, w.d);
        defer alloc.free(vals);
        for (w.recs, 0..) |rec, i| vals[i] = rec.b;
        return bandScalesAndPreview(alloc, vals, 1000);
    }

    // ---- PWV7 ----

    /// Column c's value is the trailing-window attack/decay envelope on
    /// the record grid (α = 0.99/0.98/0.97, W = 300/200/100 records);
    /// `statsEnvelopeAt` documents the law.
    fn pwv7(w: *const WaveCreator, alloc: std.mem.Allocator, n_columns: usize, scale_u16: [3]u16) ![][3]u8 {
        const d = w.d;
        const out = try alloc.alloc([3]u8, n_columns);
        errdefer alloc.free(out);
        const alphas = [3]f64{ 0.99, 0.98, 0.97 };
        const windows = [3]i64{ 300, 200, 100 };
        const grid = try columnGrid(alloc, d, n_columns);
        defer {
            alloc.free(grid.r_f);
            alloc.free(grid.r_c);
        }
        for (0..3) |b| {
            const win = windows[b];
            const al = alphas[b];
            for (0..n_columns) |c| {
                const seed: i64 = grid.r_f[c] - win;
                var env: f64 = if (seed >= 0 and seed <= grid.r_c[c])
                    @floatFromInt(w.recs[@intCast(seed)].b[b])
                else
                    0.0;
                const width: i64 = grid.r_c[c] - grid.r_f[c] + win + 1;
                var j: i64 = 1;
                while (j < width) : (j += 1) {
                    const p = seed + j;
                    const xj: f64 = if (p >= 0 and p <= grid.r_c[c])
                        @floatFromInt(w.recs[@intCast(p)].b[b])
                    else
                        0.0;
                    env = if (xj >= env) xj else (1.0 - al) * xj + al * env;
                }
                // The envelope decay produces fractional values; the
                // quantizer takes their float32 image, not a value
                // truncated to the record grid.
                const env32: f32 = @floatCast(env);
                out[c][b] = if (b < 2)
                    pwv7QuantLinear(env32, scale_u16[b])
                else
                    pwv7QuantQuadratic(env32, scale_u16[b]);
            }
        }
        return out;
    }

    // ---- PWV5 ----

    /// Returns the big-endian PWV5 words (red<<13 | green<<10 | blue<<7 |
    /// h<<2). Red keeps a ±12-record sliding window over the column, green
    /// ±1, blue and the mono peak run inside [r_f, r_c]; the height
    /// normalizer P is the one-record-lagged column peak maximum.
    fn pwv5(w: *const WaveCreator, alloc: std.mem.Allocator, n_columns: usize) ![]u16 {
        const d = w.d;
        const out = try alloc.alloc(u16, n_columns);
        errdefer alloc.free(out);
        const peaks = try alloc.alloc(u16, n_columns); // min(max(|ch0|,|ch1|), 32767)
        defer alloc.free(peaks);
        const grid = try columnGrid(alloc, d, n_columns);
        defer {
            alloc.free(grid.r_f);
            alloc.free(grid.r_c);
        }

        var p5: u16 = 0;
        for (0..n_columns) |c| {
            var redw: u16 = 0;
            var greenw: u16 = 0;
            var blue: u16 = 0;
            var ch0: i16 = std.math.minInt(i16);
            var ch1: i16 = std.math.maxInt(i16);
            {
                const lo = clampToRecords(grid.r_f[c] - 12, d);
                const hi = clampToRecords(grid.r_c[c] + 12, d);
                var k: i64 = lo;
                while (k <= hi) : (k += 1) redw = @max(redw, w.recs[@intCast(k)].red);
            }
            {
                const lo = clampToRecords(grid.r_f[c] - 1, d);
                const hi = clampToRecords(grid.r_c[c] + 1, d);
                var k: i64 = lo;
                while (k <= hi) : (k += 1) greenw = @max(greenw, w.recs[@intCast(k)].green);
            }
            if (grid.r_c[c] >= grid.r_f[c]) {
                var k: i64 = grid.r_f[c];
                while (k <= grid.r_c[c]) : (k += 1) {
                    const rec = w.recs[@intCast(k)];
                    blue = @max(blue, rec.blue);
                    ch0 = @max(ch0, rec.mmax);
                    ch1 = @min(ch1, rec.mmin);
                }
            } else {
                // Single-degenerate column: the running maxima read as 0.
                ch0 = 0;
                ch1 = 0;
            }
            const codes = pwv5Colors(redw, greenw, blue);
            // The lagged normalizer: peak over [r_f, r_c-1], one record
            // behind the stores.
            var lag: u16 = 0;
            if (grid.r_c[c] > grid.r_f[c]) {
                var mx0: i16 = std.math.minInt(i16);
                var mn1: i16 = std.math.maxInt(i16);
                var k: i64 = grid.r_f[c];
                while (k < grid.r_c[c]) : (k += 1) {
                    mx0 = @max(mx0, w.recs[@intCast(k)].mmax);
                    mn1 = @min(mn1, w.recs[@intCast(k)].mmin);
                }
                lag = @intCast(@min(@max(@abs(mx0), @abs(mn1)), 32767));
            }
            p5 = @max(p5, lag);
            peaks[c] = @intCast(@min(@max(@abs(ch0), @abs(ch1)), 32767));
            out[c] = (@as(u16, codes.red) << 13) | (@as(u16, codes.green) << 10) |
                (@as(u16, codes.blue) << 7); // height bits filled in pass 2
        }
        for (0..n_columns) |c| {
            // h = trunc(u² · 31.488/32767²) with u = trunc(peak/P·32767),
            // deliberately not clamped before the &0x1f: with the lagged
            // P the ratio can exceed 1 and the excess wraps.
            var h: u16 = 0;
            if (p5 > 0) {
                const u = @trunc(@as(f64, @floatFromInt(peaks[c])) / @as(f64, @floatFromInt(p5)) * 32767.0);
                h = @truncate(@as(u64, @intFromFloat(@trunc(u * u * height_c))));
            }
            out[c] |= h << 2;
        }
        return out;
    }

    // ---- PWV4 ----

    /// The six PWV4 bytes per span: {monoMax, monoMin, LPF400peak,
    /// LOW·share, MID·share, HIGH·share}, each `(u8)(v/256)` of the
    /// span-aggregated record fields (LOW widens to [r-12, r+12], MID to
    /// [r-1, r+1] at span end).
    fn pwv4(w: *const WaveCreator, alloc: std.mem.Allocator) ![][6]u8 {
        const d = w.d;
        const out = try alloc.alloc([6]u8, 1200);
        errdefer alloc.free(out);
        @memset(std.mem.sliceAsBytes(out), 0);
        if (d == 0) return out;
        for (0..1200) |j| {
            const rs = spanStart(d, j);
            const re_ = spanEnd(d, j);
            if (re_ < rs) continue;
            var vals = [6]f64{ 0, 0, 0, 0, 0, 0 };
            var v0: i16 = std.math.minInt(i16);
            var v1: i16 = std.math.maxInt(i16);
            var v2: u16 = 0;
            var v5: i16 = std.math.minInt(i16);
            for (rs..re_ + 1) |k| {
                v0 = @max(v0, w.recs[k].mmax);
                v1 = @min(v1, w.recs[k].mmin);
                v2 = @max(v2, w.recs[k].w400);
                v5 = @max(v5, w.recs[k].s5);
            }
            vals[0] = @floatFromInt(v0);
            vals[1] = @floatFromInt(v1);
            vals[2] = @floatFromInt(v2);
            vals[5] = @floatFromInt(v5);
            {
                const lo = clampToRecords(@as(i64, @intCast(rs)) - 12, d);
                const hi = clampToRecords(@as(i64, @intCast(re_)) + 12, d);
                var v3: i16 = std.math.minInt(i16);
                var k: i64 = lo;
                while (k <= hi) : (k += 1) v3 = @max(v3, w.recs[@intCast(k)].s3);
                vals[3] = @floatFromInt(v3);
            }
            {
                const lo = clampToRecords(@as(i64, @intCast(rs)) - 1, d);
                const hi = clampToRecords(@as(i64, @intCast(re_)) + 1, d);
                var v4: i16 = std.math.minInt(i16);
                var k: i64 = lo;
                while (k <= hi) : (k += 1) v4 = @max(v4, w.recs[@intCast(k)].s4);
                vals[4] = @floatFromInt(v4);
            }
            for (0..6) |f| out[j][f] = @intCast(@as(i64, @intFromFloat(@trunc(vals[f] / 256.0))) & 0xFF);
        }
        return out;
    }
};

/// First/last record of detail column c: r_c = min(ceil(D·(c+1)/N) − 1,
/// D−1), r_f = min(ceil(D·c/N), D).
const ColumnGrid = struct { r_f: []i64, r_c: []i64 };

fn columnGrid(alloc: std.mem.Allocator, d: usize, n_columns: usize) !ColumnGrid {
    const r_f = try alloc.alloc(i64, n_columns);
    errdefer alloc.free(r_f);
    const r_c = try alloc.alloc(i64, n_columns);
    for (0..n_columns) |c| {
        r_c[c] = @min(@as(i64, @intCast(ceilDiv(d * (c + 1), n_columns))) - 1, @as(i64, @intCast(d)) - 1);
        r_f[c] = @min(@as(i64, @intCast(ceilDiv(d * c, n_columns))), @as(i64, @intCast(d)));
    }
    return .{ .r_f = r_f, .r_c = r_c };
}

/// First column of preview span `j` of `size` over a `d`-long grid, on the
/// Bresenham partition the analyzer's own span helpers use; spans tile the
/// grid (`spanEndOf` is inclusive).
fn spanStartOf(d: usize, j: usize, size: usize) usize {
    if (j == 0) return 0;
    return spanEndOf(d, j - 1, size) + 1;
}

/// Last column of preview span `j` of `size`:
/// `min(ceil(d·(j+1)/size) − 1, d − 1)`; empty spans (possible once
/// `d < size`) end before their start.
fn spanEndOf(d: usize, j: usize, size: usize) usize {
    if (d == 0) return 0;
    return @min(ceilDiv(d * (j + 1), size) - 1, d - 1);
}

/// The 1200-span PWAV/PWV4/PWV6 grid over the per-millisecond record bank.
fn spanStart(d: usize, j: usize) usize {
    return spanStartOf(d, j, 1200);
}

fn spanEnd(d: usize, j: usize) usize {
    return spanEndOf(d, j, 1200);
}

/// The adaptive per-band scales and the PWV6 preview bytes, computed over
/// a band-peak bank on either grid the library drives: the WaveCreator's
/// per-millisecond records (`per_second = 1000`) or the stats route's
/// 150 Hz columns (`per_second = 150`). Rekordbox's own derivation:
/// per-span band averages extended by trailing 1 s / ⅔ s /
/// ⅓ s windows (zero-filled before the start), band-balance weights w_k
/// plus a span-max gain g, per-band peak caps, the [0.8, lim] clamps — and
/// PWV6's bytes `(u8)(clamp(w_k) · avg / 256)`.
const AdaptiveScales = struct {
    /// Per-band scale as u16·100 (the PWV7 quantizer's format).
    scale_u16: [3]u16,
    /// The 1200 PWV6 columns.
    pwv6: [1200][3]u8,
};

fn bandScalesAndPreview(alloc: std.mem.Allocator, vals: []const [3]u16, per_second: usize) std.mem.Allocator.Error!AdaptiveScales {
    const d = vals.len;
    var vmax: u16 = 0;
    for (vals) |v| {
        for (v) |x| vmax = @max(vmax, x);
    }
    if (d == 0 or vmax == 0) {
        // All-silence track: the scales stay at the ctor init (100 → 1.0)
        // and PWV6 is all zero.
        return .{ .scale_u16 = .{ 100, 100, 100 }, .pwv6 = @splat(.{ 0, 0, 0 }) };
    }
    const s_sec = d / per_second;
    const widths = [3]usize{ s_sec, (s_sec * 2) / 3, s_sec / 3 };

    const avg = try alloc.alloc([3]f64, 1200);
    defer alloc.free(avg);
    const scratch = try alloc.alloc(f64, d);
    defer alloc.free(scratch);

    for (0..1200) |j| {
        const rs = spanStart(d, j);
        const re_ = spanEnd(d, j);
        for (0..3) |b| {
            const wd = widths[b];
            const lo_: usize = if (rs >= wd) rs - wd else 0;
            for (lo_..re_ + 1) |k| scratch[k - lo_] = @floatFromInt(vals[k][b]);
            const sums = npSum(scratch[0 .. re_ + 1 - lo_]);
            const cnts: f64 = if (rs >= wd)
                @floatFromInt(re_ + 1 - lo_)
            else
                // Pre-start zero-filled records count toward the average.
                @floatFromInt(wd - rs + re_ + 1);
            avg[j][b] = sums / cnts;
        }
    }

    // Sum over rows sequentially; the order matters.
    var s = [3]f64{ 0, 0, 0 };
    for (avg) |row| {
        s[0] += row[0];
        s[1] += row[1];
        s[2] += row[2];
    }
    var w_k: [3]f64 = undefined;
    const pos = [3]bool{ s[0] > 0, s[1] > 0, s[2] > 0 };
    if (pos[0] and pos[1] and pos[2]) {
        const mx = @max(s[0], @max(s[1], s[2]));
        for (0..3) |b| w_k[b] = mx / s[b];
    } else {
        var base: f64 = std.math.inf(f64);
        for (0..3) |b| {
            if (pos[b]) base = @min(base, s[b]);
        }
        for (0..3) |b| w_k[b] = if (pos[b]) base / @max(s[b], 1e-300) else 1.0;
    }
    // max over the row terms must propagate NaN (sub-1.2 s tracks have
    // empty Bresenham spans whose 0/0 averages poison bands with w = 0),
    // and `gspan > 0` then selects the g = 1.0 branch — unlike Zig's
    // NaN-ignoring @max.
    var gspan: f64 = -std.math.inf(f64);
    for (avg) |row| {
        const t = (w_k[0] * row[0] + w_k[1] * row[1]) + w_k[2] * row[2];
        if (std.math.isNan(gspan)) break;
        if (std.math.isNan(t)) {
            gspan = std.math.nan(f64);
        } else {
            gspan = @max(gspan, t);
        }
    }
    const g: f64 = if (gspan > 0) 32768.0 / gspan else 1.0;
    for (0..3) |b| w_k[b] *= g;

    var peaks = [3]f64{ 0, 0, 0 };
    for (vals) |v| {
        for (0..3) |b| peaks[b] = @max(peaks[b], @as(f64, @floatFromInt(v[b])));
    }
    const peak2p = 16384.0 * (1.0 - @cos(std.math.pi * peaks[2] * (1.0 / 32768.0)));
    const lim_hi = [3]f64{ 3.0, 3.0, 5.0 };
    const caps = [3]f64{ 32768.0 / peaks[0], 32768.0 / peaks[1], 32768.0 / peak2p };

    var result: AdaptiveScales = .{ .scale_u16 = .{ 100, 100, 100 }, .pwv6 = undefined };
    for (0..3) |b| {
        var v = if (caps[b] > 0) @min(w_k[b], caps[b]) else w_k[b];
        v = @min(@max(v, 0.8), lim_hi[b]);
        result.scale_u16[b] = @intFromFloat(v * 100.0);
        // PWV6 bytes: (char)(clamp(w_k) · avg / 256) — the clamped w_k
        // without the peak caps.
        const wc = @min(@max(w_k[b], 0.8), lim_hi[b]);
        for (0..1200) |j| {
            const t = @trunc(wc * avg[j][b] / 256.0);
            // NaN averages (empty spans) encode as 0.
            result.pwv6[j][b] = if (std.math.isNan(t)) 0 else @intCast(@as(i64, @intFromFloat(t)) & 0xFF);
        }
    }
    return result;
}

/// clip(x, 0, D−1) over the record index space.
fn clampToRecords(x: i64, d: usize) i64 {
    return @min(@max(x, 0), @as(i64, @intCast(d)) - 1);
}

// ---------------------------------------------------------------------------
// PWV3 + whiteness engine
// ---------------------------------------------------------------------------

/// The s16 path: per 294-sample column, the peak of the truncated
/// `(L+R)/2` mix and the peak of its 150 Hz tan-form lowpass, quantized by
/// `detailHeightCode` and
/// `whitenessRatio`.
const Pwv3Engine = struct {
    n: usize,
    n_columns: usize,
    peak: []u16,
    fpeak: []u16,
    lpf: Biquad,
    pk: u16 = 0, // open-column |mono16| peak
    fp: u16 = 0, // open-column filtered peak
    open: usize = 0,

    fn init(alloc: std.mem.Allocator, n: usize) !Pwv3Engine {
        const n_columns = ceilDiv(n, 294);
        return .{
            .n = n,
            .n_columns = n_columns,
            .peak = try alloc.alloc(u16, n_columns),
            .fpeak = try alloc.alloc(u16, n_columns),
            .lpf = cookLpf150Tan(),
        };
    }

    /// `mono16` is the truncated s16 mono sample as an integer.
    fn push(e: *Pwv3Engine, mono16: i32) void {
        const m: f64 = @floatFromInt(mono16);
        const ab: i32 = if (mono16 < 0) -mono16 else mono16;
        e.pk = @max(e.pk, @as(u16, @intCast(@min(ab, 32767))));
        const f = e.lpf.proc(m);
        const fpv: i64 = @intFromFloat(@min(@abs(@trunc(f)), 32767.0));
        e.fp = @max(e.fp, @as(u16, @intCast(fpv)));
    }

    fn closeColumn(e: *Pwv3Engine, c: usize) void {
        e.peak[c] = e.pk;
        e.fpeak[c] = e.fp;
        e.pk = 0;
        e.fp = 0;
        e.open = c + 1;
    }

    /// The PWV3 bytes: whiteness in the top three bits, height below.
    fn bytes(e: *const Pwv3Engine, alloc: std.mem.Allocator) ![]u8 {
        const out = try alloc.alloc(u8, e.n_columns);
        errdefer alloc.free(out);
        var p: u16 = 0;
        for (e.peak) |pk| p = @max(p, pk);
        for (0..e.n_columns) |c| {
            const w = whitenessRatio(e.fpeak[c], e.peak[c]);
            const h = detailHeightCode(e.peak[c], p);
            out[c] = (@as(u8, w) << 5) | h;
        }
        return out;
    }
};

// ---------------------------------------------------------------------------
// PWAV/PWV2 writer engine
// ---------------------------------------------------------------------------

const chunk_samples = 588;
/// Detector record capacity.
const det_cap = 36000;
const det_rec_len = det_cap + 4;

/// The full-rate hysteresis peak tracker. The idle check is equality
/// against the 0.01f marker itself; the run counter is stored as float
/// and truncated on read; the ride path does not reset the 512-sample
/// idle counter; the level decays ×0.993830323 after ≥ fs·1.714 samples
/// idle. The idle counter resets at every 588-sample call entry and
/// never persists across chunks.
const DetA = struct {
    tag: i32, // 0 band1, 1 band2, 2 band3
    total: usize,
    pos: usize = 0,
    count: i32 = 0,
    shadow: i32 = 0,
    runf: f32 = 0.0,
    idle: i32 = 0,
    level: f32 = mark1,
    rec: []f32,
    counts: []i32,
    raised: []i32, // only written for tag 0 (the group-cut flag)

    const mark1: f32 = 0.009999999776482582; // exact f32 of 0.01
    const thr1: f64 = 0.01;
    const droop: f32 = 0.75;
    const droop3: f32 = 0.660000026; // band 3
    const decay: f32 = 0.993830323;
    const idle_run: f64 = 44100.0 * 1.714;
    const close_run: f64 = 44100.0 * 0.32;
    const idle_lim: i32 = 512;

    fn init(alloc: std.mem.Allocator, tag: i32, total: usize, n_slots: usize) !DetA {
        const rec = try alloc.alloc(f32, det_rec_len);
        @memset(rec, 0);
        rec[0] = mark1;
        const counts = try alloc.alloc(i32, n_slots);
        @memset(counts, 0);
        const raised = try alloc.alloc(i32, n_slots);
        @memset(raised, 0);
        return .{ .tag = tag, .total = total, .rec = rec, .counts = counts, .raised = raised };
    }

    /// Processes one chunk; `c` is the 1-based chunk index.
    fn chunk(st: *DetA, s: []const f32, c: usize) void {
        const drp: f32 = if (st.tag == 2) droop3 else droop;
        var shadow = st.shadow;
        st.idle = 0; // register local: reset at every call entry
        for (s) |x| {
            st.runf = @floatFromInt(@as(i32, @intFromFloat(st.runf)) + 1);
            const run: i32 = @intFromFloat(st.runf);
            if (st.rec[0] == mark1) { // idle
                if (@as(f64, x) > thr1) {
                    st.rec[0] = x;
                    st.count = 1;
                    shadow = 1;
                    st.runf = 0.0;
                    st.level = x;
                    if (st.tag == 0) st.raised[c - 1] = 1;
                }
            } else {
                const ride = if (@as(f64, st.level) <= thr1)
                    @as(f64, x) >= thr1
                else
                    !(x < st.level * drp);
                if (ride) {
                    if (@as(f64, @floatFromInt(run)) < close_run) {
                        if (st.level < x) st.level = x;
                    } else {
                        // Close.
                        if (st.tag == 0) st.raised[c - 1] = 1;
                        st.runf = 0.0;
                        if (st.count >= 1 and shadow >= 1 and shadow - 1 < det_rec_len)
                            st.rec[@intCast(shadow - 1)] = st.level;
                        st.count += 1;
                        shadow += 1;
                        st.idle = 0;
                        st.level = x;
                    }
                } else {
                    // Droop / below-threshold path.
                    if (@as(f64, @floatFromInt(run)) > idle_run) {
                        st.idle += 1;
                        if (!(st.idle < idle_lim)) {
                            st.level = st.level * decay;
                            if (@as(f64, st.level) <= thr1) st.level = mark1;
                            st.idle = 0;
                        }
                    } else {
                        st.idle = 0;
                    }
                }
            }
            st.pos += 1;
            // End-of-track flush.
            if (st.pos == st.total) {
                if (shadow < det_rec_len) st.rec[@intCast(shadow)] = st.level;
                st.count += 1;
                shadow += 1;
            }
        }
        st.shadow = shadow;
        if (st.count < det_cap) st.rec[@intCast(st.count)] = st.level; // end-of-call working flush
        st.counts[c - 1] = st.count;
    }
};

/// The every-4th-sample variant driving PWV2. The phase counter doubles
/// as the run and re-anchors the eval grid after each close; the window
/// max is zeroed at every call entry (partial windows at chunk boundaries
/// are dropped); the decay floor is the 327.679993 threshold itself, not
/// the 0.01 marker.
const DetB = struct {
    total: usize,
    pos: usize = 0,
    count: i32 = 0,
    shadow: i32 = 0,
    phase: i32 = 0,
    idle: i32 = 0,
    wmax: f32 = 0.0,
    level: f32 = DetA.mark1,
    rec: []f32,
    counts: []i32,

    const thr2: f32 = 327.679993; // exact f32 of 327.68
    const idle_lim: i32 = 512;

    fn init(alloc: std.mem.Allocator, total: usize, n_slots: usize) !DetB {
        const rec = try alloc.alloc(f32, det_rec_len);
        @memset(rec, 0);
        rec[0] = DetA.mark1;
        const counts = try alloc.alloc(i32, n_slots);
        @memset(counts, 0);
        return .{ .total = total, .rec = rec, .counts = counts };
    }

    fn chunk(st: *DetB, s: []const f32, c: usize) void {
        var shadow = st.shadow;
        st.wmax = 0.0;
        st.idle = 0; // register local: reset at every call entry
        for (s, 0..) |x, i| {
            st.phase += 1;
            if (st.wmax < x) st.wmax = x;
            var ev = @mod(st.phase, 4) == 0;
            if (!ev and s.len < chunk_samples) {
                // Last sample of the track?
                if ((c - 1) * chunk_samples + i == st.total - 1) ev = true;
            }
            if (ev) {
                const w = st.wmax;
                if (st.rec[0] == DetA.mark1) { // idle
                    if (thr2 < w) {
                        st.rec[0] = w;
                        st.count = 1;
                        shadow = 1;
                        st.phase = 0;
                        st.level = w;
                    }
                } else {
                    const ride = if (st.level <= thr2)
                        thr2 <= w
                    else
                        !(w < st.level * DetA.droop);
                    if (ride) {
                        if (@as(f64, @floatFromInt(st.phase)) < DetA.close_run) {
                            if (st.level <= w) st.level = w;
                        } else {
                            st.phase = 0;
                            if (shadow < det_cap) st.rec[@intCast(shadow)] = st.level;
                            st.count += 1;
                            shadow += 1;
                            st.idle = 0;
                            st.level = w;
                        }
                    } else {
                        if (@as(f64, @floatFromInt(st.phase)) > DetA.idle_run) {
                            st.idle += 4;
                            if (!(st.idle < idle_lim)) {
                                st.level *= DetA.decay;
                                if (st.level < thr2) st.level = thr2;
                                st.idle = 0;
                            }
                        } else {
                            st.idle = 0;
                        }
                    }
                }
                // End-of-track flush.
                if (st.pos == st.total - 1) {
                    if (shadow < det_cap) st.rec[@intCast(shadow)] = st.level;
                    st.count += 1;
                    shadow += 1;
                }
                st.wmax = 0.0;
            }
            st.pos += 1;
        }
        st.shadow = shadow;
        if (st.count < det_cap) st.rec[@intCast(st.count)] = st.level;
        st.counts[c - 1] = st.count;
    }
};

/// One direct-form-1 biquad in float64.
const Bq1 = struct {
    b0: f64,
    b1: f64,
    b2: f64,
    a1: f64,
    a2: f64,
    x1: f64 = 0.0,
    x2: f64 = 0.0,
    y1: f64 = 0.0,
    y2: f64 = 0.0,

    fn proc(q: *Bq1, x: f64) f64 {
        const y = (((x * q.b0 + q.b1 * q.x1) + q.b2 * q.x2) - q.a1 * q.y1) - q.a2 * q.y2;
        q.x2 = q.x1;
        q.x1 = x;
        q.y2 = q.y1;
        q.y1 = y;
        return y;
    }

    /// BP@150.
    fn cookBp150() Bq1 {
        const w = 942.477796076937 / fs;
        const s = @sin(w);
        const c = @cos(w);
        const al = s * 0.5555555702727522;
        const den = al + 1.0;
        return .{
            .b0 = al / den,
            .b1 = 0.0,
            .b2 = (-1.0 / den) * al,
            .a1 = c * (-2.0 / den),
            .a2 = (1.0 - al) / den,
        };
    }

    /// HP cook: Q = 0.707106769 (stored, ≈1/√2); the 2π literal is the
    /// stored constant, not `std.math.tau`.
    fn cookHp(fc: f64) Bq1 {
        const q = 0.707106769;
        const w = (fc * 6.28318530717958) / fs;
        const s = @sin(w);
        const c = @cos(w);
        const al = s * (0.5 / q);
        const den = al + 1.0;
        return .{
            .b0 = ((c + 1.0) * 0.5) / den,
            .b1 = (-1.0 - c) / den,
            .b2 = ((c + 1.0) * 0.5) / den,
            .a1 = c * (-2.0 / den),
            .a2 = (1.0 - al) / den,
        };
    }

    /// LP cook, same constants as `cookHp`.
    fn cookLp(fc: f64) Bq1 {
        const q = 0.707106769;
        const w = (fc * 6.28318530717958) / fs;
        const s = @sin(w);
        const c = @cos(w);
        const al = s * (0.5 / q);
        const den = al + 1.0;
        return .{
            .b0 = (0.5 / den) * (1.0 - c),
            .b1 = (1.0 - c) / den,
            .b2 = (0.5 / den) * (1.0 - c),
            .a1 = c * (-2.0 / den),
            .a2 = (1.0 - al) / den,
        };
    }
};

/// PWAV height thresholds: height = 2 + #{T ≤ max(0, level)}.
const pwav_ladder = [23]f64{
    2195.4560546875, 3112.9599609375,  4096.0,          5079.0400390625,
    6062.080078125,  7045.1201171875,  8028.16015625,   9011.2001953125,
    9994.240234375,  10977.2802734375, 11960.3203125,   12943.3603515625,
    13926.400390625, 14909.4404296875, 15892.48046875,  17367.0390625,
    19333.119140625, 21299.19921875,   23265.279296875, 25886.720703125,
    30801.919921875, 39321.6015625,    50790.3984375,
};

/// PWV2 height thresholds.
const pwv2_ladder = [13]i64{ 1304, 1642, 2067, 2602, 3276, 4125, 5193, 6538, 8230, 10362, 13045, 16422, 20675 };

fn pwavLadder(v_: f32) i64 {
    const v = v_;
    if (v <= 0) return 2;
    var n: i64 = 0;
    const vf: f64 = v;
    for (pwav_ladder) |t| {
        if (t <= vf) n += 1;
    }
    return 2 + n;
}

fn pwv2LadderVal(v: i64) i64 {
    var n: i64 = 0;
    for (pwv2_ladder) |t| {
        if (t <= v) n += 1;
    }
    return 2 + n;
}

/// The band dB code (PWAV record fields F2/F3/F4):
/// `(int)clamp((float)(log10(v·2⁻¹⁵)·20) + 30.5f, 0, 30)` — float32 steps
/// around a float64 log10.
fn dbcode(v32: f32) i64 {
    const x = v32;
    if (x > 0) {
        const xv: f64 = @as(f64, x * @as(f32, 3.05175781e-05));
        var d: f32 = @as(f32, @floatCast(std.math.log10(xv) * 20.0)) + @as(f32, 30.5);
        if (d < 0) d = 0.0;
        if (@as(f32, 30.0) <= d) d = 30.0;
        return @intFromFloat(d);
    }
    return 0;
}

/// The PWAV top-3-bits class: with a = F2 and d = F3−F4,
/// `a<14 → (d ≤ 3 ? 5 : 4)`; `d<0 → 2 + ((a−F4) ≤ 0)`; else `(a−F3) ≤ 0`.
fn pwavClass(f2: i64, f3: i64, f4: i64) u3 {
    const a = f2;
    const d = f3 - f4;
    if (a < 14) {
        return if (d <= 3) 5 else 4;
    }
    if (d < 0) {
        return @intCast(2 + @as(u3, @intFromBool(a - f4 <= 0)));
    }
    return @intFromBool(a - f3 <= 0);
}

/// Three band signals through exact DF1-double biquads, the two crossing
/// detectors, and the span/level choreography that emits the PWAV/PWV2
/// records: a 9-chunk group cadence beats against the 400-span time grid
/// (band-1 record closes cut groups short and arm a one-group divert),
/// the PWAV float is scaled by a band-1 activity gate, and the band spans
/// live on a stride-2 pair grid.
const PwavPwv2Engine = struct {
    n: usize,
    nceil: usize,
    nchunks: usize,
    /// 1-based index of the last processed chunk (real pieces, plus the
    /// rare f32 phantom past them); `islast` fires here.
    last_chunk: usize,
    cps: usize,
    f38: f32,
    span_credit: f32,
    lvl_rescale: f32,
    band_rescale: f32,

    det_a: [3]DetA,
    det_b: [2]DetB,

    // Band filters: band1 = BP150², band2 = HP283→LP6000→HP283→LP6000,
    // band3 = HP6000².
    q1: [2]Bq1,
    q2: [4]Bq1,
    q3: [2]Bq1,

    band: [3][chunk_samples]f32 = undefined,
    mono_abs: [chunk_samples]f64 = undefined,
    buf_len: usize = 0,

    // Writer choreography state.
    arr1b8: [400]f32 = @splat(0),
    grp_cnt: i64 = 0,
    grp_sum: f32 = 0.0,
    lvl_span: i64 = 0,
    lvl_carry: f32 = 0.0,
    armed: u8 = 0,
    pending: u8 = 0,
    last_add_span: i64 = 0,
    b_acc: [3][400]f32 = @splat(@splat(0)),
    b_span: [3]i64 = .{ 0, 0, 0 },
    b_credit: [3]f32 = .{ 0, 0, 0 },
    b_cursor: [3]i64 = .{ 0, 0, 0 },
    b_prev: [3]i64 = .{ 0, 0, 0 },
    p_acc: [2][100]i64 = @splat(@splat(0)),
    p_span: [2]i64 = .{ 0, 0 },
    p_prev: [2]i64 = .{ 0, 0 },
    pwav_f: [400][5]i64 = @splat(@splat(0)),
    pwav_cursor: i64 = 0,
    pwv2_code: [100]i64 = @splat(0),
    pwv2_cursor: i64 = 0,

    fn init(alloc: std.mem.Allocator, n: usize) !PwavPwv2Engine {
        // The analyzer's engine total is the last sample index n-1, not
        // the sample count, and the PWV2 chunks-per-span is
        // ((n-1)/588)/100 — one less than n/588/100 whenever n is an
        // exact multiple of 58800. nceil (the float32 ceil of the same
        // field) is unchanged for every n % 588 != 1.
        const tot = if (n > 0) n - 1 else 0;
        // nceil comes from a float32 ceil of the chunk division; on
        // rounding it can exceed the integer nchunks by one.
        const nceil: usize = @intFromFloat(@ceil(@as(f32, @floatFromInt(tot)) / @as(f32, chunk_samples)));
        const nchunks = ceilDiv(n, chunk_samples);
        const n_slots = @max(nceil, nchunks) + 2;
        return .{
            .n = n,
            .nceil = nceil,
            .nchunks = nchunks,
            .last_chunk = @max(nceil, nchunks),
            .cps = @max(1, tot / chunk_samples / 100),
            .f38 = divF32(400.0, nceil),
            .span_credit = @as(f32, @floatFromInt(nceil)) * @as(f32, 0.005),
            .lvl_rescale = divF32(15000.0, nceil),
            .band_rescale = @as(f32, 0.5) / (@as(f32, @floatFromInt(nceil)) * @as(f32, 0.005)),
            .det_a = .{
                try DetA.init(alloc, 0, n, n_slots),
                try DetA.init(alloc, 1, n, n_slots),
                try DetA.init(alloc, 2, n, n_slots),
            },
            .det_b = .{
                try DetB.init(alloc, n, n_slots),
                try DetB.init(alloc, n, n_slots),
            },
            .q1 = .{ Bq1.cookBp150(), Bq1.cookBp150() },
            .q2 = .{ Bq1.cookHp(283.0), Bq1.cookLp(6000.0), Bq1.cookHp(283.0), Bq1.cookLp(6000.0) },
            .q3 = .{ Bq1.cookHp(6000.0), Bq1.cookHp(6000.0) },
        };
    }

    fn divF32(a: f32, b: usize) f32 {
        if (b == 0) return std.math.inf(f32);
        return a / @as(f32, @floatFromInt(b));
    }

    /// Streams one sample: `mono32` is the f32 (L+R)·2⁻¹⁶ mix,
    /// `mono20` its ×32768 f32 image.
    fn push(e: *PwavPwv2Engine, mono32: f32, mono20: f32) void {
        const x: f64 = mono32;
        const y1 = e.q1[1].proc(e.q1[0].proc(x));
        var t = e.q2[0].proc(x);
        t = e.q2[1].proc(t);
        t = e.q2[2].proc(t);
        t = e.q2[3].proc(t);
        const y3 = e.q3[1].proc(e.q3[0].proc(x));
        e.band[0][e.buf_len] = absF32(y1) * 32768.0;
        e.band[1][e.buf_len] = absF32(t) * 32768.0;
        e.band[2][e.buf_len] = absF32(y3) * 32768.0;
        e.mono_abs[e.buf_len] = @abs(@as(f64, mono20));
        e.buf_len += 1;
    }

    fn absF32(y: f64) f32 {
        const f: f32 = @floatCast(y);
        return if (f < 0) -f else f;
    }

    fn bufferFull(e: *const PwavPwv2Engine) bool {
        return e.buf_len == chunk_samples;
    }

    /// Runs the detectors and the writer choreography over the buffered
    /// chunk; `c` is the 1-based chunk index.
    fn endChunk(e: *PwavPwv2Engine, c: usize) void {
        const s0 = e.band[0][0..e.buf_len];
        e.det_a[0].chunk(s0, c);
        e.det_a[1].chunk(e.band[1][0..e.buf_len], c);
        e.det_a[2].chunk(e.band[2][0..e.buf_len], c);
        e.det_b[0].chunk(s0, c);
        e.det_b[1].chunk(e.band[1][0..e.buf_len], c);
        e.runChunk(c);
        e.buf_len = 0;
    }

    /// The writer body for chunk `c`. Also called with an empty buffer for
    /// float32-rounding phantom chunks past the last real one.
    fn runChunk(e: *PwavPwv2Engine, c: usize) void {
        const islast = c == e.last_chunk;
        const flag1ec = e.det_a[0].raised[c - 1] != 0;
        const nch = e.nceil;

        // 9-chunk group of |mono|·32768, cut short by band-1 record closes.
        // The sum is a sequential f32 accumulation in sample order (carry
        // = ((a0+carry)+a1)+a2+…), not a wider or pairwise sum — the f32
        // rounding is part of the format's behavior.
        e.grp_cnt += 1;
        for (e.mono_abs[0..e.buf_len]) |x| e.grp_sum += @as(f32, @floatCast(x));
        var completed = false;
        var bufd8: f32 = 0.0;
        if (e.grp_cnt > 8 or flag1ec) {
            bufd8 = e.grp_sum / @as(f32, @floatFromInt(chunk_samples * @as(usize, @intCast(e.grp_cnt))));
            if (e.armed == 1) {
                e.pending = 1;
                e.armed = 0;
            }
            if (flag1ec) e.armed = 1;
            e.grp_cnt = 0;
            e.grp_sum = 0.0;
            completed = true;
        }

        // Level accumulator arr1b8 on the time-driven 400-span grid.
        var target: i64 = @intFromFloat(@as(f32, @floatFromInt(c)) * e.f38);
        if (target > 399) target = 399;
        if (islast) target = 400;
        if (e.lvl_span + 1 <= target) {
            e.arr1b8[@intCast(e.lvl_span)] = (e.lvl_carry * @as(f32, 75.0)) * divF32(200.0, nch);
            var j = e.lvl_span + 1;
            var sp = e.lvl_span;
            while (j <= target) : (j += 1) {
                sp += 1;
                if (sp < 400) e.arr1b8[@intCast(j)] = 0.0;
            }
            e.lvl_span = sp;
        } else if (e.lvl_span < 400) {
            e.arr1b8[@intCast(e.lvl_span)] = e.lvl_carry;
        }
        if (completed and e.lvl_span < 400) {
            if (e.pending == 1) {
                const old = e.last_add_span;
                var v = bufd8;
                if (e.lvl_span != old) v = v * e.lvl_rescale;
                e.arr1b8[@intCast(old)] = e.arr1b8[@intCast(old)] + v;
            } else {
                e.arr1b8[@intCast(e.lvl_span)] = e.arr1b8[@intCast(e.lvl_span)] + bufd8;
                e.last_add_span = e.lvl_span;
            }
            e.pending = 0;
        }
        if (e.lvl_span < 400) e.lvl_carry = e.arr1b8[@intCast(e.lvl_span)];

        // PWAV band accumulators (stride-2 pair grid).
        for (0..3) |bix| {
            if (e.b_span[bix] >= 400) continue;
            const count: i64 = e.det_a[bix].counts[c - 1];
            const tgt: i64 = if (islast) count else count - 1;
            if (!(islast or e.b_prev[bix] < count - 1)) continue;
            const acc = &e.b_acc[bix];
            var span = e.b_span[bix];
            var credit = @as(f32, @floatFromInt(@as(i64, @intCast(c)) - e.b_cursor[bix])) + e.b_credit[bix];
            const lv = e.det_a[bix].rec;
            var ri = e.b_prev[bix];
            while (ri < @max(e.b_prev[bix], tgt)) : (ri += 1) {
                if (credit >= e.span_credit) {
                    if (span > 399) break;
                    credit -= e.span_credit;
                    const v = (acc[@intCast(span)] * @as(f32, 75.0)) * e.band_rescale;
                    acc[@intCast(span)] = v;
                    if (span + 1 < 400) acc[@intCast(span + 1)] = v;
                    var ns = span + 2;
                    while (credit >= e.span_credit) {
                        if (ns > 399) break;
                        credit -= e.span_credit;
                        acc[@intCast(ns)] = 0.0;
                        if (ns + 1 < 400) acc[@intCast(ns + 1)] = 0.0;
                        ns += 2;
                    }
                    span = ns;
                    if (span < 400) acc[@intCast(span)] = 0.0;
                }
                if (!(ri == tgt - 1 and islast)) {
                    if (span < 400 and ri < det_cap) {
                        acc[@intCast(span)] = acc[@intCast(span)] + @as(f32, @floatFromInt(@as(i64, @intFromFloat(@trunc(lv[@intCast(ri)])))));
                    }
                }
            }
            e.b_prev[bix] = @max(e.b_prev[bix], tgt);
            e.b_cursor[bix] = @intCast(c);
            e.b_credit[bix] = credit;
            e.b_span[bix] = @min(span, 400);
        }

        // PWV2 accumulators.
        for (0..2) |bix| {
            if (e.p_span[bix] >= 100) continue;
            const count: i64 = e.det_b[bix].counts[c - 1];
            var target2: i64 = @as(i64, @intCast(c / e.cps));
            if (target2 > 99) target2 = 99;
            if (islast) target2 = 100;
            const acc = &e.p_acc[bix];
            var span = e.p_span[bix];
            if (span + 1 <= target2) {
                acc[@intCast(span)] = @divFloor(acc[@intCast(span)] * 75, @as(i64, @intCast(e.cps * 2)));
                var j = span + 1;
                var sp = span;
                while (j <= target2) : (j += 1) {
                    sp += 1;
                    if (sp < 100) acc[@intCast(j)] = 0;
                }
                span = sp;
            }
            if (e.p_prev[bix] < count) {
                if (span < 100 and c > 50 and e.p_prev[bix] < det_cap) {
                    acc[@intCast(span)] += @intFromFloat(@trunc(e.det_b[bix].rec[@intCast(e.p_prev[bix])]));
                }
            }
            e.p_prev[bix] = count;
            e.p_span[bix] = span;
        }

        // PWAV span-record loop.
        const n19c: i64 = if (islast) 400 else @min(@min(e.lvl_span, e.b_span[0]), @min(e.b_span[1], e.b_span[2]));
        if (e.pwav_cursor < n19c) {
            var i = e.pwav_cursor;
            while (i < n19c) : (i += 1) {
                const iu: usize = @intCast(i);
                const f4f = e.arr1b8[iu];
                const f2 = dbcode(e.b_acc[0][iu] * @as(f32, 0.5));
                const f3 = dbcode(e.b_acc[1][iu] * @as(f32, 0.25));
                const f4 = dbcode(e.b_acc[2][iu]);
                var gate = (e.b_acc[0][iu] / @as(f32, 32768.0)) * @as(f32, 0.75) + @as(f32, 0.25);
                if (@as(f32, 1.0) < gate) gate = 1.0;
                const v = gate * f4f;
                e.pwav_f[iu] = .{ pwavLadder(v), pwavLadder(f4f), f2, f3, f4 };
            }
            e.pwav_cursor = n19c;
        }

        // PWV2 record loop.
        const n1ac: i64 = if (islast) 100 else @min(e.p_span[0], e.p_span[1]);
        if (e.pwv2_cursor < n1ac) {
            var i = e.pwv2_cursor;
            while (i < n1ac) : (i += 1) {
                const iu: usize = @intCast(i);
                const v = e.p_acc[0][iu];
                if (v == 0) {
                    // A zero band-1 accumulator encodes 1, or 2 when the
                    // band-2 accumulator is nonzero.
                    e.pwv2_code[iu] = if (e.p_acc[1][iu] == 0) 1 else 2;
                } else {
                    e.pwv2_code[iu] = pwv2LadderVal(v);
                }
            }
            e.pwv2_cursor = n1ac;
        }
    }

    const Bytes = struct { pwav: [400]u8, pwv2: [100]u8 };

    /// Final byte assembly: the class rule over the F2/F3/F4 band codes.
    fn bytes(e: *const PwavPwv2Engine) Bytes {
        var b: Bytes = .{ .pwav = undefined, .pwv2 = undefined };
        for (0..400) |i| {
            const f = e.pwav_f[i];
            const cls = pwavClass(f[2], f[3], f[4]);
            b.pwav[i] = (@as(u8, cls) << 5) | @as(u8, @intCast(f[0]));
        }
        for (0..100) |i| b.pwv2[i] = @intCast(e.pwv2_code[i]);
        return b;
    }
};

/// Analyzes decoded PCM and produces the
/// [WaveformColumns](#rekordlib.anlz.WaveformColumns) of an ANLZ file,
/// replicating Rekordbox's analysis. Requires 44 100 Hz stereo f32 input
/// in [−1, 1) (see [PcmInput](#rekordlib.anlz.PcmInput)). Hand the result
/// to [buildAnalysis](#rekordlib.anlz.buildAnalysis) with the track's
/// performance data.
///
/// Everything matches Rekordbox byte-for-byte and is pinned by the
/// fixtures (real export captures under `testdata/analysis`), except one
/// known divergence: on noise-like high-band content the PWAV class code
/// is wrong on up to ~40 % of spans while the height bits stay
/// byte-exact.
pub fn buildColumnsFromPcm(alloc: std.mem.Allocator, pcm: PcmInput) AnalyzeError!WaveformColumns {
    switch (pcm) {
        .planar => |p| {
            if (p.left.len != p.right.len) return error.ChannelMismatch;
            return analyzePcm(alloc, PlanarSource{ .left = p.left, .right = p.right });
        },
        .interleaved => |buf| {
            if (buf.len % 2 != 0) return error.ChannelMismatch;
            return analyzePcm(alloc, InterleavedSource{ .buf = buf });
        },
        // Mono is planar with the channel duplicated — exactly the
        // upmix Rekordbox's decode path delivers.
        .mono => |m| return analyzePcm(alloc, PlanarSource{ .left = m, .right = m }),
    }
}

/// The BPM range of the beat analysis, Rekordbox's Preferences > Analysis
/// > BPM Range: a tempo found below the range is doubled into it, one
/// above it halved. A tempo that doubling would carry past the range
/// stays as found.
pub const TempoRange = beatgrid.TempoRange;

/// Options of [buildBeatgridFromPcm](#rekordlib.anlz.buildBeatgridFromPcm).
pub const BeatgridOptions = struct {
    /// Rekordbox's default is 70-180.
    tempo_range: TempoRange = .@"70-180",
};

/// A beat grid analyzed from audio by
/// [buildBeatgridFromPcm](#rekordlib.anlz.buildBeatgridFromPcm): one
/// tempo for the whole track and evenly spaced beats, as Rekordbox's
/// Normal analysis mode lays them. Hand it to
/// [buildAnalysis](#rekordlib.anlz.buildAnalysis) through
/// [PerformanceData](#rekordlib.anlz.PerformanceData).`analyzed_beatgrid`,
/// and `tempo` to the track row
/// ([TrackInput](#rekordlib.device_export.TrackInput).`tempo`).
pub const AnalyzedBeatgrid = struct {
    /// Track tempo in BPM, a multiple of 0.01; zero when the analysis
    /// found no beat (silence, a plain tone, a moment of audio). Noise is
    /// no such case: the analysis lays a grid over it.
    tempo: f64 = 0,
    /// The `PQTZ` grid. Rekordbox places a beat on a sample and writes
    /// its time rounded down to the millisecond.
    beats: []Beat = &.{},
    /// Microseconds of each beat past its millisecond, one per beat: the
    /// `PQT2` half. See
    /// [ExtendedBeatGrid](#rekordlib.anlz.ExtendedBeatGrid).`micros` for
    /// its range.
    micros: []u16 = &.{},

    pub fn deinit(grid: *AnalyzedBeatgrid, alloc: std.mem.Allocator) void {
        alloc.free(grid.beats);
        alloc.free(grid.micros);
        grid.* = .{};
    }
};

/// Analyzes decoded PCM into the track's beat grid, replicating the
/// analysis of Rekordbox 6.8.6 in its Normal mode: the result is the grid
/// Rekordbox computes for the same samples, beat for beat. The code is a
/// transcription of the analyzer — its two passes over the audio and the
/// BPM-range fix — checked against the analyzer's own output stage by
/// stage, and against the `PQTZ` and `PQT2` sections Rekordbox wrote for
/// lossless files. Input as for
/// [buildColumnsFromPcm](#rekordlib.anlz.buildColumnsFromPcm): 44 100 Hz
/// f32 in [−1, 1).
///
/// The Dynamic mode, which lets the tempo vary along the track, is not
/// implemented. One result is not Rekordbox's on purpose: for a tempo
/// under the BPM range whose double lies over it (127.8 in 128-255),
/// Rekordbox writes a doubled grid followed by a quarter-tempo one, with
/// times that run backwards; the grid is left as found here. In a few
/// corners the analyzer reads memory it never wrote (a grid of two
/// beats, a tempo over twice the range's upper bound, under sixteen
/// beats of audio); what Rekordbox yields there is not determined by
/// the audio, and the units under
/// [beatgrid](#rekordlib.beatgrid) say what this code does instead.
///
/// A lossy file decodes with a delay that depends on the decoder, and
/// the grid moves with it: decode as Rekordbox does (see
/// [mp3_analysis_offset_samples](#rekordlib.anlz.mp3_analysis_offset_samples))
/// to land on its grid.
pub fn buildBeatgridFromPcm(
    alloc: std.mem.Allocator,
    pcm: PcmInput,
    options: BeatgridOptions,
) AnalyzeError!AnalyzedBeatgrid {
    const grid = switch (pcm) {
        .planar => |p| blk: {
            if (p.left.len != p.right.len) return error.ChannelMismatch;
            break :blk try beatgrid.analyze(alloc, PlanarSource{ .left = p.left, .right = p.right }, options.tempo_range);
        },
        .interleaved => |buf| blk: {
            if (buf.len % 2 != 0) return error.ChannelMismatch;
            break :blk try beatgrid.analyze(alloc, InterleavedSource{ .buf = buf }, options.tempo_range);
        },
        .mono => |m| try beatgrid.analyze(alloc, PlanarSource{ .left = m, .right = m }, options.tempo_range),
    };
    defer alloc.free(grid.entries);

    const beats = try alloc.alloc(Beat, grid.entries.len);
    errdefer alloc.free(beats);
    const micros = try alloc.alloc(u16, grid.entries.len);
    for (grid.entries, beats, micros) |entry, *beat, *us| {
        beat.* = .{ .beat_number = entry.number, .tempo = entry.tempo, .time = entry.ms };
        us.* = entry.us;
    }
    return .{
        .tempo = @as(f64, @floatFromInt(grid.tempo)) / 100.0,
        .beats = beats,
        .micros = micros,
    };
}

/// Planar stereo frames: the sample source `analyzePcm` streams.
const PlanarSource = struct {
    left: []const f32,
    right: []const f32,

    pub fn frameCount(s: PlanarSource) usize {
        return s.left.len;
    }
    pub fn leftAt(s: PlanarSource, i: usize) f32 {
        return s.left[i];
    }
    pub fn rightAt(s: PlanarSource, i: usize) f32 {
        return s.right[i];
    }
};

/// Interleaved stereo frames: same accessor shape as `PlanarSource`, so
/// `analyzePcm` deinterleaves without a copy.
const InterleavedSource = struct {
    buf: []const f32,

    pub fn frameCount(s: InterleavedSource) usize {
        return s.buf.len / 2;
    }
    pub fn leftAt(s: InterleavedSource, i: usize) f32 {
        return s.buf[i * 2];
    }
    pub fn rightAt(s: InterleavedSource, i: usize) f32 {
        return s.buf[i * 2 + 1];
    }
};

/// The engine-feeding body of
/// [buildColumnsFromPcm](#rekordlib.anlz.buildColumnsFromPcm), whose doc
/// records the byte-exactness contract: generic over the frame source, so
/// planar and interleaved input share one pass with no reformatting copy.
fn analyzePcm(alloc: std.mem.Allocator, src: anytype) AnalyzeError!WaveformColumns {
    const n = src.frameCount();

    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();

    var wc = try WaveCreator.init(a, n);
    var p3 = try Pwv3Engine.init(a, n);
    var pp = try PwavPwv2Engine.init(a, n);

    // One streaming pass: every engine consumes each sample exactly once,
    // with record/column/chunk boundaries sealed as they pass.
    var chunk: usize = 1; // 1-based PWAV/PWV2 chunk index
    for (0..n) |i| {
        const x: f64 = src.leftAt(i);
        const y: f64 = src.rightAt(i);

        // WaveCreator float path: the channels arrive s16-quantized
        // (×32768, truncated toward zero, clamped to [-32768, 32767],
        // widened back to f64) and the WaveCreator rescales by 1/32767,
        // not 2⁻¹⁵. The half-code truncation shifts the PWV4 band signals
        // enough to flip razor-thin share comparisons, so it must be
        // kept exact.
        const wl: f64 = @as(f64, @floatFromInt(std.math.clamp(@as(i32, @intFromFloat(@trunc(x * 32768.0))), -32768, 32767))) * (1.0 / 32767.0);
        const wr: f64 = @as(f64, @floatFromInt(std.math.clamp(@as(i32, @intFromFloat(@trunc(y * 32768.0))), -32768, 32767))) * (1.0 / 32767.0);
        wc.push(waveMonoMix(wl, wr));
        while (wc.open < wc.d and wc.starts[wc.open + 1] <= i + 1) {
            wc.closeRecord(wc.open);
        }

        // PWV3 s16 path.
        const l16: i32 = @intFromFloat(@trunc(x * 32768.0));
        const r16: i32 = @intFromFloat(@trunc(y * 32768.0));
        p3.push(@divTrunc(l16 + r16, 2));
        if (i + 1 == n or @mod(i + 1, 294) == 0) {
            if (p3.open < p3.n_columns) p3.closeColumn(p3.open);
        }

        // PWAV/PWV2 s16 path.
        const mono32: f32 = @floatCast((@trunc(x * 32768.0) + @trunc(y * 32768.0)) * 0.0000152587890625);
        const mono20: f32 = mono32 * 32768.0;
        pp.push(mono32, mono20);
        if (pp.bufferFull() or i + 1 == n) {
            pp.endChunk(chunk);
            chunk += 1;
        }
    }
    // float32-rounding phantom chunks past the last real one (rare, long
    // tracks): empty groups, zero counts.
    while (chunk <= pp.last_chunk) : (chunk += 1) {
        pp.runChunk(chunk);
    }

    const n_columns = p3.n_columns;
    const pwv3_bytes = try p3.bytes(a);
    const scales = try wc.scalesAndPwv6(a);
    const pwv7_bytes = try wc.pwv7(a, n_columns, scales.scale_u16);
    const pwv5_words = try wc.pwv5(a, n_columns);
    const pwv4_bytes = try wc.pwv4(a);
    const preview_bytes = pp.bytes();

    var out: WaveformColumns = .{ .band3_scales = scales.scale_u16 };
    errdefer out.deinit(alloc);
    out.preview_mono = try alloc.alloc(WaveformPreviewColumn, 400);
    for (out.preview_mono, 0..) |*col, i| col.* = @bitCast(preview_bytes.pwav[i]);
    out.tiny_preview = try alloc.alloc(TinyWaveformPreviewColumn, 100);
    for (out.tiny_preview, 0..) |*col, i| col.* = @bitCast(preview_bytes.pwv2[i]);
    out.detail_mono = try alloc.alloc(WaveformPreviewColumn, n_columns);
    for (out.detail_mono, 0..) |*col, i| col.* = @bitCast(pwv3_bytes[i]);
    out.color_preview = try alloc.alloc(WaveformColorPreviewColumn, 1200);
    for (0..1200) |i| {
        out.color_preview[i] = .{
            .mono_max = pwv4_bytes[i][0],
            .mono_min = pwv4_bytes[i][1],
            .energy_low_wide = pwv4_bytes[i][2],
            .energy_low = pwv4_bytes[i][3],
            .energy_mid = pwv4_bytes[i][4],
            .energy_high = pwv4_bytes[i][5],
        };
    }
    out.color_detail = try alloc.alloc(WaveformColorDetailColumn, n_columns);
    for (out.color_detail, 0..) |*col, i| col.* = @bitCast(pwv5_words[i]);
    out.band3_preview = try alloc.alloc(Waveform3BandColumn, 1200);
    for (0..1200) |i| {
        out.band3_preview[i] = .{
            .energy_low = scales.pwv6[i][0],
            .energy_mid = scales.pwv6[i][1],
            .energy_high = scales.pwv6[i][2],
        };
    }
    out.band3_detail = try alloc.alloc(Waveform3BandColumn, n_columns);
    for (0..n_columns) |i| {
        out.band3_detail[i] = .{
            .energy_low = pwv7_bytes[i][0],
            .energy_mid = pwv7_bytes[i][1],
            .energy_high = pwv7_bytes[i][2],
        };
    }

    arena.deinit();
    return out;
}

const testing = std.testing;

test "detailExtents reconstructs every fixture's detail column count" {
    // sample_count = columns * 294 reconstructs the exact counts measured
    // in the four ANLZ fixture sets (44.1 kHz, whole-second durations).
    const e = detailExtents(77181 * 294, 44100).?;
    try testing.expectEqual(@as(u64, 77181), e.size);
    try testing.expectEqual(@as(f64, 294.0), e.samples_per_entry);
    try testing.expectEqual(@as(u64, 59771), detailExtents(59771 * 294, 44100).?.size);
    try testing.expectEqual(@as(u64, 25866), detailExtents(25866 * 294, 44100).?.size);
    try testing.expectEqual(@as(u64, 19208), detailExtents(19208 * 294, 44100).?.size);
    // 48 kHz divides evenly as well.
    const e48 = detailExtents(320_000, 48000).?;
    try testing.expectEqual(@as(u64, 1000), e48.size);
    try testing.expectEqual(@as(f64, 320.0), e48.samples_per_entry);
}

test "detailExtents ceils partial columns and rejects rate 0" {
    // 294147 samples at 44.1 kHz = exactly 1000.5 columns.
    try testing.expectEqual(@as(u64, 1001), detailExtents(294_147, 44100).?.size);
    // Partial columns ceil: 15 752 931 samples = 53 581.04 columns.
    try testing.expectEqual(@as(u64, 45069), detailExtents(13_250_199, 44100).?.size);
    try testing.expectEqual(@as(u64, 53582), detailExtents(15_752_931, 44100).?.size);
    try testing.expectEqual(@as(u64, 50565), detailExtents(14_866_077, 44100).?.size);
    try testing.expect(detailExtents(1_000_000, 0) == null);
}

test "previewExtents reports the fixed color tier" {
    // Fixed size whatever the track; each column spans sample_count/1200
    // samples; rate 0 is rejected like detailExtents.
    const e = previewExtents(1_200_000, 44100).?;
    try testing.expectEqual(@as(u64, 1200), e.size);
    try testing.expectEqual(@as(f64, 1000.0), e.samples_per_entry);
    const e2 = previewExtents(2_400_000, 48_000).?;
    try testing.expectEqual(@as(u64, 1200), e2.size);
    try testing.expectEqual(@as(f64, 2000.0), e2.samples_per_entry);
    try testing.expect(previewExtents(1_000_000, 0) == null);
}

test "detailHeight is Rekordbox's quadratic quantizer" {
    // Bin edges at sqrt((h+1)/31.5): 0.1782²·31.5 = 1.0004 → 1.
    try testing.expectEqual(@as(u5, 0), detailHeight(0.0));
    try testing.expectEqual(@as(u5, 0), detailHeight(0.1781));
    try testing.expectEqual(@as(u5, 1), detailHeight(0.1782));
    try testing.expectEqual(@as(u5, 1), detailHeight(0.2519));
    try testing.expectEqual(@as(u5, 2), detailHeight(0.2520));
    try testing.expectEqual(@as(u5, 2), detailHeight(0.3086));
    try testing.expectEqual(@as(u5, 3), detailHeight(0.3087));
    try testing.expectEqual(@as(u5, 30), detailHeight(0.9920));
    try testing.expectEqual(@as(u5, 31), detailHeight(0.9921));
    try testing.expectEqual(@as(u5, 31), detailHeight(1.0));
}

test "monoMix is the arithmetic mean, not a channel max" {
    try testing.expectEqual(@as(f64, 0.25), monoMix(0.5, 0.0));
    try testing.expectEqual(@as(f64, 0.25), monoMix(0.0, 0.5));
    try testing.expectEqual(@as(f64, 0.0), monoMix(0.5, -0.5));
    try testing.expectEqual(@as(f64, 0.5), monoMix(0.5, 0.5));
}

test "bandValue is Rekordbox's 7-bit envelope quantizer" {
    try testing.expectEqual(@as(u7, 0), bandValue(0.0));
    try testing.expectEqual(@as(u7, 0), bandValue(1.0 / 127.0 - 1e-9));
    try testing.expectEqual(@as(u7, 1), bandValue(1.0 / 127.0));
    try testing.expectEqual(@as(u7, 63), bandValue(0.5));
    try testing.expectEqual(@as(u7, 96), bandValue(96.0 / 127.0));
    try testing.expectEqual(@as(u7, 126), bandValue(0.999));
    try testing.expectEqual(@as(u7, 127), bandValue(1.0));
    try testing.expectEqual(@as(u7, 127), bandValue(2.0));
}

test "whitenessTone reproduces every probe tone's code" {
    try testing.expectEqual(@as(u3, 0), whitenessTone(0.0)); // DC
    try testing.expectEqual(@as(u3, 0), whitenessTone(100.0));
    try testing.expectEqual(@as(u3, 1), whitenessTone(120.0));
    try testing.expectEqual(@as(u3, 2), whitenessTone(160.0));
    try testing.expectEqual(@as(u3, 3), whitenessTone(190.0));
    try testing.expectEqual(@as(u3, 4), whitenessTone(220.0));
    try testing.expectEqual(@as(u3, 5), whitenessTone(250.0));
    try testing.expectEqual(@as(u3, 6), whitenessTone(350.0));
    try testing.expectEqual(@as(u3, 7), whitenessTone(500.0));
    try testing.expectEqual(@as(u3, 7), whitenessTone(20000.0));
}

test "colorShare is Rekordbox's 3-bit share quantizer" {
    try testing.expectEqual(@as(u3, 0), colorShare(0.0));
    try testing.expectEqual(@as(u3, 0), colorShare(1.0 / 7.0 - 1e-9));
    try testing.expectEqual(@as(u3, 1), colorShare(1.0 / 7.0));
    try testing.expectEqual(@as(u3, 3), colorShare(0.5));
    try testing.expectEqual(@as(u3, 6), colorShare(6.0 / 7.0));
    try testing.expectEqual(@as(u3, 7), colorShare(1.0));
    try testing.expectEqual(@as(u3, 7), colorShare(1.5));
    // Just under the saturation edge.
    try testing.expectEqual(@as(u3, 6), colorShare(6.0 / 7.0 + 1e-9));
}

test "whitenessRatio is the LPF150 peak-ratio ladder" {
    // Real analyzer columns (tones, filtered noise, silence).
    const cases = [_]struct { fp: u16, pk: u16, want: u3 }{
        .{ .fp = 14971, .pk = 16383, .want = 0 }, // 100 Hz tone
        .{ .fp = 13285, .pk = 16383, .want = 1 }, // 127 Hz
        .{ .fp = 10634, .pk = 16383, .want = 2 }, // 162 Hz
        .{ .fp = 7621, .pk = 16383, .want = 4 }, // 207 Hz
        .{ .fp = 5044, .pk = 16383, .want = 5 }, // 264 Hz
        .{ .fp = 3201, .pk = 16383, .want = 6 }, // 336 Hz
        .{ .fp = 1995, .pk = 16383, .want = 7 }, // 428 Hz
        .{ .fp = 3740, .pk = 19613, .want = 6 }, // LP1k noise column
        .{ .fp = 1554, .pk = 22701, .want = 7 }, // LP10k noise column
        .{ .fp = 0, .pk = 0, .want = 7 }, // digital silence
    };
    for (cases) |c| try testing.expectEqual(c.want, whitenessRatio(c.fp, c.pk));
}

test "detailHeightCode is the coded two-stage truncation" {
    // Real analyzer columns (track peak 32767).
    const cases = [_]struct { p: u16, t: u16, want: u5 }{
        .{ .p = 16383, .t = 32767, .want = 7 },
        .{ .p = 0, .t = 32767, .want = 0 },
        .{ .p = 19613, .t = 32767, .want = 11 },
        .{ .p = 22701, .t = 32767, .want = 15 },
    };
    for (cases) |c| try testing.expectEqual(c.want, detailHeightCode(c.p, c.t));
    try testing.expectEqual(@as(u5, 31), detailHeightCode(32767, 32767));
    try testing.expectEqual(@as(u5, 0), detailHeightCode(5, 0)); // silent track
}

test "pwv7BandLinear reproduces the coded b0/b1 quantizer" {
    // Real (envelope, scale) pairs, scale at the 0.8 clamp floor.
    const cases = [_]struct { env: u16, sc: u16, want: u8 }{
        .{ .env = 318, .sc = 80, .want = 0 },
        .{ .env = 6741, .sc = 80, .want = 21 },
        .{ .env = 14439, .sc = 80, .want = 45 },
        .{ .env = 624, .sc = 80, .want = 1 },
        .{ .env = 15091, .sc = 80, .want = 47 },
        .{ .env = 30609, .sc = 80, .want = 95 },
    };
    for (cases) |c| try testing.expectEqual(c.want, pwv7BandLinear(c.env, c.sc));
}

test "pwv7BandQuadratic reproduces the coded b2 transform" {
    // Real pairs, adaptive scale 1.04: 64·(1−cos(π·x)) — quadratic at
    // small x, saturating at 128·scale.
    const cases = [_]struct { env: u16, sc: u16, want: u8 }{
        .{ .env = 16, .sc = 500, .want = 0 },
        .{ .env = 8867, .sc = 104, .want = 22 },
        .{ .env = 10452, .sc = 104, .want = 30 },
        .{ .env = 13246, .sc = 104, .want = 46 },
        .{ .env = 14778, .sc = 104, .want = 56 },
        .{ .env = 17972, .sc = 104, .want = 76 },
        .{ .env = 17757, .sc = 104, .want = 75 },
    };
    for (cases) |c| try testing.expectEqual(c.want, pwv7BandQuadratic(c.env, c.sc));
}

test "pwv5Colors is the coded byte>>5 law with corrections" {
    // Real channel triplets (tones, combos, silence).
    const cases = [_]struct { r: u16, g: u16, b: u16, want: ColorCodes }{
        .{ .r = 9536, .g = 726, .b = 149, .want = .{ .red = 7, .green = 0, .blue = 0 } },
        .{ .r = 8283, .g = 3425, .b = 3602, .want = .{ .red = 7, .green = 2, .blue = 4 } },
        .{ .r = 0, .g = 0, .b = 0, .want = .{ .red = 7, .green = 7, .blue = 7 } },
        .{ .r = 455, .g = 9065, .b = 9220, .want = .{ .red = 0, .green = 5, .blue = 7 } },
        .{ .r = 535, .g = 9719, .b = 3541, .want = .{ .red = 0, .green = 6, .blue = 3 } },
    };
    for (cases) |c| {
        const got = pwv5Colors(c.r, c.g, c.b);
        try testing.expectEqual(c.want.red, got.red);
        try testing.expectEqual(c.want.green, got.green);
        try testing.expectEqual(c.want.blue, got.blue);
    }
}

test "waveMonoMix is the magnitude-branch WaveCreator mix" {
    // Anti-phase keeps full magnitude (the larger-magnitude pick) where
    // `monoMix` would cancel; near-identical channels pick the larger one.
    try testing.expectEqual(@as(f64, 0.5), waveMonoMix(0.5, 0.5));
    try testing.expectEqual(@as(f64, -0.5), waveMonoMix(0.5, -0.5));
    try testing.expectEqual(@as(f64, 0.25), waveMonoMix(0.5, 0.0));
    try testing.expectEqual(@as(f64, 0.25), waveMonoMix(0.0, 0.5));
    try testing.expectEqual(@as(f64, 0.3005), waveMonoMix(0.3, 0.3005));
    try testing.expectEqual(@as(f64, -0.2), waveMonoMix(-0.1995, -0.2));
}

// ------------------------------------------------------------------------
// PCM analysis route (analysis.zig)
// ------------------------------------------------------------------------
