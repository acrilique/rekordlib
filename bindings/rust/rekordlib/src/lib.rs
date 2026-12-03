// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

//! Read, edit and create Rekordbox device exports: a safe wrapper over
//! rekordlib's C API.
//!
//! An [`Export`] is the directory that holds `PIONEER` and `Contents`. Open
//! one with [`Export::open`] or build a fresh one with [`Export::create`];
//! edits stay in memory until [`Export::save`].
//!
//! ```no_run
//! use rekordlib::{Export, TrackPatch};
//!
//! let mut export = Export::open("/media/usb")?;
//! for track in export.tracks()? {
//!     let track = track?;
//!     println!("{} - {}", track.artist, track.title);
//! }
//! if let Some(track) = export.track_by_title("Some track")? {
//!     export.update_track(track.id, &TrackPatch { rating: Some(5), ..Default::default() })?;
//!     export.save()?;
//! }
//! # Ok::<(), rekordlib::Error>(())
//! ```
//!
//! Everything read from an export is copied into owned values, so nothing
//! borrows from the handle. An [`Export`] can move between threads but is
//! not shared between them.

use std::ffi::CStr;
use std::fmt;
use std::marker::PhantomData;
use std::path::Path;
use std::ptr;

/// The raw C API.
pub use rekordlib_sys as sys;

pub type Result<T> = std::result::Result<T, Error>;

// --- errors ------------------------------------------------------------------

/// Why a call failed. Mirrors the C API's `rl_status`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum Status {
    /// A value out of its range, or a path the platform cannot pass on.
    InvalidArgument,
    OutOfMemory,
    /// The file system refused: a missing file, a denied access, a full disk.
    Io,
    /// The root has no `PIONEER` directory.
    NotAnExport,
    /// [`Export::create`] found a database under the root already.
    ExportAlreadyExists,
    /// The root has a `PIONEER` directory but no database.
    DatabaseNotFound,
    /// A file of the export does not parse.
    Corrupt,
    /// A file over the library's read cap, or a table or id space that is full.
    TooLarge,
    /// SQLite failed on `exportLibrary.db`, or its schema is unknown.
    Sqlite,
    /// A string the format cannot encode.
    InvalidEncoding,
    /// A string longer than the format stores.
    TooLong,
    InvalidPath,
    /// Another track already has the file path.
    DuplicatePath,
    /// The new file path's analysis directory belongs to another track.
    AnalysisPathCollision,
    UnknownTrack,
    UnknownPlaylist,
    /// A folder's id where a playlist's is needed.
    NotAPlaylist,
    /// A playlist's id where a folder's is needed.
    NotAFolder,
    /// A folder moved into itself or its own subtree.
    CyclicMove,
    UnknownHistorySession,
    UnknownTag,
    /// A category's id where a tag's is needed.
    NotATag,
    UnknownTagCategory,
    /// A tag's id where a category's is needed.
    NotATagCategory,
    DuplicateName,
    EmptyName,
    /// A status this version of the crate does not know.
    Other(u32),
}

impl Status {
    fn from_raw(raw: sys::rl_status) -> Status {
        match raw {
            sys::RL_INVALID_ARGUMENT => Status::InvalidArgument,
            sys::RL_OUT_OF_MEMORY => Status::OutOfMemory,
            sys::RL_IO => Status::Io,
            sys::RL_NOT_AN_EXPORT => Status::NotAnExport,
            sys::RL_EXPORT_ALREADY_EXISTS => Status::ExportAlreadyExists,
            sys::RL_DATABASE_NOT_FOUND => Status::DatabaseNotFound,
            sys::RL_CORRUPT => Status::Corrupt,
            sys::RL_TOO_LARGE => Status::TooLarge,
            sys::RL_SQLITE => Status::Sqlite,
            sys::RL_INVALID_ENCODING => Status::InvalidEncoding,
            sys::RL_TOO_LONG => Status::TooLong,
            sys::RL_INVALID_PATH => Status::InvalidPath,
            sys::RL_DUPLICATE_PATH => Status::DuplicatePath,
            sys::RL_ANALYSIS_PATH_COLLISION => Status::AnalysisPathCollision,
            sys::RL_UNKNOWN_TRACK => Status::UnknownTrack,
            sys::RL_UNKNOWN_PLAYLIST => Status::UnknownPlaylist,
            sys::RL_NOT_A_PLAYLIST => Status::NotAPlaylist,
            sys::RL_NOT_A_FOLDER => Status::NotAFolder,
            sys::RL_CYCLIC_MOVE => Status::CyclicMove,
            sys::RL_UNKNOWN_HISTORY_SESSION => Status::UnknownHistorySession,
            sys::RL_UNKNOWN_TAG => Status::UnknownTag,
            sys::RL_NOT_A_TAG => Status::NotATag,
            sys::RL_UNKNOWN_TAG_CATEGORY => Status::UnknownTagCategory,
            sys::RL_NOT_A_TAG_CATEGORY => Status::NotATagCategory,
            sys::RL_DUPLICATE_NAME => Status::DuplicateName,
            sys::RL_EMPTY_NAME => Status::EmptyName,
            other => Status::Other(other),
        }
    }
}

/// A failed call: its [`Status`], and the library's message naming the cause.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Error {
    status: Status,
    message: String,
}

impl Error {
    pub fn status(&self) -> Status {
        self.status
    }

    /// The name of the underlying error and, where there is one, a detail
    /// such as SQLite's own message.
    pub fn message(&self) -> &str {
        &self.message
    }

    fn invalid(message: &str) -> Error {
        Error {
            status: Status::InvalidArgument,
            message: message.to_string(),
        }
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for Error {}

/// Turns a status into a `Result`, reading the message of a failure.
fn check(status: sys::rl_status) -> Result<()> {
    if status == sys::RL_OK {
        return Ok(());
    }
    // SAFETY: the message is a NUL-terminated string, valid until the next
    // failed call on this thread; it is copied before any other call.
    let message = unsafe { CStr::from_ptr(sys::rl_last_error_message()) };
    Err(Error {
        status: Status::from_raw(status),
        message: message.to_string_lossy().into_owned(),
    })
}

// --- strings and slices --------------------------------------------------------

fn str_in(s: &str) -> sys::rl_str {
    sys::rl_str {
        ptr: s.as_ptr().cast(),
        len: s.len(),
    }
}

/// # Safety
///
/// `s` must come from the library and still be valid.
unsafe fn str_out(s: sys::rl_str) -> String {
    if s.ptr.is_null() || s.len == 0 {
        return String::new();
    }
    let bytes = std::slice::from_raw_parts(s.ptr.cast::<u8>(), s.len);
    String::from_utf8_lossy(bytes).into_owned()
}

/// # Safety
///
/// `ptr` must be NULL or point at `len` valid values.
unsafe fn slice_out<'a, T>(ptr: *const T, len: usize) -> &'a [T] {
    if ptr.is_null() || len == 0 {
        &[]
    } else {
        std::slice::from_raw_parts(ptr, len)
    }
}

// --- ids ---------------------------------------------------------------------

macro_rules! id_type {
    ($(#[$doc:meta])* $name:ident) => {
        $(#[$doc])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
        #[repr(transparent)]
        pub struct $name(pub u32);
    };
}

id_type!(
    /// A track's id.
    TrackId
);
id_type!(
    /// The id of a playlist or of a playlist folder.
    PlaylistNodeId
);
id_type!(
    /// A play-history session's id.
    HistoryId
);
id_type!(
    /// The id of a tag or of a tag category.
    TagId
);

impl PlaylistNodeId {
    /// The parent of the top-level nodes. Not a node itself.
    pub const ROOT: PlaylistNodeId = PlaylistNodeId(sys::RL_PLAYLIST_ROOT);
}

/// Copies an id array the library handed out.
///
/// # Safety
///
/// `ptr` must be NULL or point at `len` ids, and `Id` must be one of the
/// transparent `u32` id types.
unsafe fn ids_out<Id: Copy>(ptr: *const u32, len: usize) -> Vec<Id> {
    slice_out(ptr.cast::<Id>(), len).to_vec()
}

// --- tracks --------------------------------------------------------------------

/// Track colors, as [`Track::color`] stores them.
pub mod color {
    pub const NONE: u8 = 0;
    pub const PINK: u8 = 1;
    pub const RED: u8 = 2;
    pub const ORANGE: u8 = 3;
    pub const YELLOW: u8 = 4;
    pub const GREEN: u8 = 5;
    pub const AQUA: u8 = 6;
    pub const BLUE: u8 = 7;
    pub const PURPLE: u8 = 8;
}

/// Audio file types, as [`Track::file_type`] stores them. Other values pass
/// through.
pub mod file_type {
    pub const UNKNOWN: u16 = 0;
    pub const MP3: u16 = 1;
    pub const M4A: u16 = 4;
    pub const FLAC: u16 = 5;
    pub const WAV: u16 = 11;
    pub const AIFF: u16 = 12;
}

/// A track as the export stores it.
#[derive(Debug, Clone, PartialEq)]
pub struct Track {
    pub id: TrackId,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub genre: String,
    /// Musical key, in the spelling the export stores.
    pub key: String,
    /// Record label.
    pub label: String,
    pub composer: String,
    pub remixer: String,
    pub orig_artist: String,
    pub lyricist: String,
    pub comment: String,
    pub isrc: String,
    pub mix_name: String,
    pub release_date: String,
    pub date_added: String,
    pub message: String,
    /// Device path of the audio file, such as `/Contents/a.mp3`.
    pub file_path: String,
    pub filename: String,
    /// Device path of the artwork thumbnail; empty when there is none.
    pub artwork_device_path: String,
    pub analyze_date: String,
    /// Tempo in BPM.
    pub tempo: f32,
    /// Bitrate in kbps.
    pub bitrate: u32,
    /// Sample rate in Hz.
    pub sample_rate: u32,
    /// Bits per sample.
    pub sample_depth: u16,
    pub duration_secs: u16,
    /// File size in bytes.
    pub file_size: u32,
    pub track_number: u32,
    pub disc_number: u16,
    pub year: u16,
    pub play_count: u16,
    /// Star rating, 0 to 5.
    pub rating: u8,
    /// One of the [`color`] values.
    pub color: u8,
    /// One of the [`file_type`] values.
    pub file_type: u16,
    pub autoload_hotcues: bool,
    pub publish_track_information: bool,
    /// Whether the track names an analysis file.
    pub has_analysis: bool,
    /// Whether a OneLibrary row backs the track. The fields below are
    /// empty when none does.
    pub in_one_library: bool,
    pub subtitle: String,
    pub title_for_search: Option<String>,
    pub kuvo_delivery_on: bool,
    pub kuvo_delivery_comment: String,
    pub date_created: Option<String>,
    pub cue_update_count: Option<i64>,
    pub analysis_data_update_count: Option<i64>,
    pub information_update_count: Option<i64>,
}

impl Track {
    /// # Safety
    ///
    /// `raw` must be a track the library handed out, still valid.
    unsafe fn from_raw(raw: &sys::rl_track) -> Track {
        Track {
            id: TrackId(raw.id),
            title: str_out(raw.title),
            artist: str_out(raw.artist),
            album: str_out(raw.album),
            genre: str_out(raw.genre),
            key: str_out(raw.key),
            label: str_out(raw.label),
            composer: str_out(raw.composer),
            remixer: str_out(raw.remixer),
            orig_artist: str_out(raw.orig_artist),
            lyricist: str_out(raw.lyricist),
            comment: str_out(raw.comment),
            isrc: str_out(raw.isrc),
            mix_name: str_out(raw.mix_name),
            release_date: str_out(raw.release_date),
            date_added: str_out(raw.date_added),
            message: str_out(raw.message),
            file_path: str_out(raw.file_path),
            filename: str_out(raw.filename),
            artwork_device_path: str_out(raw.artwork_device_path),
            analyze_date: str_out(raw.analyze_date),
            tempo: raw.tempo,
            bitrate: raw.bitrate,
            sample_rate: raw.sample_rate,
            sample_depth: raw.sample_depth,
            duration_secs: raw.duration_secs,
            file_size: raw.file_size,
            track_number: raw.track_number,
            disc_number: raw.disc_number,
            year: raw.year,
            play_count: raw.play_count,
            rating: raw.rating,
            color: raw.color,
            file_type: raw.file_type,
            autoload_hotcues: raw.autoload_hotcues,
            publish_track_information: raw.publish_track_information,
            has_analysis: raw.has_analysis,
            in_one_library: raw.in_one_library,
            subtitle: str_out(raw.subtitle),
            title_for_search: raw
                .has_title_for_search
                .then(|| str_out(raw.title_for_search)),
            kuvo_delivery_on: raw.kuvo_delivery_on,
            kuvo_delivery_comment: str_out(raw.kuvo_delivery_comment),
            date_created: raw.has_date_created.then(|| str_out(raw.date_created)),
            cue_update_count: raw.has_cue_update_count.then_some(raw.cue_update_count),
            analysis_data_update_count: raw
                .has_analysis_data_update_count
                .then_some(raw.analysis_data_update_count),
            information_update_count: raw
                .has_information_update_count
                .then_some(raw.information_update_count),
        }
    }
}

/// A track to add with [`Export::add_track`]. Start from
/// [`TrackInput::default`] and set what is known; fields are as in
/// [`Track`].
#[derive(Debug, Clone, Copy)]
pub struct TrackInput<'a> {
    pub title: &'a str,
    pub artist: &'a str,
    pub album: &'a str,
    pub genre: &'a str,
    pub key: &'a str,
    pub label: &'a str,
    pub composer: &'a str,
    pub remixer: &'a str,
    pub orig_artist: &'a str,
    pub lyricist: &'a str,
    pub comment: &'a str,
    pub isrc: &'a str,
    pub mix_name: &'a str,
    pub release_date: &'a str,
    pub date_added: &'a str,
    pub message: &'a str,
    /// Device path of the audio file, such as `/Contents/a.mp3`. The
    /// library does not copy the audio file.
    pub file_path: &'a str,
    /// Defaults to the last component of `file_path`.
    pub filename: &'a str,
    /// Device path of the artwork thumbnail; see [`artwork_spec`].
    pub artwork_device_path: &'a str,
    pub analyze_date: &'a str,
    /// The track's analysis. Its files are written at the next save.
    pub analysis: Option<&'a Analysis>,
    pub tempo: f32,
    pub bitrate: u32,
    pub sample_rate: u32,
    pub sample_depth: u16,
    pub duration_secs: u16,
    pub file_size: u32,
    pub track_number: u32,
    pub disc_number: u16,
    pub year: u16,
    pub play_count: u16,
    pub rating: u8,
    pub color: u8,
    pub file_type: u16,
    pub autoload_hotcues: bool,
    /// True by default.
    pub publish_track_information: bool,
    pub subtitle: &'a str,
    pub title_for_search: Option<&'a str>,
    /// True by default.
    pub kuvo_delivery_on: bool,
    pub kuvo_delivery_comment: &'a str,
    /// `date_added` stands in when `None`.
    pub date_created: Option<&'a str>,
    pub cue_update_count: Option<i64>,
    pub analysis_data_update_count: Option<i64>,
    pub information_update_count: Option<i64>,
}

impl Default for TrackInput<'_> {
    fn default() -> Self {
        TrackInput {
            title: "",
            artist: "",
            album: "",
            genre: "",
            key: "",
            label: "",
            composer: "",
            remixer: "",
            orig_artist: "",
            lyricist: "",
            comment: "",
            isrc: "",
            mix_name: "",
            release_date: "",
            date_added: "",
            message: "",
            file_path: "",
            filename: "",
            artwork_device_path: "",
            analyze_date: "",
            analysis: None,
            tempo: 0.0,
            bitrate: 0,
            sample_rate: 0,
            sample_depth: 0,
            duration_secs: 0,
            file_size: 0,
            track_number: 0,
            disc_number: 0,
            year: 0,
            play_count: 0,
            rating: 0,
            color: color::NONE,
            file_type: file_type::UNKNOWN,
            autoload_hotcues: false,
            publish_track_information: true,
            subtitle: "",
            title_for_search: None,
            kuvo_delivery_on: true,
            kuvo_delivery_comment: "",
            date_created: None,
            cue_update_count: None,
            analysis_data_update_count: None,
            information_update_count: None,
        }
    }
}

impl TrackInput<'_> {
    fn as_raw(&self) -> sys::rl_track_input {
        sys::rl_track_input {
            title: str_in(self.title),
            artist: str_in(self.artist),
            album: str_in(self.album),
            genre: str_in(self.genre),
            key: str_in(self.key),
            label: str_in(self.label),
            composer: str_in(self.composer),
            remixer: str_in(self.remixer),
            orig_artist: str_in(self.orig_artist),
            lyricist: str_in(self.lyricist),
            comment: str_in(self.comment),
            isrc: str_in(self.isrc),
            mix_name: str_in(self.mix_name),
            release_date: str_in(self.release_date),
            date_added: str_in(self.date_added),
            message: str_in(self.message),
            file_path: str_in(self.file_path),
            filename: str_in(self.filename),
            artwork_device_path: str_in(self.artwork_device_path),
            analyze_date: str_in(self.analyze_date),
            subtitle: str_in(self.subtitle),
            title_for_search: str_in(self.title_for_search.unwrap_or("")),
            kuvo_delivery_comment: str_in(self.kuvo_delivery_comment),
            date_created: str_in(self.date_created.unwrap_or("")),
            analysis: self.analysis.map_or(ptr::null(), |a| a.raw.cast_const()),
            cue_update_count: self.cue_update_count.unwrap_or(0),
            analysis_data_update_count: self.analysis_data_update_count.unwrap_or(0),
            information_update_count: self.information_update_count.unwrap_or(0),
            tempo: self.tempo,
            bitrate: self.bitrate,
            sample_rate: self.sample_rate,
            file_size: self.file_size,
            track_number: self.track_number,
            sample_depth: self.sample_depth,
            duration_secs: self.duration_secs,
            disc_number: self.disc_number,
            year: self.year,
            play_count: self.play_count,
            file_type: self.file_type,
            rating: self.rating,
            color: self.color,
            autoload_hotcues: self.autoload_hotcues,
            publish_track_information: self.publish_track_information,
            kuvo_delivery_on: self.kuvo_delivery_on,
            has_title_for_search: self.title_for_search.is_some(),
            has_date_created: self.date_created.is_some(),
            has_cue_update_count: self.cue_update_count.is_some(),
            has_analysis_data_update_count: self.analysis_data_update_count.is_some(),
            has_information_update_count: self.information_update_count.is_some(),
        }
    }
}

/// What [`Export::add_track`] did.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AddedTrack {
    pub id: TrackId,
    /// False when the export already had a track with the file path: that
    /// track's id is returned and nothing changed.
    pub is_new: bool,
}

/// Changes to a track, for [`Export::update_track`]. A `None` field leaves
/// the track as it is; an empty string clears the field. Setting `file_path`
/// renames the track, and its analysis files move at the next save. Setting
/// `analysis` replaces the track's analysis files wholesale.
#[derive(Debug, Clone, Copy, Default)]
pub struct TrackPatch<'a> {
    pub title: Option<&'a str>,
    pub artist: Option<&'a str>,
    pub album: Option<&'a str>,
    pub genre: Option<&'a str>,
    pub key: Option<&'a str>,
    pub label: Option<&'a str>,
    pub composer: Option<&'a str>,
    pub remixer: Option<&'a str>,
    pub orig_artist: Option<&'a str>,
    pub comment: Option<&'a str>,
    pub isrc: Option<&'a str>,
    pub lyricist: Option<&'a str>,
    pub mix_name: Option<&'a str>,
    pub release_date: Option<&'a str>,
    pub date_added: Option<&'a str>,
    pub message: Option<&'a str>,
    pub file_path: Option<&'a str>,
    pub analysis: Option<&'a Analysis>,
    pub artwork_device_path: Option<&'a str>,
    pub tempo: Option<f32>,
    pub bitrate: Option<u32>,
    pub sample_rate: Option<u32>,
    pub sample_depth: Option<u16>,
    pub duration_secs: Option<u16>,
    pub file_size: Option<u32>,
    pub track_number: Option<u32>,
    pub disc_number: Option<u16>,
    pub year: Option<u16>,
    pub play_count: Option<u16>,
    pub rating: Option<u8>,
    pub color: Option<u8>,
    pub file_type: Option<u16>,
    pub autoload_hotcues: Option<bool>,
    pub publish_track_information: Option<bool>,
    pub analyze_date: Option<&'a str>,
    pub subtitle: Option<&'a str>,
    pub title_for_search: Option<&'a str>,
    pub kuvo_delivery_on: Option<bool>,
    pub kuvo_delivery_comment: Option<&'a str>,
    pub date_created: Option<&'a str>,
    pub cue_update_count: Option<i64>,
    pub analysis_data_update_count: Option<i64>,
    pub information_update_count: Option<i64>,
}

impl TrackPatch<'_> {
    fn as_raw(&self) -> sys::rl_track_patch {
        // SAFETY: every field of the C struct is an integer, a float, a
        // bool or a nullable pointer, for all of which zero is a value.
        let mut raw: sys::rl_track_patch = unsafe { std::mem::zeroed() };
        macro_rules! strings {
            ($($field:ident $bit:ident),* $(,)?) => {$(
                if let Some(value) = self.$field {
                    raw.set |= sys::$bit as u64;
                    raw.$field = str_in(value);
                }
            )*};
        }
        macro_rules! values {
            ($($field:ident $bit:ident),* $(,)?) => {$(
                if let Some(value) = self.$field {
                    raw.set |= sys::$bit as u64;
                    raw.$field = value;
                }
            )*};
        }
        strings!(
            title RL_PATCH_TITLE,
            artist RL_PATCH_ARTIST,
            album RL_PATCH_ALBUM,
            genre RL_PATCH_GENRE,
            key RL_PATCH_KEY,
            label RL_PATCH_LABEL,
            composer RL_PATCH_COMPOSER,
            remixer RL_PATCH_REMIXER,
            orig_artist RL_PATCH_ORIG_ARTIST,
            comment RL_PATCH_COMMENT,
            isrc RL_PATCH_ISRC,
            lyricist RL_PATCH_LYRICIST,
            mix_name RL_PATCH_MIX_NAME,
            release_date RL_PATCH_RELEASE_DATE,
            date_added RL_PATCH_DATE_ADDED,
            message RL_PATCH_MESSAGE,
            file_path RL_PATCH_FILE_PATH,
            artwork_device_path RL_PATCH_ARTWORK_DEVICE_PATH,
            analyze_date RL_PATCH_ANALYZE_DATE,
            subtitle RL_PATCH_SUBTITLE,
            title_for_search RL_PATCH_TITLE_FOR_SEARCH,
            kuvo_delivery_comment RL_PATCH_KUVO_DELIVERY_COMMENT,
            date_created RL_PATCH_DATE_CREATED,
        );
        values!(
            tempo RL_PATCH_TEMPO,
            bitrate RL_PATCH_BITRATE,
            sample_rate RL_PATCH_SAMPLE_RATE,
            sample_depth RL_PATCH_SAMPLE_DEPTH,
            duration_secs RL_PATCH_DURATION_SECS,
            file_size RL_PATCH_FILE_SIZE,
            track_number RL_PATCH_TRACK_NUMBER,
            disc_number RL_PATCH_DISC_NUMBER,
            year RL_PATCH_YEAR,
            play_count RL_PATCH_PLAY_COUNT,
            rating RL_PATCH_RATING,
            color RL_PATCH_COLOR,
            file_type RL_PATCH_FILE_TYPE,
            autoload_hotcues RL_PATCH_AUTOLOAD_HOTCUES,
            publish_track_information RL_PATCH_PUBLISH_TRACK_INFORMATION,
            kuvo_delivery_on RL_PATCH_KUVO_DELIVERY_ON,
            cue_update_count RL_PATCH_CUE_UPDATE_COUNT,
            analysis_data_update_count RL_PATCH_ANALYSIS_DATA_UPDATE_COUNT,
            information_update_count RL_PATCH_INFORMATION_UPDATE_COUNT,
        );
        if let Some(analysis) = self.analysis {
            raw.set |= sys::RL_PATCH_ANALYSIS as u64;
            raw.analysis = analysis.raw.cast_const();
        }
        raw
    }
}

/// An iterator over an export's tracks, from [`Export::tracks`]. It borrows
/// the export mutably, so the export cannot be edited while it lives.
pub struct Tracks<'a> {
    raw: *mut sys::rl_track_iter,
    done: bool,
    _export: PhantomData<&'a mut Export>,
}

impl Iterator for Tracks<'_> {
    type Item = Result<Track>;

    fn next(&mut self) -> Option<Result<Track>> {
        if self.done {
            return None;
        }
        let mut out = ptr::null();
        // SAFETY: `raw` is a live iterator, and the track it hands out is
        // copied before the next call on it.
        let track = check(unsafe { sys::rl_track_iter_next(self.raw, &mut out) })
            .map(|()| unsafe { out.as_ref().map(|raw| Track::from_raw(raw)) });
        match track {
            Ok(Some(track)) => Some(Ok(track)),
            Ok(None) => {
                self.done = true;
                None
            }
            Err(err) => {
                self.done = true;
                Some(Err(err))
            }
        }
    }
}

impl Drop for Tracks<'_> {
    fn drop(&mut self) {
        // SAFETY: `raw` came from `rl_export_tracks` and is freed once.
        unsafe { sys::rl_track_iter_free(self.raw) }
    }
}

// --- playlists, history and tags -----------------------------------------------

/// A node of the playlist tree: a playlist or a folder.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PlaylistNode {
    pub id: PlaylistNodeId,
    /// The folder the node is in, or [`PlaylistNodeId::ROOT`].
    pub parent: PlaylistNodeId,
    /// 0 for a top-level node.
    pub depth: u32,
    pub is_folder: bool,
    pub name: String,
}

/// A play-history session, as a player records one per mount.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HistorySession {
    pub id: HistoryId,
    pub name: String,
}

/// A tag category or a tag.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Tag {
    pub id: TagId,
    /// The category a tag is in; a category's own id.
    pub category: TagId,
    pub is_category: bool,
    pub name: String,
}

// --- the export ----------------------------------------------------------------

/// Options of [`Export::create`].
#[derive(Debug, Clone, Copy, Default)]
pub struct CreateOptions<'a> {
    /// The creation date stamped into `exportLibrary.db`, as Rekordbox
    /// writes it: `YYYY-MM-DD`. May be empty; the library reads no clock.
    pub created_date: &'a str,
}

/// A device export: the directory that holds `PIONEER` and `Contents`.
/// Edits stay in memory until [`Export::save`]; dropping the export
/// discards what was not saved.
pub struct Export {
    raw: *mut sys::rl_export,
}

// SAFETY: the handle holds no thread-local state and is used through `&mut`
// or, for `root`, through a read of memory nothing mutates.
unsafe impl Send for Export {}

impl fmt::Debug for Export {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Export")
            .field("root", &self.root())
            .finish_non_exhaustive()
    }
}

impl Drop for Export {
    fn drop(&mut self) {
        // SAFETY: `raw` came from open or create and is closed once. Every
        // iterator borrows the export, so none is alive here.
        unsafe { sys::rl_export_close(self.raw) }
    }
}

fn path_in(path: &Path) -> sys::rl_str {
    let bytes = path.as_os_str().as_encoded_bytes();
    sys::rl_str {
        ptr: bytes.as_ptr().cast(),
        len: bytes.len(),
    }
}

impl Export {
    /// Opens the export at `root`. Nothing is parsed yet: a database that
    /// does not parse fails the first call that reads it.
    pub fn open(root: impl AsRef<Path>) -> Result<Export> {
        let mut raw = ptr::null_mut();
        // SAFETY: the path is borrowed for the call only.
        check(unsafe { sys::rl_export_open(path_in(root.as_ref()), &mut raw) })?;
        Ok(Export { raw })
    }

    /// Builds a fresh export in memory, to land under `root` at the first
    /// [`save`](Export::save). Fails with [`Status::ExportAlreadyExists`]
    /// when the root already carries a database.
    pub fn create(root: impl AsRef<Path>, options: &CreateOptions<'_>) -> Result<Export> {
        let raw_options = sys::rl_create_options {
            created_date: str_in(options.created_date),
        };
        let mut raw = ptr::null_mut();
        // SAFETY: the path and the options are borrowed for the call only.
        check(unsafe { sys::rl_export_create(path_in(root.as_ref()), &raw_options, &mut raw) })?;
        Ok(Export { raw })
    }

    /// Writes every pending edit to disk, each file through a temporary
    /// file and a rename, the database index last. The only call that
    /// writes.
    pub fn save(&mut self) -> Result<()> {
        // SAFETY: `raw` is a live handle, as in every method below.
        check(unsafe { sys::rl_export_save(self.raw) })
    }

    /// The root path the export was opened with.
    pub fn root(&self) -> String {
        unsafe { str_out(sys::rl_export_root(self.raw)) }
    }

    // --- tracks ---

    /// Iterates the export's tracks.
    pub fn tracks(&mut self) -> Result<Tracks<'_>> {
        let mut raw = ptr::null_mut();
        check(unsafe { sys::rl_export_tracks(self.raw, &mut raw) })?;
        Ok(Tracks {
            raw,
            done: false,
            _export: PhantomData,
        })
    }

    /// The track with device path `path`.
    pub fn track_by_path(&mut self, path: &str) -> Result<Option<Track>> {
        let mut out = ptr::null();
        check(unsafe { sys::rl_export_track_by_path(self.raw, str_in(path), &mut out) })?;
        // SAFETY: the track is valid until the next lookup, and copied here.
        Ok(unsafe { out.as_ref().map(|raw| Track::from_raw(raw)) })
    }

    pub fn track_by_id(&mut self, id: TrackId) -> Result<Option<Track>> {
        let mut out = ptr::null();
        check(unsafe { sys::rl_export_track_by_id(self.raw, id.0, &mut out) })?;
        Ok(unsafe { out.as_ref().map(|raw| Track::from_raw(raw)) })
    }

    /// The first track titled `title`. Titles are not unique.
    pub fn track_by_title(&mut self, title: &str) -> Result<Option<Track>> {
        let mut out = ptr::null();
        check(unsafe { sys::rl_export_track_by_title(self.raw, str_in(title), &mut out) })?;
        Ok(unsafe { out.as_ref().map(|raw| Track::from_raw(raw)) })
    }

    /// Adds a track. A track whose non-empty `file_path` the export already
    /// has is not added again.
    pub fn add_track(&mut self, input: &TrackInput<'_>) -> Result<AddedTrack> {
        let raw = input.as_raw();
        let mut id = 0;
        let mut is_new = false;
        check(unsafe { sys::rl_export_add_track(self.raw, &raw, &mut id, &mut is_new) })?;
        Ok(AddedTrack {
            id: TrackId(id),
            is_new,
        })
    }

    pub fn update_track(&mut self, id: TrackId, patch: &TrackPatch<'_>) -> Result<()> {
        let raw = patch.as_raw();
        check(unsafe { sys::rl_export_update_track(self.raw, id.0, &raw) })
    }

    /// Removes a track, with its playlist and history entries and its tags.
    /// With `delete_analysis_files`, its analysis directory is deleted at
    /// the next save, unless another track shares it.
    pub fn remove_track(&mut self, id: TrackId, delete_analysis_files: bool) -> Result<()> {
        check(unsafe { sys::rl_export_remove_track(self.raw, id.0, delete_analysis_files) })
    }

    /// The analysis of a track as the next save would leave it, or `None`
    /// when the track has none.
    pub fn track_analysis(&mut self, id: TrackId) -> Result<Option<Analysis>> {
        let mut raw = ptr::null_mut();
        check(unsafe { sys::rl_export_track_analysis(self.raw, id.0, &mut raw) })?;
        Ok(if raw.is_null() {
            None
        } else {
            Some(Analysis { raw })
        })
    }

    // --- playlists ---

    /// The playlist tree, flattened in display order: every folder is
    /// followed by everything under it.
    pub fn playlists(&mut self) -> Result<Vec<PlaylistNode>> {
        let mut out = ptr::null();
        let mut len = 0;
        check(unsafe { sys::rl_export_playlists(self.raw, &mut out, &mut len) })?;
        // SAFETY: the array is valid until the next call of the same
        // function, and copied here; so are the arrays of the reads below.
        let nodes = unsafe { slice_out(out, len) };
        Ok(nodes
            .iter()
            .map(|node| PlaylistNode {
                id: PlaylistNodeId(node.id),
                parent: PlaylistNodeId(node.parent_id),
                depth: node.depth,
                is_folder: node.is_folder,
                name: unsafe { str_out(node.name) },
            })
            .collect())
    }

    /// The tracks of a playlist's entries, in order. A track may appear
    /// more than once.
    pub fn playlist_track_ids(&mut self, playlist: PlaylistNodeId) -> Result<Vec<TrackId>> {
        let mut out = ptr::null();
        let mut len = 0;
        check(unsafe {
            sys::rl_export_playlist_track_ids(self.raw, playlist.0, &mut out, &mut len)
        })?;
        Ok(unsafe { ids_out(out, len) })
    }

    /// Creates a folder at the end of `parent`: [`PlaylistNodeId::ROOT`] or
    /// a folder.
    pub fn create_playlist_folder(
        &mut self,
        name: &str,
        parent: PlaylistNodeId,
    ) -> Result<PlaylistNodeId> {
        let mut id = 0;
        check(unsafe {
            sys::rl_export_create_playlist_folder(self.raw, str_in(name), parent.0, &mut id)
        })?;
        Ok(PlaylistNodeId(id))
    }

    /// Creates a playlist at the end of `parent`: [`PlaylistNodeId::ROOT`]
    /// or a folder.
    pub fn create_playlist(
        &mut self,
        name: &str,
        parent: PlaylistNodeId,
    ) -> Result<PlaylistNodeId> {
        let mut id = 0;
        check(unsafe {
            sys::rl_export_create_playlist(self.raw, str_in(name), parent.0, &mut id)
        })?;
        Ok(PlaylistNodeId(id))
    }

    /// Appends a track to a playlist.
    pub fn add_track_to_playlist(
        &mut self,
        playlist: PlaylistNodeId,
        track: TrackId,
    ) -> Result<()> {
        check(unsafe { sys::rl_export_add_track_to_playlist(self.raw, playlist.0, track.0) })
    }

    /// Removes every entry of a track from a playlist.
    pub fn remove_track_from_playlist(
        &mut self,
        playlist: PlaylistNodeId,
        track: TrackId,
    ) -> Result<()> {
        check(unsafe { sys::rl_export_remove_track_from_playlist(self.raw, playlist.0, track.0) })
    }

    /// Replaces a playlist's entries with `tracks`, in that order: the way
    /// to reorder a playlist.
    pub fn set_playlist_tracks(
        &mut self,
        playlist: PlaylistNodeId,
        tracks: &[TrackId],
    ) -> Result<()> {
        // SAFETY: `TrackId` is a transparent `u32`.
        let ids = tracks.as_ptr().cast::<u32>();
        check(unsafe {
            sys::rl_export_set_playlist_tracks(self.raw, playlist.0, ids, tracks.len())
        })
    }

    pub fn rename_playlist_node(&mut self, node: PlaylistNodeId, name: &str) -> Result<()> {
        check(unsafe { sys::rl_export_rename_playlist_node(self.raw, node.0, str_in(name)) })
    }

    /// Moves a playlist or a folder (with everything under it) to
    /// `position` among the children of `new_parent`, counted from 0. A
    /// position past the end appends.
    pub fn move_playlist_node(
        &mut self,
        node: PlaylistNodeId,
        new_parent: PlaylistNodeId,
        position: usize,
    ) -> Result<()> {
        check(unsafe {
            sys::rl_export_move_playlist_node(self.raw, node.0, new_parent.0, position)
        })
    }

    /// Removes a playlist, or a folder with everything under it. The
    /// tracks stay.
    pub fn remove_playlist_node(&mut self, node: PlaylistNodeId) -> Result<()> {
        check(unsafe { sys::rl_export_remove_playlist_node(self.raw, node.0) })
    }

    // --- history ---

    /// The play-history sessions, in the order they were created.
    pub fn history_sessions(&mut self) -> Result<Vec<HistorySession>> {
        let mut out = ptr::null();
        let mut len = 0;
        check(unsafe { sys::rl_export_history_sessions(self.raw, &mut out, &mut len) })?;
        let sessions = unsafe { slice_out(out, len) };
        Ok(sessions
            .iter()
            .map(|session| HistorySession {
                id: HistoryId(session.id),
                name: unsafe { str_out(session.name) },
            })
            .collect())
    }

    /// The tracks of a history session's entries, in play order.
    pub fn history_track_ids(&mut self, history: HistoryId) -> Result<Vec<TrackId>> {
        let mut out = ptr::null();
        let mut len = 0;
        check(unsafe {
            sys::rl_export_history_track_ids(self.raw, history.0, &mut out, &mut len)
        })?;
        Ok(unsafe { ids_out(out, len) })
    }

    pub fn create_history_session(&mut self, name: &str) -> Result<HistoryId> {
        let mut id = 0;
        check(unsafe { sys::rl_export_create_history_session(self.raw, str_in(name), &mut id) })?;
        Ok(HistoryId(id))
    }

    /// Appends a track to a history session. Playing a track twice records
    /// two entries.
    pub fn add_track_to_history(&mut self, history: HistoryId, track: TrackId) -> Result<()> {
        check(unsafe { sys::rl_export_add_track_to_history(self.raw, history.0, track.0) })
    }

    pub fn rename_history_session(&mut self, history: HistoryId, name: &str) -> Result<()> {
        check(unsafe { sys::rl_export_rename_history_session(self.raw, history.0, str_in(name)) })
    }

    pub fn remove_history_session(&mut self, history: HistoryId) -> Result<()> {
        check(unsafe { sys::rl_export_remove_history_session(self.raw, history.0) })
    }

    // --- tags ---

    /// The tag tree, flattened in position order: every category is
    /// followed by its tags.
    pub fn tags(&mut self) -> Result<Vec<Tag>> {
        let mut out = ptr::null();
        let mut len = 0;
        check(unsafe { sys::rl_export_tags(self.raw, &mut out, &mut len) })?;
        let tags = unsafe { slice_out(out, len) };
        Ok(tags
            .iter()
            .map(|tag| Tag {
                id: TagId(tag.id),
                category: TagId(tag.category_id),
                is_category: tag.is_category,
                name: unsafe { str_out(tag.name) },
            })
            .collect())
    }

    /// The tags a track carries.
    pub fn track_tag_ids(&mut self, track: TrackId) -> Result<Vec<TagId>> {
        let mut out = ptr::null();
        let mut len = 0;
        check(unsafe { sys::rl_export_track_tag_ids(self.raw, track.0, &mut out, &mut len) })?;
        Ok(unsafe { ids_out(out, len) })
    }

    /// The category named `name`, created when the export has none.
    pub fn get_or_create_tag_category(&mut self, name: &str) -> Result<TagId> {
        let mut id = 0;
        check(unsafe {
            sys::rl_export_get_or_create_tag_category(self.raw, str_in(name), &mut id)
        })?;
        Ok(TagId(id))
    }

    /// The tag named `name` in a category, created when the category has
    /// none.
    pub fn get_or_create_tag(&mut self, category: TagId, name: &str) -> Result<TagId> {
        let mut id = 0;
        check(unsafe {
            sys::rl_export_get_or_create_tag(self.raw, category.0, str_in(name), &mut id)
        })?;
        Ok(TagId(id))
    }

    /// Puts tags on a track. One the track already carries is skipped.
    pub fn add_tags_to_track(&mut self, track: TrackId, tags: &[TagId]) -> Result<()> {
        // SAFETY: `TagId` is a transparent `u32`.
        let ids = tags.as_ptr().cast::<u32>();
        check(unsafe { sys::rl_export_add_tags_to_track(self.raw, track.0, ids, tags.len()) })
    }

    /// Takes tags off a track. The tags themselves stay.
    pub fn remove_tags_from_track(&mut self, track: TrackId, tags: &[TagId]) -> Result<()> {
        // SAFETY: `TagId` is a transparent `u32`.
        let ids = tags.as_ptr().cast::<u32>();
        check(unsafe { sys::rl_export_remove_tags_from_track(self.raw, track.0, ids, tags.len()) })
    }

    /// Renames a tag or a category.
    pub fn rename_tag(&mut self, tag: TagId, name: &str) -> Result<()> {
        check(unsafe { sys::rl_export_rename_tag(self.raw, tag.0, str_in(name)) })
    }

    /// Moves a tag within its category, or a category among the
    /// categories, to `position`, counted from 0. A position past the end
    /// appends.
    pub fn move_tag(&mut self, tag: TagId, position: usize) -> Result<()> {
        check(unsafe { sys::rl_export_move_tag(self.raw, tag.0, position) })
    }

    /// Moves a tag to `position` in another category.
    pub fn move_tag_to_category(
        &mut self,
        tag: TagId,
        category: TagId,
        position: usize,
    ) -> Result<()> {
        check(unsafe { sys::rl_export_move_tag_to_category(self.raw, tag.0, category.0, position) })
    }

    /// Removes a tag from every track that carries it, or a category with
    /// all of its tags.
    pub fn remove_tag(&mut self, tag: TagId) -> Result<()> {
        check(unsafe { sys::rl_export_remove_tag(self.raw, tag.0) })
    }

    // --- settings ---

    /// Reads one setting: one of the `sys::RL_SETTING_*` constants. `None`
    /// when the export lacks the setting's file. The value is usually one
    /// of the setting's `sys::RL_*` value constants, but a file may hold
    /// any byte.
    pub fn setting(&mut self, setting: sys::rl_setting) -> Result<Option<u32>> {
        let mut value = 0;
        let mut present = false;
        check(unsafe { sys::rl_export_get_setting(self.raw, setting, &mut value, &mut present) })?;
        Ok(present.then_some(u32::from(value)))
    }

    /// Sets one setting, written at the next save. `value` is one of the
    /// setting's value constants; any other byte is written as given. The
    /// other settings of the file keep their values.
    pub fn set_setting(&mut self, setting: sys::rl_setting, value: u32) -> Result<()> {
        let value = u8::try_from(value).map_err(|_| Error::invalid("a setting holds one byte"))?;
        check(unsafe { sys::rl_export_set_setting(self.raw, setting, value) })
    }
}

// --- analysis ------------------------------------------------------------------

/// One beat of a beat grid: `time_ms`, `tempo_centi_bpm` (hundredths of a
/// BPM) and `beat_number` (position in the bar, 1 to 4).
pub type Beat = sys::rl_beat;

/// A memory cue or a hot cue, a point or a loop.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Cue {
    /// 0 for a memory cue; 1 for hot cue A, 2 for B, and so on.
    pub hot_cue: u32,
    /// Position in milliseconds.
    pub time_ms: u32,
    /// Where a loop ends, in milliseconds.
    pub loop_time_ms: Option<u32>,
    /// Size of a quantized loop, as a fraction of a beat; 0 otherwise.
    pub loop_numerator: u16,
    pub loop_denominator: u16,
    /// One of the [`color`] values; set on memory cues.
    pub color: u8,
    /// Rekordbox's hot cue color index, 0 for none.
    pub hot_cue_color_index: u8,
    /// The hot cue's color; `[0, 0, 0]` for none.
    pub rgb: [u8; 3],
    /// Empty when the analysis only has the older cue lists.
    pub comment: String,
}

/// The waveforms an analysis can carry. `include/rekordlib.h` documents the
/// bytes of a column of each.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum WaveformKind {
    PreviewMono,
    TinyPreview,
    DetailMono,
    ColorPreview,
    ColorDetail,
    Band3Preview,
    Band3Detail,
}

impl WaveformKind {
    fn raw(self) -> sys::rl_waveform_kind {
        match self {
            WaveformKind::PreviewMono => sys::RL_WAVEFORM_KIND_PREVIEW_MONO,
            WaveformKind::TinyPreview => sys::RL_WAVEFORM_KIND_TINY_PREVIEW,
            WaveformKind::DetailMono => sys::RL_WAVEFORM_KIND_DETAIL_MONO,
            WaveformKind::ColorPreview => sys::RL_WAVEFORM_KIND_COLOR_PREVIEW,
            WaveformKind::ColorDetail => sys::RL_WAVEFORM_KIND_COLOR_DETAIL,
            WaveformKind::Band3Preview => sys::RL_WAVEFORM_KIND_BAND3_PREVIEW,
            WaveformKind::Band3Detail => sys::RL_WAVEFORM_KIND_BAND3_DETAIL,
        }
    }

    /// Bytes per column.
    pub fn column_size(self) -> usize {
        // SAFETY: takes a value, touches no memory.
        unsafe { sys::rl_waveform_column_size(self.raw()) }
    }
}

/// A marker of a sparse beat grid: a beat number at a sample offset. The
/// tempo is constant between two markers.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct BeatMarker {
    /// Beat number; may be negative (Rekordbox grids start at -4). Beats 1,
    /// 5, 9 and so on are downbeats.
    pub index: i32,
    pub sample_offset: f64,
}

/// A cue to build, in samples.
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct CueInput<'a> {
    /// 0 for a memory cue; 1 for hot cue A, 2 for B, and so on.
    pub hot_cue: u32,
    pub sample_offset: f64,
    /// Where a loop ends, in samples; `None` for a point.
    pub loop_end: Option<f64>,
    pub label: &'a str,
    pub rgb: [u8; 3],
}

/// The beats and cues of a track, positions in samples at `sample_rate`.
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct PerformanceData<'a> {
    pub sample_rate: u32,
    /// Length of the track in samples. Beats past it are dropped.
    pub sample_count: u64,
    /// Tempo in BPM, applied to every beat. When `None`, each grid segment
    /// derives its own.
    pub tempo: Option<f64>,
    pub beatgrid: &'a [BeatMarker],
    /// Sample offset of the main cue.
    pub main_cue: Option<f64>,
    pub cues: &'a [CueInput<'a>],
}

/// Decoded audio: samples in [-1, 1) at 44100 Hz, the only rate the
/// waveform analysis supports.
#[derive(Debug, Clone, Copy)]
pub enum Pcm<'a> {
    Mono(&'a [f32]),
    /// Left and right samples in turn.
    Interleaved(&'a [f32]),
    /// The two channels, of the same length.
    Planar {
        left: &'a [f32],
        right: &'a [f32],
    },
}

/// The BPM range of the beat analysis, Rekordbox's Preferences > Analysis >
/// BPM Range: a tempo found below the range is doubled into it, one above
/// it halved. A tempo that doubling would carry past the range stays as
/// found.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum TempoRange {
    /// Rekordbox's default.
    #[default]
    Bpm70To180,
    Bpm48To95,
    Bpm58To115,
    Bpm68To135,
    Bpm78To155,
    Bpm88To175,
    Bpm98To195,
    Bpm108To215,
    Bpm118To235,
    Bpm128To255,
}

impl TempoRange {
    fn raw(self) -> sys::rl_tempo_range {
        match self {
            TempoRange::Bpm70To180 => sys::RL_TEMPO_RANGE_70_180,
            TempoRange::Bpm48To95 => sys::RL_TEMPO_RANGE_48_95,
            TempoRange::Bpm58To115 => sys::RL_TEMPO_RANGE_58_115,
            TempoRange::Bpm68To135 => sys::RL_TEMPO_RANGE_68_135,
            TempoRange::Bpm78To155 => sys::RL_TEMPO_RANGE_78_155,
            TempoRange::Bpm88To175 => sys::RL_TEMPO_RANGE_88_175,
            TempoRange::Bpm98To195 => sys::RL_TEMPO_RANGE_98_195,
            TempoRange::Bpm108To215 => sys::RL_TEMPO_RANGE_108_215,
            TempoRange::Bpm118To235 => sys::RL_TEMPO_RANGE_118_235,
            TempoRange::Bpm128To255 => sys::RL_TEMPO_RANGE_128_255,
        }
    }
}

/// One 150 Hz waveform column of another format: `low`, `mid` and `high`
/// band energies, and `peak`, the column's overall amplitude or 0 to derive
/// it from the bands.
pub type Band = sys::rl_band;

/// The analysis of one track: its beat grid, cues and waveforms, as the
/// `ANLZ0000` files store them. Built here or read with
/// [`Export::track_analysis`]; independent of any export.
pub struct Analysis {
    raw: *mut sys::rl_analysis,
}

// SAFETY: an analysis owns its memory and holds no thread-local state.
unsafe impl Send for Analysis {}

impl fmt::Debug for Analysis {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Analysis").finish_non_exhaustive()
    }
}

impl Drop for Analysis {
    fn drop(&mut self) {
        // SAFETY: `raw` came from the library and is freed once.
        unsafe { sys::rl_analysis_free(self.raw) }
    }
}

/// Calls `f` with the C form of `pd`, which borrows two temporary arrays.
fn with_performance_data<T>(
    pd: &PerformanceData<'_>,
    f: impl FnOnce(&sys::rl_performance_data) -> T,
) -> T {
    let beatgrid: Vec<sys::rl_beat_marker> = pd
        .beatgrid
        .iter()
        .map(|marker| sys::rl_beat_marker {
            sample_offset: marker.sample_offset,
            index: marker.index,
        })
        .collect();
    let cues: Vec<sys::rl_cue_input> = pd
        .cues
        .iter()
        .map(|cue| sys::rl_cue_input {
            label: str_in(cue.label),
            sample_offset: cue.sample_offset,
            loop_end: cue.loop_end.unwrap_or(0.0),
            hot_cue: cue.hot_cue,
            is_loop: cue.loop_end.is_some(),
            r: cue.rgb[0],
            g: cue.rgb[1],
            b: cue.rgb[2],
        })
        .collect();
    f(&sys::rl_performance_data {
        sample_count: pd.sample_count,
        tempo: pd.tempo.unwrap_or(0.0),
        main_cue: pd.main_cue.unwrap_or(0.0),
        beatgrid: beatgrid.as_ptr(),
        len_beatgrid: beatgrid.len(),
        cues: cues.as_ptr(),
        len_cues: cues.len(),
        sample_rate: pd.sample_rate,
        has_tempo: pd.tempo.is_some(),
        has_main_cue: pd.main_cue.is_some(),
    })
}

/// The C view of `pcm`, borrowing its samples.
fn raw_pcm(pcm: Pcm<'_>) -> Result<sys::rl_pcm> {
    let (samples, right, layout) = match pcm {
        Pcm::Mono(samples) => (samples, ptr::null(), sys::RL_PCM_MONO),
        Pcm::Interleaved(samples) => (samples, ptr::null(), sys::RL_PCM_INTERLEAVED),
        Pcm::Planar { left, right } => {
            if left.len() != right.len() {
                return Err(Error::invalid("the two channels differ in length"));
            }
            (left, right.as_ptr(), sys::RL_PCM_PLANAR)
        }
    };
    Ok(sys::rl_pcm {
        samples: samples.as_ptr(),
        right,
        len_samples: samples.len(),
        layout,
    })
}

impl Analysis {
    /// Builds an analysis from beats and cues and, with `pcm`, the
    /// waveforms analysed from it. Without `pcm` the analysis has no
    /// waveforms.
    pub fn build(pd: &PerformanceData<'_>, pcm: Option<Pcm<'_>>) -> Result<Analysis> {
        let raw_pcm = pcm.map(raw_pcm).transpose()?;
        let pcm_ptr = raw_pcm
            .as_ref()
            .map_or(ptr::null(), |pcm| pcm as *const sys::rl_pcm);
        let mut raw = ptr::null_mut();
        // SAFETY: every pointer is borrowed for the call only.
        with_performance_data(pd, |pd| {
            check(unsafe { sys::rl_analysis_build(pd, pcm_ptr, &mut raw) })
        })?;
        Ok(Analysis { raw })
    }

    /// Like [`build`](Analysis::build), with the beat grid analysed from
    /// `pcm` as well, the way Rekordbox's analysis lays it in its Normal
    /// mode: one tempo and evenly spaced beats. The beat grid and the tempo
    /// of `pd` are not read. Returns the analysis and the track tempo in
    /// BPM, the value for the track's row; the tempo is 0, and the analysis
    /// has no beat grid, when no beat was found.
    pub fn build_with_beatgrid(
        pd: &PerformanceData<'_>,
        pcm: Pcm<'_>,
        tempo_range: TempoRange,
    ) -> Result<(Analysis, f64)> {
        let raw_pcm = raw_pcm(pcm)?;
        let mut tempo = 0.0;
        let mut raw = ptr::null_mut();
        // SAFETY: every pointer is borrowed for the call only.
        with_performance_data(pd, |pd| {
            check(unsafe {
                sys::rl_analysis_build_with_beatgrid(
                    pd,
                    &raw_pcm,
                    tempo_range.raw(),
                    &mut tempo,
                    &mut raw,
                )
            })
        })?;
        Ok((Analysis { raw }, tempo))
    }

    /// Like [`build`](Analysis::build), with waveforms approximated from
    /// 3-band data instead of analysed from audio.
    pub fn build_from_bands(pd: &PerformanceData<'_>, bands: &[Band]) -> Result<Analysis> {
        let mut raw = ptr::null_mut();
        with_performance_data(pd, |pd| {
            check(unsafe {
                sys::rl_analysis_build_from_bands(pd, bands.as_ptr(), bands.len(), &mut raw)
            })
        })?;
        Ok(Analysis { raw })
    }

    /// The beat grid.
    pub fn beats(&mut self) -> Result<&[Beat]> {
        let mut out = ptr::null();
        let mut len = 0;
        check(unsafe { sys::rl_analysis_beats(self.raw, &mut out, &mut len) })?;
        // SAFETY: the array lives as long as the analysis, which the
        // returned borrow holds.
        Ok(unsafe { slice_out(out, len) })
    }

    /// The cues, memory cues first.
    pub fn cues(&mut self) -> Result<Vec<Cue>> {
        let mut out = ptr::null();
        let mut len = 0;
        check(unsafe { sys::rl_analysis_cues(self.raw, &mut out, &mut len) })?;
        let cues = unsafe { slice_out(out, len) };
        Ok(cues
            .iter()
            .map(|cue| Cue {
                hot_cue: cue.hot_cue,
                time_ms: cue.time_ms,
                loop_time_ms: cue.is_loop.then_some(cue.loop_time_ms),
                loop_numerator: cue.loop_numerator,
                loop_denominator: cue.loop_denominator,
                color: cue.color,
                hot_cue_color_index: cue.hot_cue_color_index,
                rgb: [cue.r, cue.g, cue.b],
                comment: unsafe { str_out(cue.comment) },
            })
            .collect())
    }

    /// The bytes of one waveform, [`WaveformKind::column_size`] per column,
    /// or `None` when the analysis has no such waveform.
    pub fn waveform(&mut self, kind: WaveformKind) -> Result<Option<&[u8]>> {
        let mut out = ptr::null();
        let mut len_columns = 0;
        check(unsafe {
            sys::rl_analysis_waveform(self.raw, kind.raw(), &mut out, &mut len_columns)
        })?;
        if out.is_null() {
            return Ok(None);
        }
        // SAFETY: as in `beats`.
        Ok(Some(unsafe {
            std::slice::from_raw_parts(out, len_columns * kind.column_size())
        }))
    }

    /// The gain scales of the 3-band waveforms, in hundredths: low, mid,
    /// high.
    pub fn band3_scales(&self) -> Option<[u16; 3]> {
        let mut scales = [0u16; 3];
        // SAFETY: `scales` has room for the three values.
        unsafe { sys::rl_analysis_band3_scales(self.raw, scales.as_mut_ptr()) }.then_some(scales)
    }
}

// --- artwork -------------------------------------------------------------------

/// The JPEG files the caller places on the device for one artwork id:
/// device paths, and the size of each image in pixels. The library writes
/// no image files.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ArtworkSpec {
    /// Goes in [`TrackInput::artwork_device_path`].
    pub thumbnail_path: String,
    pub medium_path: String,
    /// The copies `exportLibrary.db` names.
    pub ol_thumbnail_path: String,
    pub ol_medium_path: String,
    /// Width and height.
    pub thumbnail_size: (u16, u16),
    pub medium_size: (u16, u16),
}

/// The files of the artwork with id `id`.
pub fn artwork_spec(id: u32) -> Result<ArtworkSpec> {
    // SAFETY: zero is a value of every field, and the library fills them.
    let mut raw: sys::rl_artwork_spec = unsafe { std::mem::zeroed() };
    check(unsafe { sys::rl_artwork_spec_for(id, &mut raw) })?;
    let path = |chars: &[std::ffi::c_char; 64]| {
        // SAFETY: the library NUL-terminates each path within its array.
        unsafe { CStr::from_ptr(chars.as_ptr()) }
            .to_string_lossy()
            .into_owned()
    };
    Ok(ArtworkSpec {
        thumbnail_path: path(&raw.thumbnail_path),
        medium_path: path(&raw.medium_path),
        ol_thumbnail_path: path(&raw.ol_thumbnail_path),
        ol_medium_path: path(&raw.ol_medium_path),
        thumbnail_size: (raw.thumbnail_width, raw.thumbnail_height),
        medium_size: (raw.medium_width, raw.medium_height),
    })
}
