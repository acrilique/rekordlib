// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

//! Builds the `rekordlib_c` static library with `zig build` and links it.
//!
//! Environment:
//!
//! * `REKORDLIB_LIB_DIR`: a directory that already holds the library
//!   (`librekordlib_c.a`, or `rekordlib_c.lib`). Nothing is built, and Zig is
//!   not needed.
//! * `ZIG`: the Zig executable to run instead of `zig`.

use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    println!("cargo:rerun-if-env-changed=REKORDLIB_LIB_DIR");
    println!("cargo:rerun-if-env-changed=ZIG");

    if let Ok(dir) = env::var("REKORDLIB_LIB_DIR") {
        link(&PathBuf::from(dir));
        return;
    }

    let manifest = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let repo = manifest.join("../../..");
    for path in ["build.zig", "build.zig.zon", "src", "include", "vendor"] {
        println!("cargo:rerun-if-changed={}", repo.join(path).display());
    }

    let out = PathBuf::from(env::var("OUT_DIR").unwrap());
    let prefix = out.join("zig-out");
    let zig = env::var("ZIG").unwrap_or_else(|_| "zig".to_string());
    // A Debug build of the library is not an option even for a debug
    // profile: SQLCipher's key derivation takes seconds per open in one.
    let optimize = match env::var("PROFILE").as_deref() {
        Ok("release") => "ReleaseFast",
        _ => "ReleaseSafe",
    };

    let mut build = Command::new(&zig);
    build
        .current_dir(&repo)
        .arg("build")
        .arg(format!("-Doptimize={optimize}"))
        .arg("--prefix")
        .arg(&prefix)
        .arg("--cache-dir")
        .arg(out.join("zig-cache"));
    let target = env::var("TARGET").unwrap();
    match zig_target(&target) {
        // Named even when it is the host, so the library targets the
        // baseline CPU like the Rust code around it, not the build machine's.
        Some(zig_target) => {
            build.arg(format!("-Dtarget={zig_target}"));
        }
        None => println!(
            "cargo:warning=rekordlib-sys: no Zig target known for {target}; building for the host"
        ),
    }

    let status = build.status().unwrap_or_else(|err| {
        panic!(
            "could not run `{zig}`: {err}. Install Zig, point ZIG at it, or point \
             REKORDLIB_LIB_DIR at a prebuilt rekordlib_c library"
        )
    });
    assert!(status.success(), "`zig build` failed");

    link(&prefix.join("lib"));
}

fn link(dir: &std::path::Path) {
    println!("cargo:rustc-link-search=native={}", dir.display());
    println!("cargo:rustc-link-lib=static=rekordlib_c");
}

/// The Zig spelling of a Rust target triple, where one is known.
fn zig_target(rust: &str) -> Option<String> {
    let parts: Vec<&str> = rust.split('-').collect();
    let arch = match *parts.first()? {
        "x86_64" => "x86_64",
        "aarch64" => "aarch64",
        "i686" => "x86",
        "armv7" => "arm",
        "riscv64gc" => "riscv64",
        _ => return None,
    };
    let rest = &parts[1..];
    let has = |name: &str| rest.contains(&name);
    let os_abi = if has("linux") {
        if has("musl") {
            "linux-musl"
        } else if has("gnueabihf") {
            "linux-gnueabihf"
        } else if has("gnu") {
            "linux-gnu"
        } else {
            return None;
        }
    } else if has("darwin") {
        "macos"
    } else if has("windows") {
        if has("msvc") {
            "windows-msvc"
        } else {
            "windows-gnu"
        }
    } else if has("freebsd") {
        "freebsd"
    } else {
        return None;
    };
    Some(format!("{arch}-{os_abi}"))
}
