#!/bin/sh
# Rewrites src/bindings.rs from include/rekordlib.h. Needs bindgen
# (cargo install bindgen-cli) and libclang.
set -eu
cd "$(dirname "$0")"
"${BINDGEN:-bindgen}" ../../../include/rekordlib.h \
    --output src/bindings.rs \
    --allowlist-item 'rl_.*' \
    --allowlist-item 'RL_.*' \
    --no-prepend-enum-name \
    --no-layout-tests \
    --no-doc-comments \
    --use-core
