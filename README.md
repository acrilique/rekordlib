# Rekordlib

This library provides tools to read, write, and create the Rekordbox export files:
  - export.pdb/exportExt.pdb
  - OneLibrary (exportLibrary.db)
  - ANLZ (.DAT, .EXT, .2EX)
  - Setting files (DEVSETTING.DAT, DJMMYSETTING.DAT, MYSETTING.DAT, MYSETTING2.DAT)

It intends to not be very opinionated despite providing helpers to easily build a Rekordbox library manager app. See [USAGE.md](docs/USAGE.md).

The code for pdb, ANLZ and setting files was initially a port from [rekordcrate](https://github.com/Holzhaus/rekordcrate). This library is written in Zig, and its purpose has been to be a way for me to get more into the language and to try different ideas for my Rekordbox RE adventure. I intend to bring some (hopefully, the best) of those ideas back to rekordcrate. In the meantime, feel free to use this library as you please and get yourself into the world of Rekordbox reverse engineering.

## Build

Requires Zig 0.17.0 or newer.

```bash
zig build
```

## Dependencies

The OneLibrary store needs SQLCipher, picked by the `-Donelibrary` build option:
  - `vendored-sqlcipher` (default): compiles a bundled, `rl_`-prefixed SQLCipher amalgamation (SQLite included) via zig cc — no system library needed, and no symbol collision with a consumer's own SQLCipher;
  - `system-sqlcipher`: links the system `libsqlcipher`;
  - `off`: no OneLibrary support, no SQLCipher.

```bash
zig build -Donelibrary=system-sqlcipher
```

On Debian-family systems the native vendored build can fail with `'asm/types.h' file not found`. Zig's libc detection misses the multiarch include directory there. Pass an explicit target such as `-Dtarget=x86_64-linux-gnu` to build against Zig's bundled libc headers instead.

The vendored backend derives the database key with `std.crypto`, so a Debug build spends about 4 seconds on every open of `exportLibrary.db`, against about 0.25 in ReleaseSafe. Run the vendored tests with `-Doptimize=ReleaseSafe`: the Debug run takes around 18 minutes, the ReleaseSafe one around 1.

## Build API docs

```bash
zig build docs  # output in zig-out/docs
```

## Use as a dependency

```bash
zig fetch --save=rekordlib <url-or-path-to-this-repo>
```

```zig
const rekordlib = b.dependency("rekordlib", .{});
exe.root_module.addImport("rekordlib", rekordlib.module("rekordlib"));
```

The `-Donelibrary` values pass through as dependency options, e.g. `b.dependency("rekordlib", .{ .onelibrary = "vendored-sqlcipher" })`.

## Use from C, C++ or Rust

`zig build` also installs a C API: the static library `rekordlib_c` (everything inside, SQLCipher included) and its header `rekordlib.h`. A Rust crate wraps it. See [C_API.md](docs/C_API.md).

## License

MPL-2.0 License. See [LICENSE](LICENSE) for more information.
