// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

//! Raw bindings to rekordlib's C API. `include/rekordlib.h` documents every
//! item; the `rekordlib` crate wraps them safely.
//!
//! `bindings.rs` is generated from the header by bindgen and checked in, so
//! building this crate does not need libclang. `regenerate.sh` rewrites it
//! after the header changes.

#![allow(non_camel_case_types, non_upper_case_globals)]

include!("bindings.rs");
