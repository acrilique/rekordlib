/* This Source Code Form is subject to the terms of the Mozilla Public License,
 * v. 2.0. If a copy of the MPL was not distributed with this file, You can
 * obtain one at https://mozilla.org/MPL/2.0/. */

/* rekordlib's C API: read, edit and create Rekordbox device exports.
 *
 * Link against the static library `rekordlib` (`zig build` installs it
 * next to this header) and the C library.
 *
 * Conventions:
 *
 * - Errors. Every function that can fail returns an rl_status and hands its
 *   result out through out-pointers. On failure the out-pointers are zeroed
 *   and rl_last_error_message() says what failed.
 * - Strings. An rl_str is a pointer and a length: UTF-8, not NUL-terminated.
 *   Strings passed in are borrowed for the call only.
 * - Lifetimes. A pointer a function hands out (a track, an array, any
 *   string inside them) is owned by the object it came from and stays valid
 *   until the next call of that same function on that object, or until the
 *   object is closed or freed. Copy what must outlive that. An rl_track_iter
 *   and an rl_analysis are the caller's, and have their own free function.
 * - Threads. An rl_export and everything obtained from it must be used by
 *   one thread at a time. Separate handles are independent.
 * - Ids. Tracks, playlist nodes, history sessions and tags are named by
 *   uint32_t ids, each kind in its own id space.
 * - Stability. Before 1.0 the ABI may change between releases: build the
 *   header and the library from the same version.
 *
 * src/c_api.zig implements this header and checks it at compile time. */

#ifndef REKORDLIB_H
#define REKORDLIB_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#include "rekordlib_settings.h"

#ifdef __cplusplus
extern "C" {
#endif

/* --- status ------------------------------------------------------------- */

typedef enum rl_status {
    RL_OK = 0,
    /* A NULL where a pointer is required, or a value out of its range. */
    RL_INVALID_ARGUMENT = 1,
    RL_OUT_OF_MEMORY = 2,
    /* The file system refused: a missing file, a denied access, a full
     * disk. The error message names the cause. */
    RL_IO = 3,
    /* The root has no PIONEER directory. */
    RL_NOT_AN_EXPORT = 4,
    /* rl_export_create found a database under the root already. */
    RL_EXPORT_ALREADY_EXISTS = 5,
    /* The root has a PIONEER directory but neither export.pdb nor
     * exportLibrary.db (the latter is not read by a build without
     * OneLibrary support). */
    RL_DATABASE_NOT_FOUND = 6,
    /* A file of the export does not parse. */
    RL_CORRUPT = 7,
    /* A file over the library's read cap, or a table or id space that is
     * full. */
    RL_TOO_LARGE = 8,
    /* SQLite failed on exportLibrary.db, or its schema is not the one this
     * library knows. */
    RL_SQLITE = 9,
    /* A string that is not valid UTF-8, or that the format cannot encode. */
    RL_INVALID_ENCODING = 10,
    /* A string longer than the format stores. */
    RL_TOO_LONG = 11,
    RL_INVALID_PATH = 12,
    /* Another track already has the file path. */
    RL_DUPLICATE_PATH = 13,
    /* The new file path's analysis directory belongs to another track. */
    RL_ANALYSIS_PATH_COLLISION = 14,
    RL_UNKNOWN_TRACK = 15,
    RL_UNKNOWN_PLAYLIST = 16,
    /* A folder's id where a playlist's is needed. */
    RL_NOT_A_PLAYLIST = 17,
    /* A playlist's id where a folder's is needed. */
    RL_NOT_A_FOLDER = 18,
    /* A folder moved into itself or its own subtree. */
    RL_CYCLIC_MOVE = 19,
    RL_UNKNOWN_HISTORY_SESSION = 20,
    RL_UNKNOWN_TAG = 21,
    /* A category's id where a tag's is needed. */
    RL_NOT_A_TAG = 22,
    RL_UNKNOWN_TAG_CATEGORY = 23,
    /* A tag's id where a category's is needed. */
    RL_NOT_A_TAG_CATEGORY = 24,
    RL_DUPLICATE_NAME = 25,
    RL_EMPTY_NAME = 26
} rl_status;

/* What the last failed call on this thread reported: the name of the error
 * and, where there is one, a detail such as SQLite's own message.
 * NUL-terminated, valid until the next failed call on this thread. A call
 * that succeeds leaves it alone. */
const char *rl_last_error_message(void);

/* The name of a status, such as "unknown_track". A static string. */
const char *rl_status_name(rl_status status);

/* --- strings ------------------------------------------------------------ */

/* A string: `len` bytes of UTF-8 at `ptr`, not NUL-terminated. On input,
 * `ptr` may be NULL when `len` is 0. On output, `ptr` is never NULL. */
typedef struct rl_str {
    const char *ptr;
    size_t len;
} rl_str;

/* The rl_str of a NUL-terminated string; NULL gives the empty string. */
static inline rl_str rl_str_c(const char *cstr) {
    rl_str s;
    s.ptr = cstr;
    s.len = cstr ? strlen(cstr) : 0;
    return s;
}

/* --- the export handle -------------------------------------------------- */

/* A device export: the directory that holds PIONEER and Contents. Edits
 * stay in memory until rl_export_save. */
typedef struct rl_export rl_export;

/* Opens the export at `root`, a host path. Nothing is parsed yet: a
 * database that does not parse fails the first call that reads it. */
rl_status rl_export_open(rl_str root, rl_export **out);

typedef struct rl_create_options {
    /* The creation date stamped into exportLibrary.db, as Rekordbox writes
     * it: YYYY-MM-DD. May be empty; the library reads no clock. */
    rl_str created_date;
} rl_create_options;

/* Builds a fresh export in memory, to land under `root` at the first
 * rl_export_save. Fails with
 * RL_EXPORT_ALREADY_EXISTS when the root already carries a database.
 * `options` may be NULL. */
rl_status rl_export_create(rl_str root, const rl_create_options *options, rl_export **out);

/* Frees the handle and everything it handed out. Unsaved edits are
 * discarded. Iterators over the export must be freed first. NULL is
 * allowed. */
void rl_export_close(rl_export *e);

/* Writes every pending edit to disk, each file through a temporary file and
 * a rename, the database index last. The only call that writes. */
rl_status rl_export_save(rl_export *e);

/* The root path the handle was opened with, valid until rl_export_close. */
rl_str rl_export_root(const rl_export *e);

/* --- tracks: reads ------------------------------------------------------ */

/* Track colors (rl_track.color). */
enum {
    RL_COLOR_NONE = 0,
    RL_COLOR_PINK = 1,
    RL_COLOR_RED = 2,
    RL_COLOR_ORANGE = 3,
    RL_COLOR_YELLOW = 4,
    RL_COLOR_GREEN = 5,
    RL_COLOR_AQUA = 6,
    RL_COLOR_BLUE = 7,
    RL_COLOR_PURPLE = 8
};

/* Audio file types (rl_track.file_type). Other values pass through. */
enum {
    RL_FILE_TYPE_UNKNOWN = 0,
    RL_FILE_TYPE_MP3 = 1,
    RL_FILE_TYPE_M4A = 4,
    RL_FILE_TYPE_FLAC = 5,
    RL_FILE_TYPE_WAV = 11,
    RL_FILE_TYPE_AIFF = 12
};

/* A track as the export stores it. Read-only. */
typedef struct rl_track {
    rl_str title;
    rl_str artist;
    rl_str album;
    rl_str genre;
    /* Musical key, in the spelling the export stores. */
    rl_str key;
    /* Record label. */
    rl_str label;
    rl_str composer;
    rl_str remixer;
    rl_str orig_artist;
    rl_str lyricist;
    rl_str comment;
    rl_str isrc;
    rl_str mix_name;
    rl_str release_date;
    rl_str date_added;
    rl_str message;
    /* Device path of the audio file, such as /Contents/a.mp3. */
    rl_str file_path;
    rl_str filename;
    /* Device path of the artwork thumbnail; empty when there is none. */
    rl_str artwork_device_path;
    rl_str analyze_date;
    /* OneLibrary-only from here to information_update_count. */
    rl_str subtitle;
    /* Meaningful when has_title_for_search. */
    rl_str title_for_search;
    rl_str kuvo_delivery_comment;
    /* Meaningful when has_date_created. */
    rl_str date_created;
    /* Each meaningful when its has_ flag is set. */
    int64_t cue_update_count;
    int64_t analysis_data_update_count;
    int64_t information_update_count;
    uint32_t id;
    /* Tempo in BPM. */
    float tempo;
    /* Bitrate in kbps. */
    uint32_t bitrate;
    /* Sample rate in Hz. */
    uint32_t sample_rate;
    /* File size in bytes. */
    uint32_t file_size;
    uint32_t track_number;
    /* Bits per sample. */
    uint16_t sample_depth;
    uint16_t duration_secs;
    uint16_t disc_number;
    uint16_t year;
    uint16_t play_count;
    /* An RL_FILE_TYPE_ value. */
    uint16_t file_type;
    /* Star rating, 0 to 5. */
    uint8_t rating;
    /* An RL_COLOR_ value. */
    uint8_t color;
    /* Whether a OneLibrary row backs the track. The OneLibrary-only
     * fields are empty when none does. */
    bool in_one_library;
    bool autoload_hotcues;
    bool publish_track_information;
    /* Whether the track names an analysis file. */
    bool has_analysis;
    bool kuvo_delivery_on;
    bool has_title_for_search;
    bool has_date_created;
    bool has_cue_update_count;
    bool has_analysis_data_update_count;
    bool has_information_update_count;
} rl_track;

/* An iterator over an export's tracks. */
typedef struct rl_track_iter rl_track_iter;

/* Starts iterating the export's tracks. Free the iterator with
 * rl_track_iter_free. Editing the export invalidates it: finish iterating
 * first. */
rl_status rl_export_tracks(rl_export *e, rl_track_iter **out);

/* The next track, or NULL in `*out` once the tracks are exhausted. The
 * track is valid until the next call on this iterator. */
rl_status rl_track_iter_next(rl_track_iter *iter, const rl_track **out);

/* NULL is allowed. */
void rl_track_iter_free(rl_track_iter *iter);

/* The track with device path `path`, the track with id `id`, and the first
 * track titled `title`. `*out` is NULL when there is none. */
rl_status rl_export_track_by_path(rl_export *e, rl_str path, const rl_track **out);
rl_status rl_export_track_by_id(rl_export *e, uint32_t id, const rl_track **out);
rl_status rl_export_track_by_title(rl_export *e, rl_str title, const rl_track **out);

/* --- playlists, history and tags: reads --------------------------------- */

/* The parent of the top-level playlist nodes. Not a node itself. */
#define RL_PLAYLIST_ROOT 0

/* A node of the playlist tree: a playlist or a folder. */
typedef struct rl_playlist_node {
    rl_str name;
    uint32_t id;
    /* The folder the node is in, or RL_PLAYLIST_ROOT. */
    uint32_t parent_id;
    /* 0 for a top-level node. */
    uint32_t depth;
    bool is_folder;
} rl_playlist_node;

/* The playlist tree, flattened in display order: every folder is followed
 * by everything under it. */
rl_status rl_export_playlists(rl_export *e, const rl_playlist_node **out, size_t *out_len);

/* The track ids of a playlist's entries, in order. A track may appear more
 * than once. */
rl_status rl_export_playlist_track_ids(rl_export *e, uint32_t playlist, const uint32_t **out, size_t *out_len);

/* A play-history session, as a player records one per mount. */
typedef struct rl_history_session {
    rl_str name;
    uint32_t id;
} rl_history_session;

/* The play-history sessions, in the order they were created. */
rl_status rl_export_history_sessions(rl_export *e, const rl_history_session **out, size_t *out_len);

/* The track ids of a history session's entries, in play order. */
rl_status rl_export_history_track_ids(rl_export *e, uint32_t history, const uint32_t **out, size_t *out_len);

/* A tag category or a tag. */
typedef struct rl_tag {
    rl_str name;
    uint32_t id;
    /* The category a tag is in; a category's own id. */
    uint32_t category_id;
    bool is_category;
} rl_tag;

/* The tag tree, flattened in position order: every category is followed by
 * its tags. */
rl_status rl_export_tags(rl_export *e, const rl_tag **out, size_t *out_len);

/* The ids of the tags a track carries. */
rl_status rl_export_track_tag_ids(rl_export *e, uint32_t track, const uint32_t **out, size_t *out_len);

/* --- analysis ----------------------------------------------------------- */

/* The analysis of one track: its beat grid, cues and waveforms, as the
 * ANLZ0000 files store them. Built by rl_analysis_build or read by
 * rl_export_track_analysis; freed by rl_analysis_free. Independent of any
 * export once obtained. */
typedef struct rl_analysis rl_analysis;

/* NULL is allowed. */
void rl_analysis_free(rl_analysis *analysis);

/* The analysis of track `id` as the next save would leave it; NULL in
 * `*out` when the track has none. The caller frees it. */
rl_status rl_export_track_analysis(rl_export *e, uint32_t id, rl_analysis **out);

/* One beat of the beat grid. */
typedef struct rl_beat {
    /* Position in milliseconds. */
    uint32_t time_ms;
    /* Tempo at the beat, in hundredths of a BPM. */
    uint16_t tempo_centi_bpm;
    /* Position in the bar, 1 to 4. */
    uint16_t beat_number;
} rl_beat;

/* The beat grid, valid until rl_analysis_free. */
rl_status rl_analysis_beats(rl_analysis *analysis, const rl_beat **out, size_t *out_len);

/* A memory cue or a hot cue, a point or a loop. */
typedef struct rl_cue {
    /* Empty when the analysis only has the older cue lists. */
    rl_str comment;
    /* 0 for a memory cue; 1 for hot cue A, 2 for B, and so on. */
    uint32_t hot_cue;
    /* Position in milliseconds. */
    uint32_t time_ms;
    /* Where a loop ends, in milliseconds; 0xFFFFFFFF for a point. */
    uint32_t loop_time_ms;
    /* Size of a quantized loop, as a fraction of a beat; 0 otherwise. */
    uint16_t loop_numerator;
    uint16_t loop_denominator;
    bool is_loop;
    /* An RL_COLOR_ value; set on memory cues. */
    uint8_t color;
    /* Rekordbox's hot cue color index, 0 for none. */
    uint8_t hot_cue_color_index;
    /* The hot cue's color; 0, 0, 0 for none. */
    uint8_t r;
    uint8_t g;
    uint8_t b;
} rl_cue;

/* The cues, memory cues first, valid until rl_analysis_free. */
rl_status rl_analysis_cues(rl_analysis *analysis, const rl_cue **out, size_t *out_len);

/* The waveforms an analysis can carry, and the bytes of one column:
 *
 * PREVIEW_MONO, DETAIL_MONO   1 byte: height in bits 0-4, whiteness in 5-7.
 * TINY_PREVIEW                1 byte: height in bits 0-3.
 * COLOR_PREVIEW               6 bytes: top extent, bottom extent, then the
 *                             energies of the wide low, low, mid and high
 *                             bands.
 * COLOR_DETAIL                2 bytes, big-endian: red in bits 13-15, green
 *                             in 10-12, blue in 7-9, height in 2-6.
 * BAND3_PREVIEW, BAND3_DETAIL 3 bytes: low, mid and high band.
 *
 * The previews have a fixed number of columns; the details have 150 columns
 * per second. */
typedef enum rl_waveform_kind {
    RL_WAVEFORM_KIND_PREVIEW_MONO = 0,
    RL_WAVEFORM_KIND_TINY_PREVIEW = 1,
    RL_WAVEFORM_KIND_DETAIL_MONO = 2,
    RL_WAVEFORM_KIND_COLOR_PREVIEW = 3,
    RL_WAVEFORM_KIND_COLOR_DETAIL = 4,
    RL_WAVEFORM_KIND_BAND3_PREVIEW = 5,
    RL_WAVEFORM_KIND_BAND3_DETAIL = 6
} rl_waveform_kind;

/* Bytes per column of a waveform kind; 0 for an unknown kind. */
size_t rl_waveform_column_size(rl_waveform_kind kind);

/* One waveform's columns: `*out_len_columns` columns of
 * rl_waveform_column_size(kind) bytes each at `*out`, valid until
 * rl_analysis_free. `*out` is NULL when the analysis has no such waveform. */
rl_status rl_analysis_waveform(rl_analysis *analysis, rl_waveform_kind kind, const uint8_t **out, size_t *out_len_columns);

/* The gain scales of the 3-band waveforms, in hundredths: low, mid, high.
 * False when the analysis has none. */
bool rl_analysis_band3_scales(const rl_analysis *analysis, uint16_t out[3]);

/* A marker of a sparse beat grid: a beat number at a sample offset. The
 * tempo is constant between two markers. */
typedef struct rl_beat_marker {
    double sample_offset;
    /* Beat number; may be negative (Rekordbox grids start at -4). Beats
     * 1, 5, 9 and so on are downbeats. */
    int32_t index;
} rl_beat_marker;

/* A cue to build, in samples. */
typedef struct rl_cue_input {
    rl_str label;
    double sample_offset;
    /* Loop end in samples; read when is_loop. */
    double loop_end;
    /* 0 for a memory cue; 1 for hot cue A, 2 for B, and so on. */
    uint32_t hot_cue;
    bool is_loop;
    uint8_t r;
    uint8_t g;
    uint8_t b;
} rl_cue_input;

/* The beats and cues of a track, positions in samples at `sample_rate`. */
typedef struct rl_performance_data {
    /* Length of the track in samples. Beats past it are dropped. */
    uint64_t sample_count;
    /* Tempo in BPM, applied to every beat; read when has_tempo. Otherwise
     * each grid segment derives its own. */
    double tempo;
    /* Sample offset of the main cue; read when has_main_cue. */
    double main_cue;
    const rl_beat_marker *beatgrid;
    size_t len_beatgrid;
    const rl_cue_input *cues;
    size_t len_cues;
    uint32_t sample_rate;
    bool has_tempo;
    bool has_main_cue;
} rl_performance_data;

typedef enum rl_pcm_layout {
    /* `samples` holds one channel. */
    RL_PCM_MONO = 0,
    /* `samples` holds left and right samples in turn. */
    RL_PCM_INTERLEAVED = 1,
    /* `samples` holds the left channel and `right` the right one. */
    RL_PCM_PLANAR = 2
} rl_pcm_layout;

/* Decoded audio: 32-bit float samples in [-1, 1) at 44100 Hz, the only rate
 * the waveform analysis supports. The library does not decode or resample. */
typedef struct rl_pcm {
    const float *samples;
    /* Read when the layout is RL_PCM_PLANAR. */
    const float *right;
    /* Number of floats at `samples` (and at `right`). */
    size_t len_samples;
    rl_pcm_layout layout;
} rl_pcm;

/* Builds an analysis from beats and cues and, when `pcm` is not NULL, the
 * waveforms analysed from it. Without `pcm` the analysis has no waveforms.
 * The inputs are borrowed for the call only. */
rl_status rl_analysis_build(const rl_performance_data *pd, const rl_pcm *pcm, rl_analysis **out);

/* The BPM range of the beat analysis, Rekordbox's Preferences > Analysis >
 * BPM Range: a tempo found below the range is doubled into it, one above it
 * halved. A tempo that doubling would carry past the range stays as found. */
typedef enum rl_tempo_range {
    /* Rekordbox's default. */
    RL_TEMPO_RANGE_70_180 = 1,
    RL_TEMPO_RANGE_48_95 = 2,
    RL_TEMPO_RANGE_58_115 = 3,
    RL_TEMPO_RANGE_68_135 = 4,
    RL_TEMPO_RANGE_78_155 = 5,
    RL_TEMPO_RANGE_88_175 = 6,
    RL_TEMPO_RANGE_98_195 = 7,
    RL_TEMPO_RANGE_108_215 = 8,
    RL_TEMPO_RANGE_118_235 = 9,
    RL_TEMPO_RANGE_128_255 = 10
} rl_tempo_range;

/* Like rl_analysis_build, with the beat grid analysed from `pcm` as well,
 * the way Rekordbox's analysis lays it in its Normal mode: one tempo and
 * evenly spaced beats. The beat grid and the tempo of `pd` are not read.
 * `*out_tempo`, when not NULL, receives the track tempo in BPM, the value
 * for the track's row; it is 0, and the analysis has no beat grid, when no
 * beat was found. */
rl_status rl_analysis_build_with_beatgrid(const rl_performance_data *pd, const rl_pcm *pcm, rl_tempo_range tempo_range, double *out_tempo, rl_analysis **out);

/* One 150 Hz waveform column of another format: band energies, 0 to 255. */
typedef struct rl_band {
    uint8_t low;
    uint8_t mid;
    uint8_t high;
    /* The column's overall amplitude, or 0 to derive it from the bands. */
    uint8_t peak;
} rl_band;

/* Like rl_analysis_build, with waveforms approximated from 3-band data
 * instead of analysed from audio. */
rl_status rl_analysis_build_from_bands(const rl_performance_data *pd, const rl_band *bands, size_t len, rl_analysis **out);

/* --- tracks: writes ----------------------------------------------------- */

/* A track to add. Initialize with rl_track_input_init, then set what is
 * known; fields are as in rl_track. */
typedef struct rl_track_input {
    rl_str title;
    rl_str artist;
    rl_str album;
    rl_str genre;
    rl_str key;
    rl_str label;
    rl_str composer;
    rl_str remixer;
    rl_str orig_artist;
    rl_str lyricist;
    rl_str comment;
    rl_str isrc;
    rl_str mix_name;
    rl_str release_date;
    rl_str date_added;
    rl_str message;
    /* Device path of the audio file, such as /Contents/a.mp3. The library
     * does not copy the audio file. */
    rl_str file_path;
    /* Defaults to the last component of file_path. */
    rl_str filename;
    /* Device path of the artwork thumbnail; see rl_artwork_spec. */
    rl_str artwork_device_path;
    rl_str analyze_date;
    /* OneLibrary-only from here to information_update_count. */
    rl_str subtitle;
    /* Read when has_title_for_search. */
    rl_str title_for_search;
    rl_str kuvo_delivery_comment;
    /* Read when has_date_created; date_added stands in otherwise. */
    rl_str date_created;
    /* The track's analysis, or NULL. Its files are written at the next
     * save. Borrowed for the call only. */
    const rl_analysis *analysis;
    /* Each read when its has_ flag is set. */
    int64_t cue_update_count;
    int64_t analysis_data_update_count;
    int64_t information_update_count;
    float tempo;
    uint32_t bitrate;
    uint32_t sample_rate;
    uint32_t file_size;
    uint32_t track_number;
    uint16_t sample_depth;
    uint16_t duration_secs;
    uint16_t disc_number;
    uint16_t year;
    uint16_t play_count;
    uint16_t file_type;
    uint8_t rating;
    uint8_t color;
    bool autoload_hotcues;
    /* True after rl_track_input_init. */
    bool publish_track_information;
    /* True after rl_track_input_init. */
    bool kuvo_delivery_on;
    bool has_title_for_search;
    bool has_date_created;
    bool has_cue_update_count;
    bool has_analysis_data_update_count;
    bool has_information_update_count;
} rl_track_input;

/* Sets every field to its default: zero, except the two flags that default
 * to true. */
void rl_track_input_init(rl_track_input *input);

/* Adds a track. A track whose non-empty file_path the export already has is
 * not added again: its id comes back with `*out_is_new` false, and nothing
 * changes. `out_id` and `out_is_new` may be NULL. */
rl_status rl_export_add_track(rl_export *e, const rl_track_input *input, uint32_t *out_id, bool *out_is_new);

/* The fields of an rl_track_patch, for its `set` mask. */
#define RL_PATCH_TITLE (1ULL << 0)
#define RL_PATCH_ARTIST (1ULL << 1)
#define RL_PATCH_ALBUM (1ULL << 2)
#define RL_PATCH_GENRE (1ULL << 3)
#define RL_PATCH_KEY (1ULL << 4)
#define RL_PATCH_LABEL (1ULL << 5)
#define RL_PATCH_COMPOSER (1ULL << 6)
#define RL_PATCH_REMIXER (1ULL << 7)
#define RL_PATCH_ORIG_ARTIST (1ULL << 8)
#define RL_PATCH_COMMENT (1ULL << 9)
#define RL_PATCH_ISRC (1ULL << 10)
#define RL_PATCH_LYRICIST (1ULL << 11)
#define RL_PATCH_MIX_NAME (1ULL << 12)
#define RL_PATCH_RELEASE_DATE (1ULL << 13)
#define RL_PATCH_DATE_ADDED (1ULL << 14)
#define RL_PATCH_MESSAGE (1ULL << 15)
#define RL_PATCH_FILE_PATH (1ULL << 16)
#define RL_PATCH_ANALYSIS (1ULL << 17)
#define RL_PATCH_ARTWORK_DEVICE_PATH (1ULL << 18)
#define RL_PATCH_TEMPO (1ULL << 19)
#define RL_PATCH_BITRATE (1ULL << 20)
#define RL_PATCH_SAMPLE_RATE (1ULL << 21)
#define RL_PATCH_SAMPLE_DEPTH (1ULL << 22)
#define RL_PATCH_DURATION_SECS (1ULL << 23)
#define RL_PATCH_FILE_SIZE (1ULL << 24)
#define RL_PATCH_TRACK_NUMBER (1ULL << 25)
#define RL_PATCH_DISC_NUMBER (1ULL << 26)
#define RL_PATCH_YEAR (1ULL << 27)
#define RL_PATCH_PLAY_COUNT (1ULL << 28)
#define RL_PATCH_RATING (1ULL << 29)
#define RL_PATCH_COLOR (1ULL << 30)
#define RL_PATCH_FILE_TYPE (1ULL << 31)
#define RL_PATCH_AUTOLOAD_HOTCUES (1ULL << 32)
#define RL_PATCH_PUBLISH_TRACK_INFORMATION (1ULL << 33)
#define RL_PATCH_ANALYZE_DATE (1ULL << 34)
#define RL_PATCH_SUBTITLE (1ULL << 35)
#define RL_PATCH_TITLE_FOR_SEARCH (1ULL << 36)
#define RL_PATCH_KUVO_DELIVERY_ON (1ULL << 37)
#define RL_PATCH_KUVO_DELIVERY_COMMENT (1ULL << 38)
#define RL_PATCH_DATE_CREATED (1ULL << 39)
#define RL_PATCH_CUE_UPDATE_COUNT (1ULL << 40)
#define RL_PATCH_ANALYSIS_DATA_UPDATE_COUNT (1ULL << 41)
#define RL_PATCH_INFORMATION_UPDATE_COUNT (1ULL << 42)

/* Changes to a track. Only the fields whose RL_PATCH_ bit is in `set` are
 * read; the rest of the track stays as it is. A set string that is empty
 * clears the field. Setting file_path renames the track, and its analysis
 * files move at the next save. Setting analysis replaces the track's
 * analysis files wholesale. */
typedef struct rl_track_patch {
    uint64_t set;
    rl_str title;
    rl_str artist;
    rl_str album;
    rl_str genre;
    rl_str key;
    rl_str label;
    rl_str composer;
    rl_str remixer;
    rl_str orig_artist;
    rl_str comment;
    rl_str isrc;
    rl_str lyricist;
    rl_str mix_name;
    rl_str release_date;
    rl_str date_added;
    rl_str message;
    rl_str file_path;
    rl_str artwork_device_path;
    rl_str analyze_date;
    rl_str subtitle;
    rl_str title_for_search;
    rl_str kuvo_delivery_comment;
    rl_str date_created;
    const rl_analysis *analysis;
    int64_t cue_update_count;
    int64_t analysis_data_update_count;
    int64_t information_update_count;
    float tempo;
    uint32_t bitrate;
    uint32_t sample_rate;
    uint32_t file_size;
    uint32_t track_number;
    uint16_t sample_depth;
    uint16_t duration_secs;
    uint16_t disc_number;
    uint16_t year;
    uint16_t play_count;
    uint16_t file_type;
    uint8_t rating;
    uint8_t color;
    bool autoload_hotcues;
    bool publish_track_information;
    bool kuvo_delivery_on;
} rl_track_patch;

rl_status rl_export_update_track(rl_export *e, uint32_t id, const rl_track_patch *patch);

/* Removes a track, with its playlist and history entries and its tags.
 * With `delete_analysis_files`, its analysis directory is deleted at the
 * next save, unless another track shares it. */
rl_status rl_export_remove_track(rl_export *e, uint32_t id, bool delete_analysis_files);

/* --- playlists: writes -------------------------------------------------- */

/* Creates a folder or a playlist at the end of `parent`: RL_PLAYLIST_ROOT
 * or a folder's id. `out_id` may be NULL. */
rl_status rl_export_create_playlist_folder(rl_export *e, rl_str name, uint32_t parent, uint32_t *out_id);
rl_status rl_export_create_playlist(rl_export *e, rl_str name, uint32_t parent, uint32_t *out_id);

/* Appends a track to a playlist. */
rl_status rl_export_add_track_to_playlist(rl_export *e, uint32_t playlist, uint32_t track);

/* Removes every entry of a track from a playlist. */
rl_status rl_export_remove_track_from_playlist(rl_export *e, uint32_t playlist, uint32_t track);

/* Replaces a playlist's entries with `tracks`, in that order: the way to
 * reorder a playlist. */
rl_status rl_export_set_playlist_tracks(rl_export *e, uint32_t playlist, const uint32_t *tracks, size_t len);

rl_status rl_export_rename_playlist_node(rl_export *e, uint32_t node, rl_str name);

/* Moves a playlist or a folder (with everything under it) to `position`
 * among the children of `new_parent`, counted from 0. A position past the
 * end appends. */
rl_status rl_export_move_playlist_node(rl_export *e, uint32_t node, uint32_t new_parent, size_t position);

/* Removes a playlist, or a folder with everything under it. The tracks
 * stay. */
rl_status rl_export_remove_playlist_node(rl_export *e, uint32_t node);

/* --- history: writes ---------------------------------------------------- */

/* `out_id` may be NULL. */
rl_status rl_export_create_history_session(rl_export *e, rl_str name, uint32_t *out_id);

/* Appends a track to a history session. Playing a track twice records two
 * entries. */
rl_status rl_export_add_track_to_history(rl_export *e, uint32_t history, uint32_t track);

rl_status rl_export_rename_history_session(rl_export *e, uint32_t history, rl_str name);

rl_status rl_export_remove_history_session(rl_export *e, uint32_t history);

/* --- tags: writes ------------------------------------------------------- */

/* The id of the category named `name`, created when the export has none.
 * `out_id` may be NULL. */
rl_status rl_export_get_or_create_tag_category(rl_export *e, rl_str name, uint32_t *out_id);

/* The id of the tag named `name` in a category, created when the category
 * has none. `out_id` may be NULL. */
rl_status rl_export_get_or_create_tag(rl_export *e, uint32_t category, rl_str name, uint32_t *out_id);

/* Puts tags on a track. One the track already carries is skipped. */
rl_status rl_export_add_tags_to_track(rl_export *e, uint32_t track, const uint32_t *tags, size_t len);

/* Takes tags off a track. The tags themselves stay. */
rl_status rl_export_remove_tags_from_track(rl_export *e, uint32_t track, const uint32_t *tags, size_t len);

/* Renames a tag or a category. */
rl_status rl_export_rename_tag(rl_export *e, uint32_t tag, rl_str name);

/* Moves a tag within its category, or a category among the categories, to
 * `position`, counted from 0. A position past the end appends. */
rl_status rl_export_move_tag(rl_export *e, uint32_t tag, size_t position);

/* Moves a tag to `position` in another category. */
rl_status rl_export_move_tag_to_category(rl_export *e, uint32_t tag, uint32_t category, size_t position);

/* Removes a tag from every track that carries it, or a category with all
 * of its tags. */
rl_status rl_export_remove_tag(rl_export *e, uint32_t tag);

/* --- settings ----------------------------------------------------------- */

/* Reads one setting: usually one of its value constants, but a file may
 * hold any byte. `*out_present` is false when the export lacks the
 * setting's file, or the file does not parse. A value set with
 * rl_export_set_setting and not yet saved is the one read. */
rl_status rl_export_get_setting(rl_export *e, rl_setting setting, uint8_t *out_value, bool *out_present);

/* Sets one setting, written at the next save. `value` is one of the
 * setting's value constants; any other byte is written as given, which a
 * player may not accept. The other settings of the file keep their values;
 * a file the export lacks is created with Rekordbox's defaults for them. */
rl_status rl_export_set_setting(rl_export *e, rl_setting setting, uint8_t value);

/* --- artwork ------------------------------------------------------------ */

/* The JPEG files the caller places on the device for the artwork with id
 * `id`: device paths, NUL-terminated, and the size of each image in pixels.
 * The library writes no image files. */
typedef struct rl_artwork_spec {
    /* Goes in rl_track_input.artwork_device_path. */
    char thumbnail_path[64];
    char medium_path[64];
    /* The copies exportLibrary.db names. */
    char ol_thumbnail_path[64];
    char ol_medium_path[64];
    uint16_t thumbnail_width;
    uint16_t thumbnail_height;
    uint16_t medium_width;
    uint16_t medium_height;
} rl_artwork_spec;

rl_status rl_artwork_spec_for(uint32_t id, rl_artwork_spec *out);

#ifdef __cplusplus
}
#endif

#endif /* REKORDLIB_H */
