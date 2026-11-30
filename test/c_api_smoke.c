/* This Source Code Form is subject to the terms of the Mozilla Public License,
 * v. 2.0. If a copy of the MPL was not distributed with this file, You can
 * obtain one at https://mozilla.org/MPL/2.0/. */

/* The C API as a C compiler sees it: compiles the header with warnings as
 * errors and reads the export named by the first argument. The behavior of
 * the API is tested from test/c_api.zig; this checks that the header is
 * valid C and that the library links into a C program. */

#include "rekordlib.h"

#include <stdio.h>

static int fail(const char *what) {
    fprintf(stderr, "%s: %s\n", what, rl_last_error_message());
    return 1;
}

int main(int argc, char **argv) {
    if (argc != 2) {
        fprintf(stderr, "usage: %s <export root>\n", argv[0]);
        return 2;
    }

    rl_export *ex = NULL;
    if (rl_export_open(rl_str_c(argv[1]), &ex) != RL_OK) return fail("open");

    rl_track_iter *iter = NULL;
    if (rl_export_tracks(ex, &iter) != RL_OK) return fail("tracks");
    size_t len_tracks = 0;
    for (;;) {
        const rl_track *track = NULL;
        if (rl_track_iter_next(iter, &track) != RL_OK) return fail("next");
        if (track == NULL) break;
        if (track->title.len == 0 || track->file_path.len == 0) {
            fprintf(stderr, "track %u has no title or path\n", (unsigned)track->id);
            return 1;
        }
        len_tracks += 1;
    }
    rl_track_iter_free(iter);
    if (len_tracks == 0) {
        fprintf(stderr, "the export has no tracks\n");
        return 1;
    }

    const rl_playlist_node *nodes = NULL;
    size_t len_nodes = 0;
    if (rl_export_playlists(ex, &nodes, &len_nodes) != RL_OK) return fail("playlists");

    uint8_t value = 0;
    bool present = false;
    if (rl_export_get_setting(ex, RL_SETTING_MY_QUANTIZE, &value, &present) != RL_OK)
        return fail("get_setting");

    /* A failure reports a status and a message. */
    const rl_track *missing = NULL;
    if (rl_export_remove_track(ex, 0xFFFFFFFFu, false) != RL_UNKNOWN_TRACK) {
        fprintf(stderr, "removing an unknown track did not fail as expected\n");
        return 1;
    }
    if (rl_last_error_message()[0] == '\0') {
        fprintf(stderr, "a failure left no message\n");
        return 1;
    }
    (void)missing;

    rl_export_close(ex);
    return 0;
}
