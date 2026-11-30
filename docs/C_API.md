# C API

The library can be called from C, C++, Rust, and anything else that speaks the C ABI. `zig build` installs two more files next to the Zig library:

- `zig-out/lib/librekordlib_c.a` (`rekordlib_c.lib` on Windows): a static library with everything inside, the vendored SQLCipher included.
- `zig-out/include/rekordlib.h`, with `rekordlib_settings.h` beside it.

The C API covers what `DeviceExport` does: tracks, playlists, play history, tags, settings and track analysis. The lower-level modules (`pdb`, `anlz`, `onelibrary`) are only reachable from Zig. [rekordlib.h](../include/rekordlib.h) documents every function; this page covers the rules they share.

Before 1.0 the ABI may change between releases, so build the header and the library from the same version. Build the library with `-Doptimize=ReleaseSafe` or `ReleaseFast`: a Debug build spends seconds on every open of `exportLibrary.db`.

## Build and link

```bash
zig build -Doptimize=ReleaseFast
cc app.c -Izig-out/include -Lzig-out/lib -lrekordlib_c -o app
```

The library needs only the C library. It spawns no threads and installs no signal handlers. Pass `-Dtarget=` to build for another platform, and `-Donelibrary=` to pick the OneLibrary backend as for the Zig library; with `system-sqlcipher`, link `libsqlcipher` too.

## Example

```c
#include "rekordlib.h"
#include <stdio.h>

int main(void) {
    rl_export *ex = NULL;
    if (rl_export_open(rl_str_c("/media/usb"), &ex) != RL_OK) {
        fprintf(stderr, "open: %s\n", rl_last_error_message());
        return 1;
    }

    const rl_track *track = NULL;
    if (rl_export_track_by_title(ex, rl_str_c("Some track"), &track) == RL_OK && track != NULL) {
        printf("%.*s by %.*s\n", (int)track->title.len, track->title.ptr,
               (int)track->artist.len, track->artist.ptr);

        /* Only the fields named in `set` change. */
        rl_track_patch patch = {0};
        patch.set = RL_PATCH_RATING | RL_PATCH_COMMENT;
        patch.rating = 5;
        patch.comment = rl_str_c("Opener");
        if (rl_export_update_track(ex, track->id, &patch) != RL_OK ||
            rl_export_save(ex) != RL_OK) { /* save is the only call that writes */
            fprintf(stderr, "update: %s\n", rl_last_error_message());
        }
    }

    rl_export_close(ex);
    return 0;
}
```

## Rules

**Errors.** Every function that can fail returns an `rl_status` and hands its result out through out-pointers, which are zeroed on failure. `rl_last_error_message()` names what failed on the calling thread: the Zig error's name (`UnknownTrack`, `FileNotFound`) and, for SQLite failures, SQLite's own message. A lookup that finds nothing is not a failure: it returns `RL_OK` with a `NULL` result.

**Strings.** An `rl_str` is a pointer and a length: UTF-8, not NUL-terminated. `rl_str_c` wraps a C string. Print one with `%.*s`. Strings you pass in are borrowed for the call only.

**Lifetimes.** A pointer a function hands out (a track, an array, the strings inside them) is owned by the object it came from. It stays valid until the next call of that same function on that object, or until the object is closed or freed. So the result of `rl_export_playlists` survives calls to `rl_export_playlist_track_ids`, but not a second `rl_export_playlists`. Copy what must live longer.

Three objects are yours to free: `rl_export` (`rl_export_close`), `rl_track_iter` (`rl_track_iter_free`, before closing its export) and `rl_analysis` (`rl_analysis_free`). An `rl_analysis` does not depend on the export it was read from.

**Threads.** A handle and everything obtained from it must be used by one thread at a time. Separate handles are independent.

**Optional fields.** `rl_track_input` carries a `has_` flag for each field that can be absent. Initialize it with `rl_track_input_init`, since two of its flags default to true. `rl_track_patch` carries a `set` mask instead: only the fields whose `RL_PATCH_` bit is set are read.

**Trees.** The playlist tree and the tag tree come back flattened in display order, each folder or category followed by what it holds, with `parent_id` and `depth` (or `category_id`) to rebuild the shape.

**Settings.** `rl_export_get_setting` and `rl_export_set_setting` read and write one field of one `*SETTING.DAT` file, named by an `RL_SETTING_` constant, with a value from the field's own constants (`RL_QUANTIZE_ON`, `RL_WAVEFORM_COLOR_RGB`). `rekordlib_settings.h` lists them all. It is generated: after changing a setting type, run `zig build c-settings-header`.

## C++

The header is valid C++11 and wraps its declarations in `extern "C"`. There is no C++ wrapper yet: call the C functions directly.

## Rust

Two crates live under [bindings/rust](../bindings/rust): `rekordlib-sys`, the raw bindings, and `rekordlib`, a safe wrapper that returns owned values and `Result`s.

```toml
[dependencies]
rekordlib = { git = "<url-of-this-repo>" }
```

```rust
use rekordlib::{Export, TrackPatch};

let mut export = Export::open("/media/usb")?;
for track in export.tracks()? {
    let track = track?;
    println!("{} - {}", track.artist, track.title);
}
if let Some(track) = export.track_by_title("Some track")? {
    export.update_track(track.id, &TrackPatch { rating: Some(5), ..Default::default() })?;
    export.save()?;
}
```

`rekordlib-sys` builds the static library by running `zig build`, so Zig 0.17 must be installed. Two environment variables change that:

- `ZIG`: the Zig executable to run instead of `zig`.
- `REKORDLIB_LIB_DIR`: a directory that already holds the library. Nothing is built, and Zig is not needed.

The raw bindings (`rekordlib-sys/src/bindings.rs`) are generated by bindgen and checked in, so building the crate does not need libclang. After changing the header, run `bindings/rust/rekordlib-sys/regenerate.sh`.

## Keeping the header honest

`rekordlib.h` is written by hand, and [src/c_api.zig](../src/c_api.zig) checks it at compile time: it imports the translated header and fails the build when a struct's fields, a constant's value or a function's signature differ from the implementation. `zig build test` also compiles the header as C and as C++ with warnings as errors, and runs the API's tests through it.
