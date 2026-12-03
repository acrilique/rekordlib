// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

use std::path::PathBuf;

use rekordlib::{
    sys, Analysis, BeatMarker, CreateOptions, CueInput, Export, Pcm, PerformanceData,
    PlaylistNodeId, Status, TempoRange, TrackId, TrackInput, TrackPatch, WaveformKind,
};

const SAMPLE_RATE: u32 = 44_100;
const SOME_PATH: &str = "/Contents/Some artist/01 Some track.mp3";

/// A fresh directory under the build's temporary directory, removed on drop.
struct TempRoot(PathBuf);

impl TempRoot {
    fn new(name: &str) -> TempRoot {
        let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join(name);
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        TempRoot(dir)
    }
}

impl Drop for TempRoot {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn build_analysis() -> Analysis {
    // Four seconds of a 220 Hz tone.
    let tone: Vec<f32> = (0..4 * SAMPLE_RATE)
        .map(|i| 0.5 * (2.0 * std::f32::consts::PI * 220.0 * i as f32 / SAMPLE_RATE as f32).sin())
        .collect();
    Analysis::build(
        &PerformanceData {
            sample_rate: SAMPLE_RATE,
            sample_count: tone.len() as u64,
            tempo: Some(126.0),
            beatgrid: &[
                BeatMarker {
                    index: -4,
                    sample_offset: 0.0,
                },
                BeatMarker {
                    index: 1,
                    sample_offset: 2.0 * SAMPLE_RATE as f64,
                },
            ],
            cues: &[CueInput {
                hot_cue: 1,
                sample_offset: SAMPLE_RATE as f64,
                label: "Drop",
                ..Default::default()
            }],
            ..Default::default()
        },
        Some(Pcm::Mono(&tone)),
    )
    .unwrap()
}

#[test]
fn an_export_is_created_edited_and_read_back() {
    let root = TempRoot::new("roundtrip");

    let some;
    {
        let mut export = Export::create(
            &root.0,
            &CreateOptions {
                created_date: "2026-11-29",
            },
        )
        .unwrap();
        let analysis = build_analysis();
        let added = export
            .add_track(&TrackInput {
                title: "Some track",
                artist: "Some artist",
                tempo: 126.0,
                file_path: SOME_PATH,
                analysis: Some(&analysis),
                ..Default::default()
            })
            .unwrap();
        assert!(added.is_new);
        some = added.id;
        let other = export
            .add_track(&TrackInput {
                title: "Other track",
                file_path: "/Contents/other.mp3",
                ..Default::default()
            })
            .unwrap()
            .id;

        let folder = export
            .create_playlist_folder("Sets", PlaylistNodeId::ROOT)
            .unwrap();
        let playlist = export.create_playlist("Chill af", folder).unwrap();
        export
            .set_playlist_tracks(playlist, &[other, some, other])
            .unwrap();

        let category = export.get_or_create_tag_category("Mood").unwrap();
        let dark = export.get_or_create_tag(category, "Dark").unwrap();
        let deep = export.get_or_create_tag(category, "Deep").unwrap();
        export.add_tags_to_track(some, &[dark, deep]).unwrap();
        let history = export.create_history_session("HISTORY 001").unwrap();
        export.add_track_to_history(history, some).unwrap();

        export
            .set_setting(sys::RL_SETTING_MY_QUANTIZE, sys::RL_QUANTIZE_OFF)
            .unwrap();
        export
            .update_track(
                some,
                &TrackPatch {
                    title: Some("New title"),
                    rating: Some(4),
                    ..Default::default()
                },
            )
            .unwrap();
        export.save().unwrap();
    }

    let mut export = Export::open(&root.0).unwrap();
    assert_eq!(export.root(), root.0.to_str().unwrap());

    let tracks: Vec<_> = export.tracks().unwrap().collect::<Result<_, _>>().unwrap();
    assert_eq!(tracks.len(), 2);

    let track = export.track_by_path(SOME_PATH).unwrap().unwrap();
    assert_eq!(track.id, some);
    assert_eq!(track.title, "New title");
    assert_eq!(track.artist, "Some artist");
    assert_eq!(track.rating, 4);
    assert_eq!(track.tempo, 126.0);
    assert!(track.has_analysis);
    assert!(track.publish_track_information);
    assert_eq!(export.track_by_id(some).unwrap().unwrap(), track);
    assert_eq!(export.track_by_title("Nothing").unwrap(), None);

    let nodes = export.playlists().unwrap();
    assert_eq!(nodes.len(), 2);
    assert_eq!(
        (nodes[0].name.as_str(), nodes[0].is_folder, nodes[0].depth),
        ("Sets", true, 0)
    );
    assert_eq!(
        (nodes[1].name.as_str(), nodes[1].is_folder, nodes[1].depth),
        ("Chill af", false, 1)
    );
    assert_eq!(nodes[1].parent, nodes[0].id);
    let ids = export.playlist_track_ids(nodes[1].id).unwrap();
    assert_eq!(ids.len(), 3);
    assert_eq!(ids[1], some);

    let tags = export.tags().unwrap();
    let names: Vec<&str> = tags.iter().map(|tag| tag.name.as_str()).collect();
    assert_eq!(names, ["Mood", "Dark", "Deep"]);
    assert_eq!(export.track_tag_ids(some).unwrap().len(), 2);

    let sessions = export.history_sessions().unwrap();
    assert_eq!(sessions.len(), 1);
    assert_eq!(export.history_track_ids(sessions[0].id).unwrap(), [some]);

    assert_eq!(
        export.setting(sys::RL_SETTING_MY_QUANTIZE).unwrap(),
        Some(sys::RL_QUANTIZE_OFF)
    );
    assert_eq!(
        export.setting(sys::RL_SETTING_MY_SYNC).unwrap(),
        Some(sys::RL_SYNC_OFF)
    );

    let mut analysis = export.track_analysis(some).unwrap().unwrap();
    let beats = analysis.beats().unwrap();
    assert!(!beats.is_empty());
    assert_eq!(beats[0].tempo_centi_bpm, 12_600);
    let cues = analysis.cues().unwrap();
    assert_eq!(cues.len(), 1);
    assert_eq!(
        (cues[0].hot_cue, cues[0].time_ms, cues[0].comment.as_str()),
        (1, 1000, "Drop")
    );
    assert_eq!(cues[0].loop_time_ms, None);
    let detail = analysis
        .waveform(WaveformKind::ColorDetail)
        .unwrap()
        .unwrap();
    assert_eq!(detail.len(), 600 * WaveformKind::ColorDetail.column_size());
    assert!(analysis.band3_scales().is_some());
}

#[test]
fn failures_carry_a_status_and_a_message() {
    // A root that does not exist is not an export.
    assert_eq!(
        Export::open("/no/such/directory").err().unwrap().status(),
        Status::NotAnExport
    );

    // A root that is a file fails in the file system, which names the cause.
    let file = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("Cargo.toml");
    let err = Export::open(file).err().unwrap();
    assert_eq!(err.status(), Status::Io);
    assert_eq!(err.message(), "NotDir");
    assert_eq!(err.to_string(), "NotDir");

    let root = TempRoot::new("failures");
    assert_eq!(
        Export::open(&root.0).err().unwrap().status(),
        Status::NotAnExport
    );

    let mut export = Export::create(&root.0, &CreateOptions::default()).unwrap();
    let err = export.remove_track(TrackId(12345), false).unwrap_err();
    assert_eq!(err.status(), Status::UnknownTrack);
    // A setting holds one byte.
    assert_eq!(
        export
            .set_setting(sys::RL_SETTING_MY_QUANTIZE, 256)
            .unwrap_err()
            .status(),
        Status::InvalidArgument
    );
    assert_eq!(
        export.set_setting(0xFFFF, 0).unwrap_err().status(),
        Status::InvalidArgument
    );
}

#[test]
fn a_real_export_reads() {
    let fixture = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../testdata/complete_export/demo_tracks");
    let mut export = Export::open(fixture).unwrap();
    let tracks: Vec<_> = export.tracks().unwrap().collect::<Result<_, _>>().unwrap();
    assert!(!tracks.is_empty());
    let mut analysed = 0;
    for track in tracks.iter().filter(|track| track.has_analysis) {
        if let Some(mut analysis) = export.track_analysis(track.id).unwrap() {
            assert!(!analysis.beats().unwrap().is_empty());
            analysed += 1;
        }
    }
    assert!(analysed > 0);
}

#[test]
fn an_artwork_id_names_its_files() {
    let spec = rekordlib::artwork_spec(21).unwrap();
    assert_eq!(spec.thumbnail_path, "/PIONEER/Artwork/00002/a21.jpg");
    assert_eq!(spec.ol_medium_path, "/PIONEER/Artwork/00002/b21_m.jpg");
    assert_eq!(spec.medium_size, (240, 240));
}

#[test]
fn a_beat_grid_is_analysed_from_the_audio() {
    // Six seconds of 150 BPM clicks: a decaying square burst every 17640
    // frames.
    let mut clicks = vec![0.0f32; 6 * 44_100];
    let mut at = 6_000;
    while at < clicks.len() {
        for j in 0..4_410.min(clicks.len() - at) {
            let level = 24_000 * (4_410 - j as i32) / 4_410;
            let sample = if (j / 368) % 2 == 0 { level } else { -level };
            clicks[at + j] = sample as f32 / 32768.0;
        }
        at += 17_640;
    }
    let pd = PerformanceData {
        sample_rate: 44_100,
        sample_count: clicks.len() as u64,
        ..Default::default()
    };

    let (mut analysis, tempo) =
        Analysis::build_with_beatgrid(&pd, Pcm::Mono(&clicks), TempoRange::default()).unwrap();
    assert_eq!(tempo, 149.31);
    let beats = analysis.beats().unwrap();
    assert_eq!(beats.len(), 15);
    assert_eq!(beats[0].time_ms, 139);

    let (mut halved, tempo) =
        Analysis::build_with_beatgrid(&pd, Pcm::Mono(&clicks), TempoRange::Bpm48To95).unwrap();
    assert_eq!(tempo, 74.65);
    assert_eq!(halved.beats().unwrap().len(), 8);
}
