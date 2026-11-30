// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

// The C API as a C++ compiler sees it: compiles the header with warnings as
// errors and reads the export named by the first argument. Uses nothing of
// the C++ standard library, so it links without one.

#include "rekordlib.h"

#include <stdio.h>

int main(int argc, char **argv) {
    if (argc != 2) return 2;

    rl_export *ex = nullptr;
    if (rl_export_open(rl_str_c(argv[1]), &ex) != RL_OK) {
        fprintf(stderr, "open: %s\n", rl_last_error_message());
        return 1;
    }

    rl_track_input input;
    rl_track_input_init(&input);
    input.title = rl_str_c("From C++");
    input.file_path = rl_str_c("/Contents/from_cpp.mp3");
    uint32_t id = 0;
    bool is_new = false;
    if (rl_export_add_track(ex, &input, &id, &is_new) != RL_OK || !is_new) {
        fprintf(stderr, "add_track: %s\n", rl_last_error_message());
        return 1;
    }

    rl_track_patch patch = {};
    patch.set = RL_PATCH_TITLE | RL_PATCH_RATING;
    patch.title = rl_str_c("Renamed");
    patch.rating = 4;
    if (rl_export_update_track(ex, id, &patch) != RL_OK) {
        fprintf(stderr, "update_track: %s\n", rl_last_error_message());
        return 1;
    }

    const rl_track *track = nullptr;
    if (rl_export_track_by_id(ex, id, &track) != RL_OK || track == nullptr || track->rating != 4) {
        fprintf(stderr, "track_by_id: %s\n", rl_last_error_message());
        return 1;
    }

    // Nothing is saved: closing discards the edits and leaves the fixture alone.
    rl_export_close(ex);
    return 0;
}
