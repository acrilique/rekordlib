// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

//! OneLibrary storage (`exportLibrary.db`).
//!
//! The db is SQLCipher v4 defaults in passphrase mode; the SQLCipher
//! amalgamation (vendored under `vendor/sqlcipher/`, see its README) provides
//! the b-tree engine and this module provides everything else:
//!
//! * the crypto provider — implemented over `std.crypto` and registered
//!   through SQLCipher's documented `SQLCIPHER_CRYPTO_CUSTOM` hook, so no
//!   third-party crypto C is vendored;
//! * a thin SQLite wrapper over the symbol-renamed C API;
//! * the read models ([Library](#rekordlib.onelibrary.Library)): every row of the 22 OneLibrary
//!   tables, schema-pinned and arena-owned, with keyed access for the
//!   joins the device reader ([DeviceExport](#rekordlib.device_export.DeviceExport)) needs;
//! * the write layer ([Writer](#rekordlib.onelibrary.Writer)): creates a fresh export's db (the
//!   real schema plus its seeded defaults), inserts rows over the read
//!   models, and closes in the on-disk shape of exports Rekordbox
//!   writes.
//!
//! Build modes (`-Donelibrary=off|vendored-sqlcipher|system-sqlcipher`): `off` compiles
//! this module's types away from the binary (every runtime entry point
//! is guarded by a comptime `@compileError`); `vendored-sqlcipher` compiles the
//! prefixed amalgamation with zig cc; `system-sqlcipher` binds the
//! consumer's own unprefixed SQLCipher.
//!
//! Glossary for terms used throughout the library's docs:
//!
//! * OneLibrary (OL) — the `exportLibrary.db` store newer exports carry
//!   next to the pdb; "OL" is its shorthand used throughout the
//!   library's docs.
//! * rbox — a previous OneLibrary implementation this module was checked
//!   against (https://github.com/mhgnd/rbox).
//! * fixtures — the real-export captures under `testdata/`; the
//!   with_anlz fixture is `testdata/ol/`.

const std = @import("std");
const bin = @import("bin.zig");
const budget = @import("budget.zig");
const util = @import("util.zig");
const opts = @import("options");
const c = @import("c");

pub const mode = opts.onelibrary;

fn olDisabled() noreturn {
    @compileError("rekordlib was built with -Donelibrary=off; rebuild with -Donelibrary=vendored-sqlcipher (or =system-sqlcipher) to use the OneLibrary store");
}

/// off/vendored-sqlcipher bind `rl_`-renamed symbols (typedefs included; `off`
/// translates the renamed header without compiling any C); system-sqlcipher binds
/// the consumer's unprefixed SQLCipher.
const prefix: []const u8 = switch (mode) {
    .@"system-sqlcipher" => "",
    .off, .@"vendored-sqlcipher" => "rl_",
};

fn cfn(comptime name: []const u8) @TypeOf(@field(c, prefix ++ name)) {
    return @field(c, prefix ++ name);
}

const cStmt = @field(c, prefix ++ "sqlite3_stmt");

const api = switch (mode) {
    .off => {},
    else => struct {
        const open_v2 = cfn("sqlite3_open_v2");
        const close_v2 = cfn("sqlite3_close_v2");
        const errmsg = cfn("sqlite3_errmsg");
        const extended_errcode = cfn("sqlite3_extended_errcode");
        const exec = cfn("sqlite3_exec");
        const prepare_v2 = cfn("sqlite3_prepare_v2");
        const finalize = cfn("sqlite3_finalize");
        const step = cfn("sqlite3_step");
        const reset = cfn("sqlite3_reset");
        const clear_bindings = cfn("sqlite3_clear_bindings");
        const column_count = cfn("sqlite3_column_count");
        const column_name = cfn("sqlite3_column_name");
        const column_type = cfn("sqlite3_column_type");
        const column_int64 = cfn("sqlite3_column_int64");
        const column_double = cfn("sqlite3_column_double");
        const column_text = cfn("sqlite3_column_text");
        const column_blob = cfn("sqlite3_column_blob");
        const column_bytes = cfn("sqlite3_column_bytes");
        const bind_null = cfn("sqlite3_bind_null");
        const bind_int64 = cfn("sqlite3_bind_int64");
        const bind_double = cfn("sqlite3_bind_double");
        const bind_text = cfn("sqlite3_bind_text");
        const bind_blob = cfn("sqlite3_bind_blob");
        const last_insert_rowid = cfn("sqlite3_last_insert_rowid");
        const changes = cfn("sqlite3_changes");
        const libversion = cfn("sqlite3_libversion");
    },
};

// ---------------------------------------------------------------------------
// Crypto provider (SQLCIPHER_CRYPTO_CUSTOM over std.crypto)
// ---------------------------------------------------------------------------

const SQLCIPHER_DECRYPT: c_int = 0;
const SQLCIPHER_ENCRYPT: c_int = 1;

const SQLCIPHER_HMAC_SHA1: c_int = 0;
const SQLCIPHER_HMAC_SHA256: c_int = 1;
const SQLCIPHER_HMAC_SHA512: c_int = 2;

/// The kdf callback's algorithm ids, named as in the amalgamation's own
/// `SQLCIPHER_PBKDF2_HMAC_*` defines.
const SQLCIPHER_PBKDF2_HMAC_SHA1: c_int = 0;
const SQLCIPHER_PBKDF2_HMAC_SHA256: c_int = 1;
const SQLCIPHER_PBKDF2_HMAC_SHA512: c_int = 2;

/// Mirrors `struct sqlcipher_provider` from sqlcipher.h.
const Provider = extern struct {
    init: ?*const fn () callconv(.c) c_int = null,
    shutdown: ?*const fn () callconv(.c) void = null,
    get_provider_name: *const fn (?*anyopaque) callconv(.c) [*:0]const u8,
    add_random: *const fn (?*anyopaque, ?[*]const u8, c_int) callconv(.c) c_int,
    random: *const fn (?*anyopaque, ?[*]u8, c_int) callconv(.c) c_int,
    hmac: *const fn (?*anyopaque, c_int, ?[*]const u8, c_int, ?[*]const u8, c_int, ?[*]const u8, c_int, ?[*]u8) callconv(.c) c_int,
    kdf: *const fn (?*anyopaque, c_int, ?[*]const u8, c_int, ?[*]const u8, c_int, c_int, c_int, ?[*]u8) callconv(.c) c_int,
    cipher: *const fn (?*anyopaque, c_int, ?[*]const u8, c_int, ?[*]const u8, ?[*]const u8, c_int, ?[*]u8) callconv(.c) c_int,
    get_cipher: *const fn (?*anyopaque) callconv(.c) [*:0]const u8,
    get_key_sz: *const fn (?*anyopaque) callconv(.c) c_int,
    get_iv_sz: *const fn (?*anyopaque) callconv(.c) c_int,
    get_block_sz: *const fn (?*anyopaque) callconv(.c) c_int,
    get_hmac_sz: *const fn (?*anyopaque, c_int) callconv(.c) c_int,
    ctx_init: *const fn (*?*anyopaque) callconv(.c) c_int,
    ctx_free: *const fn (*?*anyopaque) callconv(.c) c_int,
    fips_status: *const fn (?*anyopaque) callconv(.c) c_int,
    get_provider_version: *const fn (?*anyopaque) callconv(.c) [*:0]const u8,
    next: ?*Provider = null,
};

/// OS entropy source seed for salt/IV generation. SQLCipher passes the
/// provider ctx to every callback but gives `ctx_init` no input, so
/// [Db.open](#rekordlib.onelibrary.Db.open) parks its Io here, and
/// `providerCtxInit` copies it into each provider ctx:
/// an open db pins its own Io instead of racing on whatever
/// [Db.open](#rekordlib.onelibrary.Db.open) ran last. The
/// seed itself is module-global, so `open_gate` serializes the
/// open-to-key stretch that reads it: a concurrent open cannot swap
/// another db's entropy source in.
var io_seed: ?std.Io = null;
var open_gate: std.Io.Mutex = .init;

fn providerHmac(
    ctx: ?*anyopaque,
    algorithm: c_int,
    hmac_key: ?[*]const u8,
    key_sz: c_int,
    in: ?[*]const u8,
    in_sz: c_int,
    in2: ?[*]const u8,
    in2_sz: c_int,
    out: ?[*]u8,
) callconv(.c) c_int {
    _ = ctx;
    if (hmac_key == null or out == null) return c.SQLITE_ERROR;
    if (key_sz < 0 or in_sz < 0 or in2_sz < 0) return c.SQLITE_ERROR;
    const key = hmac_key.?[0..@intCast(key_sz)];
    const buf1 = if (in) |p| p[0..@intCast(in_sz)] else &[_]u8{};
    const buf2 = if (in2) |p| p[0..@intCast(in2_sz)] else &[_]u8{};

    switch (algorithm) {
        // page hmacs: HMAC-SHA512(hmac_key, ciphertext+IV || LE page number)
        SQLCIPHER_HMAC_SHA512 => mac(std.crypto.auth.hmac.sha2.HmacSha512, key, buf1, buf2, out.?),
        SQLCIPHER_HMAC_SHA256 => mac(std.crypto.auth.hmac.sha2.HmacSha256, key, buf1, buf2, out.?),
        SQLCIPHER_HMAC_SHA1 => mac(std.crypto.auth.hmac.HmacSha1, key, buf1, buf2, out.?),
        else => return c.SQLITE_ERROR,
    }
    return c.SQLITE_OK;
}

fn mac(comptime Hmac: type, key: []const u8, buf1: []const u8, buf2: []const u8, out: [*]u8) void {
    var h = Hmac.init(key);
    h.update(buf1);
    if (buf2.len > 0) h.update(buf2);
    var digest: [Hmac.mac_length]u8 = undefined;
    h.final(&digest);
    @memcpy(out[0..digest.len], &digest);
}

/// PBKDF2-HMAC from `src/pbkdf2_object.zig`, which the vendored build
/// compiles optimized in every mode: the 256000 rounds of an open take
/// seconds otherwise. `algorithm` is the kdf callback's own id.
extern fn rl_pbkdf2_hmac(
    algorithm: c_int,
    password: [*]const u8,
    password_len: usize,
    salt: [*]const u8,
    salt_len: usize,
    rounds: u32,
    key: [*]u8,
    key_len: usize,
) c_int;

fn providerKdf(
    ctx: ?*anyopaque,
    algorithm: c_int,
    pass: ?[*]const u8,
    pass_sz: c_int,
    salt: ?[*]const u8,
    salt_sz: c_int,
    workfactor: c_int,
    key_sz: c_int,
    key: ?[*]u8,
) callconv(.c) c_int {
    _ = ctx;
    if (pass == null or salt == null or key == null) return c.SQLITE_ERROR;
    if (pass_sz < 0 or salt_sz < 0 or key_sz <= 0 or workfactor <= 0) return c.SQLITE_ERROR;
    switch (algorithm) {
        // v4 default: key = PBKDF2-HMAC-SHA512(passphrase, salt, 256000)
        SQLCIPHER_PBKDF2_HMAC_SHA512, SQLCIPHER_PBKDF2_HMAC_SHA256, SQLCIPHER_PBKDF2_HMAC_SHA1 => {},
        else => return c.SQLITE_ERROR,
    }
    const failed = rl_pbkdf2_hmac(
        algorithm,
        pass.?,
        @intCast(pass_sz),
        salt.?,
        @intCast(salt_sz),
        @intCast(workfactor),
        key.?,
        @intCast(key_sz),
    );
    return if (failed == 0) c.SQLITE_OK else c.SQLITE_ERROR;
}

const CbcError = error{ BufferTooSmall, NotBlockAligned };

/// AES-256-CBC over a whole number of 16-byte blocks (pages are);
/// std.crypto ships no CBC mode. Free of C types, so it is tested
/// against published vectors.
fn cbc(comptime encrypt: bool, key: [32]u8, iv: [16]u8, dst: []u8, src: []const u8) CbcError!void {
    if (dst.len < src.len) return error.BufferTooSmall;
    if (src.len % 16 != 0) return error.NotBlockAligned;
    const aes = if (encrypt)
        std.crypto.core.aes.Aes256.initEnc(key)
    else
        std.crypto.core.aes.Aes256.initDec(key);
    var chain = iv;
    var i: usize = 0;
    while (i < src.len) : (i += 16) {
        if (encrypt) {
            var block: [16]u8 = undefined;
            for (0..16) |j| block[j] = src[i + j] ^ chain[j];
            aes.encrypt(dst[i..][0..16], &block);
            chain = dst[i..][0..16].*;
        } else {
            var plain: [16]u8 = undefined;
            aes.decrypt(&plain, src[i..][0..16]);
            for (0..16) |j| dst[i + j] = plain[j] ^ chain[j];
            chain = src[i..][0..16].*;
        }
    }
}

fn providerCipher(
    ctx: ?*anyopaque,
    enc: c_int,
    key: ?[*]const u8,
    key_sz: c_int,
    iv: ?[*]const u8,
    in: ?[*]const u8,
    in_sz: c_int,
    out: ?[*]u8,
) callconv(.c) c_int {
    _ = ctx;
    if (key == null or iv == null or in == null or out == null) return c.SQLITE_ERROR;
    if (key_sz != 32) return c.SQLITE_ERROR;
    if (in_sz < 0 or @rem(in_sz, 16) != 0) return c.SQLITE_ERROR;
    const n: usize = @intCast(in_sz);
    if (enc == SQLCIPHER_ENCRYPT)
        cbc(true, key.?[0..32].*, iv.?[0..16].*, out.?[0..n], in.?[0..n]) catch return c.SQLITE_ERROR
    else
        cbc(false, key.?[0..32].*, iv.?[0..16].*, out.?[0..n], in.?[0..n]) catch return c.SQLITE_ERROR;
    return c.SQLITE_OK;
}

fn providerAddRandom(ctx: ?*anyopaque, buffer: ?[*]const u8, length: c_int) callconv(.c) c_int {
    _ = ctx;
    _ = buffer;
    _ = length;
    return c.SQLITE_OK;
}

fn providerRandom(ctx: ?*anyopaque, buffer: ?[*]u8, length: c_int) callconv(.c) c_int {
    if (ctx == null or buffer == null or length < 0) return c.SQLITE_ERROR;
    const io: *std.Io = @ptrCast(@alignCast(ctx.?));
    io.random(buffer.?[0..@intCast(length)]);
    return c.SQLITE_OK;
}

fn providerGetName(ctx: ?*anyopaque) callconv(.c) [*:0]const u8 {
    _ = ctx;
    return "zig-std-crypto";
}

fn providerGetCipher(ctx: ?*anyopaque) callconv(.c) [*:0]const u8 {
    _ = ctx;
    return "aes-256-cbc";
}

fn providerGetKeySz(ctx: ?*anyopaque) callconv(.c) c_int {
    _ = ctx;
    return 32;
}

fn providerGetIvSz(ctx: ?*anyopaque) callconv(.c) c_int {
    _ = ctx;
    return 16;
}

fn providerGetBlockSz(ctx: ?*anyopaque) callconv(.c) c_int {
    _ = ctx;
    return 16;
}

fn providerGetHmacSz(ctx: ?*anyopaque, algorithm: c_int) callconv(.c) c_int {
    _ = ctx;
    return switch (algorithm) {
        SQLCIPHER_HMAC_SHA1 => 20,
        SQLCIPHER_HMAC_SHA256 => 32,
        SQLCIPHER_HMAC_SHA512 => 64,
        else => 0,
    };
}

/// Snapshots the `io_seed` Io into the provider ctx sqlcipher
/// hands to every callback. Before the first open the seed is null
/// (sqlcipher's library init also comes through here) and the ctx stays
/// null; `providerRandom` refuses then.
fn providerCtxInit(ctx: *?*anyopaque) callconv(.c) c_int {
    ctx.* = null;
    if (io_seed) |io| {
        const holder = std.heap.page_allocator.create(std.Io) catch return c.SQLITE_ERROR;
        holder.* = io;
        ctx.* = holder;
    }
    return c.SQLITE_OK;
}

fn providerCtxFree(ctx: *?*anyopaque) callconv(.c) c_int {
    if (ctx.*) |p| std.heap.page_allocator.destroy(@as(*std.Io, @ptrCast(@alignCast(p))));
    ctx.* = null;
    return c.SQLITE_OK;
}

fn providerFipsStatus(ctx: ?*anyopaque) callconv(.c) c_int {
    _ = ctx;
    return 0;
}

fn providerGetVersion(ctx: ?*anyopaque) callconv(.c) [*:0]const u8 {
    _ = ctx;
    return "std.crypto";
}

/// Called by the amalgamation at library init (SQLITE_EXTRA_INIT ->
/// sqlcipher_extra_init -> SQLCIPHER_PROVIDER_SETUP) because the vendored
/// build defines SQLCIPHER_CRYPTO_CUSTOM=rl_sqlcipher_zig_provider_setup.
/// Exported in that build alone: in `system-sqlcipher` mode the
/// consumer's own provider is used, and the key derivation this one
/// links against is not built.
fn providerSetup(p: *Provider) callconv(.c) c_int {
    p.* = .{
        .init = null,
        .shutdown = null,
        .get_provider_name = providerGetName,
        .add_random = providerAddRandom,
        .random = providerRandom,
        .hmac = providerHmac,
        .kdf = providerKdf,
        .cipher = providerCipher,
        .get_cipher = providerGetCipher,
        .get_key_sz = providerGetKeySz,
        .get_iv_sz = providerGetIvSz,
        .get_block_sz = providerGetBlockSz,
        .get_hmac_sz = providerGetHmacSz,
        .ctx_init = providerCtxInit,
        .ctx_free = providerCtxFree,
        .fips_status = providerFipsStatus,
        .get_provider_version = providerGetVersion,
        .next = null,
    };
    return c.SQLITE_OK;
}

comptime {
    if (mode == .@"vendored-sqlcipher")
        @export(&providerSetup, .{ .name = "rl_sqlcipher_zig_provider_setup" });
}

// ---------------------------------------------------------------------------
// SQLite wrapper
// ---------------------------------------------------------------------------

/// rbox 0.1.5 `conn.rs` MAGIC with each byte decremented.
const passphrase = "r8gddnr4k847830ar6cqzbkk0el6qytmb3trbbx805jm74vez64i5o8fnrqryqls";

comptime {
    // The passphrase is inlined into the key pragma's SQL string; a
    // single quote would break out of the literal.
    if (std.mem.indexOfScalar(u8, passphrase, '\'') != null)
        @compileError("ol.passphrase must not contain a single quote");
}

pub const SqlError = error{ Sqlite, OutOfMemory };

/// What SQLite said about a failure that surfaced as `error.Sqlite`,
/// copied out of the connection so it outlives it. Filled by the opens
/// that take one, and from then on by every failing call on the
/// connection or one of its statements.
pub const Diagnostic = struct {
    /// SQLite's extended result code; 0 when nothing was captured or
    /// SQLite itself reported no error (a failure this library raised
    /// over a well-formed result, such as a missing row).
    code: c_int = 0,
    buf: [200]u8 = undefined,
    len: usize = 0,

    /// SQLite's message for `code`, cut to the buffer; empty when
    /// `code` is 0.
    pub fn message(d: *const Diagnostic) []const u8 {
        return d.buf[0..d.len];
    }

    fn set(d: *Diagnostic, code: c_int, text: []const u8) void {
        d.code = code;
        d.len = if (code == 0) 0 else @min(text.len, d.buf.len);
        @memcpy(d.buf[0..d.len], text[0..d.len]);
    }
};

pub const StepResult = enum { row, done };

/// One prepared statement over an open [Db](#rekordlib.onelibrary.Db).
pub const Stmt = struct {
    handle: *cStmt,
    /// The connection that prepared the statement; its diagnostic takes
    /// the statement's failures.
    db: Db,

    fn fail(self: Stmt) SqlError {
        self.db.note();
        return error.Sqlite;
    }

    pub fn step(self: Stmt) SqlError!StepResult {
        return switch (api.step(self.handle)) {
            c.SQLITE_ROW => .row,
            c.SQLITE_DONE => .done,
            else => self.fail(),
        };
    }

    pub fn finalize(self: Stmt) void {
        _ = api.finalize(self.handle);
    }

    pub fn resetAndClear(self: Stmt) SqlError!void {
        if (api.reset(self.handle) != c.SQLITE_OK) return self.fail();
        _ = api.clear_bindings(self.handle);
    }

    pub fn columnCount(self: Stmt) usize {
        return @intCast(api.column_count(self.handle));
    }

    /// Borrowed for the lifetime of the statement.
    pub fn columnName(self: Stmt, i: usize) [:0]const u8 {
        const name = api.column_name(self.handle, @intCast(i));
        return std.mem.span(@as([*:0]const u8, @ptrCast(name)));
    }

    pub fn isNull(self: Stmt, i: usize) bool {
        return api.column_type(self.handle, @intCast(i)) == c.SQLITE_NULL;
    }

    pub fn readInt(self: Stmt, i: usize) i64 {
        return api.column_int64(self.handle, @intCast(i));
    }

    pub fn readFloat(self: Stmt, i: usize) f64 {
        return api.column_double(self.handle, @intCast(i));
    }

    /// UTF-8 text, borrowed for the lifetime of the statement.
    pub fn readText(self: Stmt, i: usize) []const u8 {
        const ptr = api.column_text(self.handle, @intCast(i)) orelse return &[_]u8{};
        const len: usize = @intCast(api.column_bytes(self.handle, @intCast(i)));
        return @as([*]const u8, @ptrCast(ptr))[0..len];
    }

    /// Blob bytes, borrowed for the lifetime of the statement.
    pub fn readBlob(self: Stmt, i: usize) []const u8 {
        const ptr = api.column_blob(self.handle, @intCast(i)) orelse return &[_]u8{};
        const len: usize = @intCast(api.column_bytes(self.handle, @intCast(i)));
        return @as([*]const u8, @ptrCast(ptr))[0..len];
    }

    pub fn bindNull(self: Stmt, i: usize) SqlError!void {
        if (api.bind_null(self.handle, @intCast(i)) != c.SQLITE_OK) return self.fail();
    }

    pub fn bindInt(self: Stmt, i: usize, v: i64) SqlError!void {
        if (api.bind_int64(self.handle, @intCast(i), v) != c.SQLITE_OK) return self.fail();
    }

    pub fn bindFloat(self: Stmt, i: usize, v: f64) SqlError!void {
        if (api.bind_double(self.handle, @intCast(i), v) != c.SQLITE_OK) return self.fail();
    }

    /// `text` is copied by SQLite before the call returns (SQLITE_TRANSIENT).
    pub fn bindText(self: Stmt, i: usize, text: []const u8) SqlError!void {
        const rc = api.bind_text(self.handle, @intCast(i), text.ptr, @intCast(text.len), sqlite_transient());
        if (rc != c.SQLITE_OK) return self.fail();
    }

    /// `text` is read by SQLite when the statement is next stepped, not
    /// copied (SQLITE_STATIC), and must stay valid until then. The
    /// row-binding paths use it: caller rows outlive their step, so the
    /// copy [bindText](#rekordlib.onelibrary.Stmt.bindText) pays is pure overhead there.
    fn bindTextStatic(self: Stmt, i: usize, text: []const u8) SqlError!void {
        const rc = api.bind_text(self.handle, @intCast(i), text.ptr, @intCast(text.len), null);
        if (rc != c.SQLITE_OK) return self.fail();
    }

    /// `blob` is copied by SQLite before the call returns (SQLITE_TRANSIENT).
    pub fn bindBlob(self: Stmt, i: usize, blob: []const u8) SqlError!void {
        const rc = api.bind_blob(self.handle, @intCast(i), blob.ptr, @intCast(blob.len), sqlite_transient());
        if (rc != c.SQLITE_OK) return self.fail();
    }
};

/// The value SQLite's headers call SQLITE_TRANSIENT (-1 cast to the
/// destructor type): tell SQLite to copy the bound memory.
fn sqlite_transient() ?*const fn (?*anyopaque) callconv(.c) void {
    return @ptrFromInt(@as(usize, @bitCast(@as(isize, -1))));
}

/// An open OneLibrary database. [open](#rekordlib.onelibrary.Db.open) reads an existing db and
/// recovers its WAL state; [openReadWriteCreate](#rekordlib.onelibrary.Db.openReadWriteCreate)
/// also creates the file; [openReadOnly](#rekordlib.onelibrary.Db.openReadOnly) reads one
/// without writing anything next to it. All apply the OL passphrase.
pub const Db = struct {
    handle: *c.sqlite3,
    /// Bytes physically present under the db's path at open time: the
    /// main file plus any `-wal`/`-shm` sidecars.
    /// [mainFileSize](#rekordlib.onelibrary.Db.mainFileSize) clamps SQLite's reported size to this
    /// value; see it for why the clamp is needed.
    physical_bytes: u64 = 0,
    /// Where this connection's failures are recorded as they happen,
    /// its statements' included, so the detail survives a rollback and
    /// the close; set by the opens that take one.
    diagnostic: ?*Diagnostic = null,

    pub const OpenError = SqlError;

    /// `io` seeds the crypto provider's entropy source
    /// (`io_seed`; salt/IV generation on write); read-only
    /// sessions never draw from it.
    pub fn open(io: std.Io, path: [:0]const u8) OpenError!Db {
        return openFlags(io, path, path, c.SQLITE_OPEN_READWRITE, true, null);
    }

    /// Opens an existing db for reading without touching the disk: no
    /// locks and no `-wal`/`-shm` sidecars, so a write-protected device
    /// reads like any other. The exception is a db with a non-empty
    /// `-wal` beside it (a writer died before its checkpoint): the main
    /// file alone may be stale there, so this falls back to
    /// [open](#rekordlib.onelibrary.Db.open), which recovers the WAL and
    /// needs write access to do it.
    /// A failure's detail — of the open, and of the reads that follow —
    /// lands in `diag` when one is given.
    pub fn openReadOnly(io: std.Io, path: [:0]const u8, diag: ?*Diagnostic) OpenError!Db {
        var wal_buf: [std.fs.max_path_bytes]u8 = undefined;
        const wal = std.mem.printSentinel(&wal_buf, "{s}-wal", .{path}, 0) catch return error.Sqlite;
        if (sizeOf(std.Io.Dir.cwd().statFile(io, wal, .{})) != 0)
            return openFlags(io, path, path, c.SQLITE_OPEN_READWRITE, true, diag);

        // `immutable` is a URI parameter; the path's own `%`, `?` and `#`
        // must not read as URI syntax, nor a leading `//` as an authority.
        var uri_buf: [3 * std.fs.max_path_bytes + 32]u8 = undefined;
        var uri: std.Io.Writer = .fixed(&uri_buf);
        uri.writeAll(if (std.mem.startsWith(u8, path, "/")) "file://" else "file:") catch unreachable;
        for (path) |byte| switch (byte) {
            '%', '?', '#' => uri.print("%{X:0>2}", .{byte}) catch return error.Sqlite,
            else => uri.writeByte(byte) catch return error.Sqlite,
        };
        uri.writeAll("?immutable=1\x00") catch return error.Sqlite;
        const name = uri.buffered();
        return openFlags(io, name[0 .. name.len - 1 :0], path, c.SQLITE_OPEN_READONLY | c.SQLITE_OPEN_URI, true, diag);
    }

    pub fn openReadWriteCreate(io: std.Io, path: [:0]const u8) OpenError!Db {
        return openFlags(io, path, path, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, true, null);
    }

    /// Opens a db without applying the OL passphrase: plaintext fixtures
    /// (`testdata/ol/`) and consumer-written plain SQLite files. SQLCipher
    /// reads an unkeyed plaintext file exactly like stock SQLite.
    pub fn openPlaintext(io: std.Io, path: [:0]const u8) OpenError!Db {
        return openFlags(io, path, path, c.SQLITE_OPEN_READWRITE, false, null);
    }

    /// Creates or opens a plaintext db without applying the OL
    /// passphrase ([Writer.create](#rekordlib.onelibrary.Writer.create) with `plaintext` writes
    /// such files).
    pub fn openPlaintextReadWriteCreate(io: std.Io, path: [:0]const u8) OpenError!Db {
        return openFlags(io, path, path, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, false, null);
    }

    /// `name` is what SQLite opens (a path, or a URI with
    /// `SQLITE_OPEN_URI`); `path` is the db file it names.
    fn openFlags(
        io: std.Io,
        name: [:0]const u8,
        path: [:0]const u8,
        flags: c_int,
        keyed: bool,
        diag: ?*Diagnostic,
    ) OpenError!Db {
        if (mode == .off) olDisabled();
        // Hold the gate until the key pragma has copied the seed into
        // this db's provider ctx (plaintext opens need no seed, but the
        // library init inside the first open_v2 reads it too).
        open_gate.lockUncancelable(io);
        defer open_gate.unlock(io);
        io_seed = io;
        var handle: ?*c.sqlite3 = null;
        const rc = api.open_v2(name.ptr, &handle, flags, null);
        if (rc != c.SQLITE_OK) {
            if (handle) |h| {
                if (diag) |d| (Db{ .handle = h }).diagnose(d);
                _ = api.close_v2(h);
            } else if (diag) |d| d.set(rc, "out of memory");
            return error.Sqlite;
        }
        var db = Db{ .handle = handle.?, .diagnostic = diag };
        errdefer db.close();
        db.physical_bytes = physicalSize(io, path);
        if (!keyed) return db;
        // key before any page read
        const key_sql = "PRAGMA key = '" ++ passphrase ++ "';";
        try db.exec(key_sql);
        return db;
    }

    /// The on-disk byte sum of the db file and its journal sidecars,
    /// missing files counting zero. Failures also count zero: an
    /// understated size only tightens the decode `Budget`
    /// (fail-closed).
    fn physicalSize(io: std.Io, path: [:0]const u8) u64 {
        const cwd = std.Io.Dir.cwd();
        var total: u64 = sizeOf(cwd.statFile(io, path, .{}));
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        inline for (.{ "-wal", "-shm" }) |suffix| {
            const side = std.mem.printSentinel(&buf, "{s}{s}", .{ path, suffix }, 0) catch return total;
            total += sizeOf(cwd.statFile(io, side, .{}));
        }
        return total;
    }

    fn sizeOf(stat: std.Io.Dir.StatFileError!std.Io.Dir.Stat) u64 {
        return if (stat) |s| s.size else |err| switch (err) {
            error.FileNotFound, error.NotDir => 0,
            else => 0,
        };
    }

    pub fn close(self: Db) void {
        _ = api.close_v2(self.handle);
    }

    /// Copies the connection's most recent failure into `diag`, to be
    /// read after the connection is closed. Leaves `diag` as it is when
    /// the connection reports none — a rollback clears it, and an
    /// earlier capture is the better record.
    fn diagnose(self: Db, diag: *Diagnostic) void {
        const code = api.extended_errcode(self.handle);
        if (code != c.SQLITE_OK) diag.set(code, self.lastError());
    }

    fn note(self: Db) void {
        if (self.diagnostic) |d| self.diagnose(d);
    }

    /// Last error message, borrowed from the handle.
    pub fn lastError(self: Db) [:0]const u8 {
        return std.mem.span(@as([*:0]const u8, @ptrCast(api.errmsg(self.handle))));
    }

    pub fn exec(self: Db, sql: [:0]const u8) SqlError!void {
        if (api.exec(self.handle, sql.ptr, null, null, null) != c.SQLITE_OK) {
            self.note();
            return error.Sqlite;
        }
    }

    pub fn prepare(self: Db, sql: [:0]const u8) SqlError!Stmt {
        var stmt: ?*cStmt = null;
        const rc = api.prepare_v2(self.handle, sql.ptr, -1, &stmt, null);
        if (rc != c.SQLITE_OK) {
            self.note();
            return error.Sqlite;
        }
        return .{ .handle = stmt.?, .db = self };
    }

    /// Convenience one-shot scalar (COUNT(*) etc.).
    pub fn scalarInt(self: Db, sql: [:0]const u8) SqlError!i64 {
        var stmt = try self.prepare(sql);
        defer stmt.finalize();
        if (try stmt.step() != .row) return error.Sqlite;
        return stmt.readInt(0);
    }

    /// The main database file's size in bytes as SQLite accounts it: page
    /// count times page size, clamped to the bytes physically on disk at
    /// open time (`physical_bytes`: main file plus `-wal`/`-shm`
    /// sidecars). SQLite's page count is attacker-writable metadata: a
    /// forged WAL commit frame or a patched page-1 header can make
    /// `PRAGMA page_count` claim any size without moving a byte of real
    /// input, so the decode `Budget` draws from what the disk
    /// actually holds, never from what the header claims. WAL sidecar
    /// bulk is otherwise excluded from the account: the budget wants the
    /// bytes that declare the rows, not uncheckpointed journal growth.
    pub fn mainFileSize(self: Db) SqlError!u64 {
        const page_size: u64 = @intCast(try self.scalarInt("PRAGMA page_size;"));
        const page_count: u64 = @intCast(try self.scalarInt("PRAGMA page_count;"));
        return @min(page_size *| page_count, self.physical_bytes);
    }

    pub fn lastInsertRowid(self: Db) i64 {
        return api.last_insert_rowid(self.handle);
    }

    pub fn changes(self: Db) i64 {
        return api.changes(self.handle);
    }
};

pub fn sqliteVersion() [:0]const u8 {
    if (mode == .off) olDisabled();
    return std.mem.span(@as([*:0]const u8, @ptrCast(api.libversion())));
}

// ---------------------------------------------------------------------------
// OneLibrary read models
// ---------------------------------------------------------------------------

/// Loading error of [Library.load](#rekordlib.onelibrary.Library.load): SQLite errors,
/// `SchemaMismatch` (a table's columns differ from the pinned schema), and
/// `LibraryTooLarge` — the decoded size was disproportionate to the
/// database file, over the `Budget` limit, rather than the host
/// running out of memory.
pub const LoadError = SqlError || error{ SchemaMismatch, LibraryTooLarge };

/// Bytes [Library.load](#rekordlib.onelibrary.Library.load) may ask for
/// per byte of database file (never less than the 1 MiB floor the pdb
/// parse shares).
///
/// SQLite stores a NULL, a 0, or a 1 in one header byte and nothing
/// else, and the models decode each to a 16-byte `?i64`: the densest
/// file real tables can form — `content` rows carrying their key and 45
/// NULLs — measures 13.9 bytes per file byte. Exports this library
/// writes measure 2.7 with full metadata and 7.3 with next to none, at
/// 20,000 tracks. So 16 is the lowest round figure that refuses no real
/// table, and a hostile file can cost no more than the most expandable
/// honest file of its size: at the 64 MiB read cap
/// ([ol_db_limit](#rekordlib.device_export.ol_db_limit)), 1 GiB.
pub const decode_multiplier: usize = 16;

/// An `album` row. `isComplation` [sic] is Pioneer's typo, kept verbatim
/// from the real schema.
pub const Album = struct {
    album_id: i64,
    name: ?[]const u8 = null,
    artist_id: ?i64 = null,
    image_id: ?i64 = null,
    isComplation: ?i64 = null,
    nameForSearch: ?[]const u8 = null,
};

/// An `artist` row; shared by the five content artist roles through the
/// `artist_id_<role>` foreign keys.
pub const Artist = struct {
    artist_id: i64,
    name: ?[]const u8 = null,
    nameForSearch: ?[]const u8 = null,
};

/// A `category` row: links a browse category to its `menuItem` column.
pub const Category = struct {
    category_id: i64,
    menuItem_id: ?i64 = null,
    sequenceNo: ?i64 = null,
    isVisible: ?i64 = null,
};

/// A `color` row: the eight fixed track colors.
pub const Color = struct {
    color_id: i64,
    name: ?[]const u8 = null,
};

/// A `content` row: one track. The central table of the db — every other
/// track-related table references it by `content_id`. Facts verified
/// against the with_anlz fixture:
///
/// * `analysisDataFilePath` is root-absolute to the track's ANLZ `.DAT`.
/// * `contentLink` = 788 224 = the pdb [Track](#rekordlib.pdb.Track) bitmask `0x000C0700`.
/// * `analysedBits` = 41 = the pdb [Track](#rekordlib.pdb.Track) `unknown5`.
/// * The artist foreign keys are named `artist_id_<role>`.
/// * `djPlayCount` and `artist_id_originalArtist` are missing from the
///   rbox 0.1.5 model.
pub const Content = struct {
    content_id: i64,
    title: ?[]const u8 = null,
    titleForSearch: ?[]const u8 = null,
    subtitle: ?[]const u8 = null,
    bpmx100: ?i64 = null,
    length: ?i64 = null,
    trackNo: ?i64 = null,
    discNo: ?i64 = null,
    artist_id_artist: ?i64 = null,
    artist_id_remixer: ?i64 = null,
    artist_id_originalArtist: ?i64 = null,
    artist_id_composer: ?i64 = null,
    artist_id_lyricist: ?i64 = null,
    album_id: ?i64 = null,
    genre_id: ?i64 = null,
    label_id: ?i64 = null,
    key_id: ?i64 = null,
    color_id: ?i64 = null,
    image_id: ?i64 = null,
    djComment: ?[]const u8 = null,
    rating: ?i64 = null,
    releaseYear: ?i64 = null,
    releaseDate: ?[]const u8 = null,
    dateCreated: ?[]const u8 = null,
    dateAdded: ?[]const u8 = null,
    path: ?[]const u8 = null,
    fileName: ?[]const u8 = null,
    fileSize: ?i64 = null,
    fileType: ?i64 = null,
    bitrate: ?i64 = null,
    bitDepth: ?i64 = null,
    samplingRate: ?i64 = null,
    isrc: ?[]const u8 = null,
    djPlayCount: ?i64 = null,
    isHotCueAutoLoadOn: ?i64 = null,
    isKuvoDeliverStatusOn: ?i64 = null,
    kuvoDeliveryComment: ?[]const u8 = null,
    masterDbId: ?i64 = null,
    masterContentId: ?i64 = null,
    analysisDataFilePath: ?[]const u8 = null,
    analysedBits: ?i64 = null,
    contentLink: ?i64 = null,
    hasModified: ?i64 = null,
    cueUpdateCount: ?i64 = null,
    analysisDataUpdateCount: ?i64 = null,
    informationUpdateCount: ?i64 = null,
};

/// A `cue` row: one point or loop of one track (`content_id`), or of a hot
/// cue bank (through `hotCueBankList_cue`). Every position is stored four
/// ways — microseconds, 150-fps analysis frames, MPEG frames, and sample
/// block offsets (`inFileOffsetInBlock` is lowercase but
/// `OutFileOffsetInBlock` capitalized, both verbatim). Fresh exports carry
/// no cue rows.
pub const Cue = struct {
    cue_id: i64,
    content_id: ?i64 = null,
    kind: ?i64 = null,
    colorTableIndex: ?i64 = null,
    cueComment: ?[]const u8 = null,
    isActiveLoop: ?i64 = null,
    beatLoopNumerator: ?i64 = null,
    beatLoopDenominator: ?i64 = null,
    inUsec: ?i64 = null,
    outUsec: ?i64 = null,
    in150FramePerSec: ?i64 = null,
    out150FramePerSec: ?i64 = null,
    inMpegFrameNumber: ?i64 = null,
    outMpegFrameNumber: ?i64 = null,
    inMpegAbs: ?i64 = null,
    outMpegAbs: ?i64 = null,
    inDecodingStartFramePosition: ?i64 = null,
    outDecodingStartFramePosition: ?i64 = null,
    inFileOffsetInBlock: ?i64 = null,
    OutFileOffsetInBlock: ?i64 = null,
    inNumberOfSampleInBlock: ?i64 = null,
    outNumberOfSampleInBlock: ?i64 = null,
};

/// A `genre` row: the db's copy of the pdb [Genre](#rekordlib.pdb.Genre) table.
pub const Genre = struct {
    genre_id: i64,
    name: ?[]const u8 = null,
};

/// A `history` row: one play-history session (parent 0 = root), sharing
/// its id with the pdb [HistoryPlaylist](#rekordlib.pdb.HistoryPlaylist)
/// row. Empty in fresh exports; entries live in `history_content`.
pub const History = struct {
    history_id: i64,
    sequenceNo: ?i64 = null,
    name: ?[]const u8 = null,
    attribute: ?i64 = null,
    history_id_parent: ?i64 = null,
};

/// A `history_content` row: one track of one history session.
pub const HistoryContent = struct {
    history_id: ?i64 = null,
    content_id: ?i64 = null,
    sequenceNo: ?i64 = null,
};

/// A `hotCueBankList` row: one hot cue bank (parent 0 = root); its cues
/// link through `hotCueBankList_cue`. Empty in fresh exports.
pub const HotCueBankList = struct {
    hotCueBankList_id: i64,
    sequenceNo: ?i64 = null,
    name: ?[]const u8 = null,
    image_id: ?i64 = null,
    attribute: ?i64 = null,
    hotCueBankList_id_parent: ?i64 = null,
};

/// A `hotCueBankList_cue` row: one cue of one bank.
pub const HotCueBankListCue = struct {
    hotCueBankList_id: ?i64 = null,
    cue_id: ?i64 = null,
    sequenceNo: ?i64 = null,
};

/// An `image` row: artwork referenced by content, playlist, and album
/// rows. `path` is the `b{id}.jpg` variant under the same
/// `{id/20+1:05}` shard as the pdb's `a{id}.jpg` thumbnails.
pub const Image = struct {
    image_id: i64,
    path: ?[]const u8 = null,
};

/// A `key` row: a musical key name; id 0 = no key (the port's FK
/// convention). The fixture's table is empty — its two tracks carry
/// `key_id` 0.
pub const Key = struct {
    key_id: i64,
    name: ?[]const u8 = null,
};

/// A `label` row.
pub const Label = struct {
    label_id: i64,
    name: ?[]const u8 = null,
};

/// A `menuItem` row: a browse column header (27 in the fixture), named
/// with the same `\u{fffa}`/`\u{fffb}` interlinear-annotation wrapping as
/// the pdb [Menu](#rekordlib.pdb.Menu) rows.
pub const MenuItem = struct {
    menuItem_id: i64,
    kind: ?i64 = null,
    name: ?[]const u8 = null,
};

/// A `myTag` row: the db's copy of the my-tag tree mirrored in
/// `exportExt.pdb`'s [TagOrCategory](#rekordlib.pdb.TagOrCategory) rows. `attribute` 1 = column
/// (container), 0 = leaf — the same bit the ext pdb stores as
/// `raw_is_category << 24`; parent 0 = root; ids are random-looking u32s
/// like ext tag ids.
pub const MyTag = struct {
    myTag_id: i64,
    sequenceNo: ?i64 = null,
    name: ?[]const u8 = null,
    attribute: ?i64 = null,
    myTag_id_parent: ?i64 = null,
};

/// A `myTag_content` row: track-to-tag junction; unlike the other
/// junctions it carries no `sequenceNo`.
pub const MyTagContent = struct {
    myTag_id: ?i64 = null,
    content_id: ?i64 = null,
};

/// A `playlist` row: one node of the playlist tree mirrored in the pdb
/// (`playlist_id_parent` 0 = root; the fixture's single leaf carries
/// `attribute` 0).
pub const Playlist = struct {
    playlist_id: i64,
    sequenceNo: ?i64 = null,
    name: ?[]const u8 = null,
    image_id: ?i64 = null,
    attribute: ?i64 = null,
    playlist_id_parent: ?i64 = null,
};

/// A `playlist_content` row: playlist membership.
pub const PlaylistContent = struct {
    playlist_id: ?i64 = null,
    content_id: ?i64 = null,
    sequenceNo: ?i64 = null,
};

/// The `property` row — a singleton; real exports carry exactly one.
/// `dbVersion` is a varchar holding `'10000'` (rbox models an INTEGER
/// defaulting to 1000); `deviceName` is the empty string in exports.
pub const Property = struct {
    deviceName: ?[]const u8 = null,
    dbVersion: ?[]const u8 = null,
    numberOfContents: ?i64 = null,
    createdDate: ?[]const u8 = null,
    backGroundColorType: ?i64 = null,
    myTagMasterDBID: ?i64 = null,
};

/// A `recommendedLike` row: a liked-track relation between two contents.
/// `createdDate` is an INTEGER here (rbox models TEXT).
pub const RecommendedLike = struct {
    content_id_1: ?i64 = null,
    content_id_2: ?i64 = null,
    rating: ?i64 = null,
    createdDate: ?i64 = null,
};

/// A `sort` row: the track-list column layout over `menuItem_id`.
/// `sort_id` is 0-based (fixture rows run 0..16).
pub const Sort = struct {
    sort_id: i64,
    menuItem_id: ?i64 = null,
    sequenceNo: ?i64 = null,
    isVisible: ?i64 = null,
    isSelectedAsSubColumn: ?i64 = null,
};

/// One table's wiring into the rest of the module: the row type, the
/// SQL table name, and the [Library](#rekordlib.onelibrary.Library) field its rows load into —
/// plus, where present, the keyed-access map (`map` and `id` are set
/// exactly for the primary-key tables
/// [Library.load](#rekordlib.onelibrary.Library.load) indexes) and the `writable` mark of the
/// families [Writer.insert](#rekordlib.onelibrary.Writer.insert) accepts.
const Table = struct {
    row: type,
    table: []const u8,
    rows: []const u8,
    map: ?[]const u8 = null,
    id: ?[]const u8 = null,
    writable: bool = false,
};

/// Every table except `property` (a singleton loaded by hand), in
/// schema order — the single registry the [Library.load](#rekordlib.onelibrary.Library.load),
/// keyed-access, and write paths all derive from.
const tables = [_]Table{
    .{ .row = Album, .table = "album", .rows = "albums", .map = "album_by_id", .id = "album_id", .writable = true },
    .{ .row = Artist, .table = "artist", .rows = "artists", .map = "artist_by_id", .id = "artist_id", .writable = true },
    .{ .row = Category, .table = "category", .rows = "categories", .map = "category_by_id", .id = "category_id" },
    .{ .row = Color, .table = "color", .rows = "colors", .map = "color_by_id", .id = "color_id" },
    .{ .row = Content, .table = "content", .rows = "contents", .map = "content_by_id", .id = "content_id", .writable = true },
    .{ .row = Cue, .table = "cue", .rows = "cues", .map = "cue_by_id", .id = "cue_id" },
    .{ .row = Genre, .table = "genre", .rows = "genres", .map = "genre_by_id", .id = "genre_id", .writable = true },
    .{ .row = History, .table = "history", .rows = "histories", .map = "history_by_id", .id = "history_id", .writable = true },
    .{ .row = HistoryContent, .table = "history_content", .rows = "history_contents", .writable = true },
    .{ .row = HotCueBankList, .table = "hotCueBankList", .rows = "hot_cue_bank_lists", .map = "hot_cue_bank_list_by_id", .id = "hotCueBankList_id" },
    .{ .row = HotCueBankListCue, .table = "hotCueBankList_cue", .rows = "hot_cue_bank_cues" },
    .{ .row = Image, .table = "image", .rows = "images", .map = "image_by_id", .id = "image_id", .writable = true },
    .{ .row = Key, .table = "key", .rows = "keys", .map = "key_by_id", .id = "key_id", .writable = true },
    .{ .row = Label, .table = "label", .rows = "labels", .map = "label_by_id", .id = "label_id", .writable = true },
    .{ .row = MenuItem, .table = "menuItem", .rows = "menu_items", .map = "menu_item_by_id", .id = "menuItem_id" },
    .{ .row = MyTag, .table = "myTag", .rows = "my_tags", .map = "my_tag_by_id", .id = "myTag_id", .writable = true },
    .{ .row = MyTagContent, .table = "myTag_content", .rows = "my_tag_contents", .writable = true },
    .{ .row = Playlist, .table = "playlist", .rows = "playlists", .map = "playlist_by_id", .id = "playlist_id", .writable = true },
    .{ .row = PlaylistContent, .table = "playlist_content", .rows = "playlist_contents", .writable = true },
    .{ .row = RecommendedLike, .table = "recommendedLike", .rows = "recommended_likes" },
    .{ .row = Sort, .table = "sort", .rows = "sorts", .map = "sort_by_id", .id = "sort_id" },
};

fn FilteredTables(comptime pred: fn (Table) bool) type {
    var n: usize = 0;
    for (tables) |t| {
        if (pred(t)) n += 1;
    }
    return [n]Table;
}

fn filterTables(comptime pred: fn (Table) bool) FilteredTables(pred) {
    var selected: FilteredTables(pred) = undefined;
    var n: usize = 0;
    for (tables) |t| {
        if (pred(t)) {
            selected[n] = t;
            n += 1;
        }
    }
    return selected;
}

/// What [Library.load](#rekordlib.onelibrary.Library.load) indexes and
/// [byId](#rekordlib.onelibrary.Library.byId) serves.
const id_tables = filterTables(struct {
    fn keyed(t: Table) bool {
        return t.map != null;
    }
}.keyed);

/// A whole `exportLibrary.db`, read into arena-owned models: every row of
/// every table, strings and all. The models mirror the real schema
/// exactly — column names verbatim (typos included), declaration order =
/// schema order, and every non-primary-key column optional, because the
/// real schema carries no NOT NULL anywhere; the fixture writes NULL
/// for unset foreign keys (`artist_id_remixer`) and empty strings
/// elsewhere (`isrc`), and both survive verbatim. Integer columns are
/// read through SQLite's numeric conversion; there are no enums — the
/// reader layer ([DeviceExport](#rekordlib.device_export.DeviceExport)) interprets raw values.
pub const Library = struct {
    arena: *std.heap.ArenaAllocator,
    /// The `Budget` the load allocated through, over the arena's
    /// allocator and proportional to the db file: `used` is the bytes
    /// the load asked for.
    budget: *budget.Budget,
    albums: []const Album = &.{},
    artists: []const Artist = &.{},
    categories: []const Category = &.{},
    colors: []const Color = &.{},
    contents: []const Content = &.{},
    cues: []const Cue = &.{},
    genres: []const Genre = &.{},
    histories: []const History = &.{},
    history_contents: []const HistoryContent = &.{},
    hot_cue_bank_lists: []const HotCueBankList = &.{},
    hot_cue_bank_cues: []const HotCueBankListCue = &.{},
    images: []const Image = &.{},
    keys: []const Key = &.{},
    labels: []const Label = &.{},
    menu_items: []const MenuItem = &.{},
    my_tags: []const MyTag = &.{},
    my_tag_contents: []const MyTagContent = &.{},
    playlists: []const Playlist = &.{},
    playlist_contents: []const PlaylistContent = &.{},
    recommended_likes: []const RecommendedLike = &.{},
    sorts: []const Sort = &.{},
    /// The singleton `property` row, or null when the table is empty.
    property: ?Property = null,

    /// Keyed access built by [Library.load](#rekordlib.onelibrary.Library.load): one id → row-index
    /// map per primary-key table ([byId](#rekordlib.onelibrary.Library.byId)), the pdb-side join
    /// by `content.path` ([contentByPath](#rekordlib.onelibrary.Library.contentByPath)), and the
    /// junction groupings — the schema's own four indexes (the only ones
    /// real files carry) plus `history_content` grouped by session, the
    /// join the device reader's play-history reads go through.
    album_by_id: std.AutoHashMapUnmanaged(i64, u32) = .empty,
    artist_by_id: std.AutoHashMapUnmanaged(i64, u32) = .empty,
    category_by_id: std.AutoHashMapUnmanaged(i64, u32) = .empty,
    color_by_id: std.AutoHashMapUnmanaged(i64, u32) = .empty,
    content_by_id: std.AutoHashMapUnmanaged(i64, u32) = .empty,
    cue_by_id: std.AutoHashMapUnmanaged(i64, u32) = .empty,
    genre_by_id: std.AutoHashMapUnmanaged(i64, u32) = .empty,
    history_by_id: std.AutoHashMapUnmanaged(i64, u32) = .empty,
    hot_cue_bank_list_by_id: std.AutoHashMapUnmanaged(i64, u32) = .empty,
    image_by_id: std.AutoHashMapUnmanaged(i64, u32) = .empty,
    key_by_id: std.AutoHashMapUnmanaged(i64, u32) = .empty,
    label_by_id: std.AutoHashMapUnmanaged(i64, u32) = .empty,
    menu_item_by_id: std.AutoHashMapUnmanaged(i64, u32) = .empty,
    my_tag_by_id: std.AutoHashMapUnmanaged(i64, u32) = .empty,
    playlist_by_id: std.AutoHashMapUnmanaged(i64, u32) = .empty,
    sort_by_id: std.AutoHashMapUnmanaged(i64, u32) = .empty,
    /// First row wins on duplicate paths — the schema enforces no
    /// uniqueness there. Rows with a NULL path are skipped (unkeyable,
    /// like NULL foreign keys).
    content_by_path: std.StringHashMapUnmanaged(u32) = .empty,
    playlist_contents_by_playlist: std.AutoHashMapUnmanaged(i64, []u32) = .empty,
    history_contents_by_history: std.AutoHashMapUnmanaged(i64, []u32) = .empty,
    my_tag_contents_by_my_tag: std.AutoHashMapUnmanaged(i64, []u32) = .empty,
    my_tag_contents_by_content: std.AutoHashMapUnmanaged(i64, []u32) = .empty,
    hot_cue_bank_cues_by_list: std.AutoHashMapUnmanaged(i64, []u32) = .empty,

    /// Reads every table of an open db (keyed or plaintext — the models
    /// do not differ); more than one `property` row is a `SchemaMismatch`.
    ///
    /// Allocations draw through a `Budget` whose limit is
    /// [decode_multiplier](#rekordlib.onelibrary.decode_multiplier)
    /// bytes per input byte; a decode past the limit
    /// fails with `LibraryTooLarge` instead of exhausting memory. A
    /// same-schema source generating rows from thin air — a VIEW over a
    /// recursive CTE with matching column aliases — is exactly what the
    /// cap catches. The budget counts the bytes the load asks for, so
    /// one file gets one verdict whatever allocator `alloc` is.
    pub fn load(alloc: std.mem.Allocator, db: Db) LoadError!Library {
        if (mode == .off) olDisabled();

        const db_size = try db.mainFileSize();
        const size: usize = std.math.cast(usize, db_size) orelse
            std.math.maxInt(usize);
        const budget_ptr = try alloc.create(budget.Budget);
        errdefer alloc.destroy(budget_ptr);
        const arena = try alloc.create(std.heap.ArenaAllocator);
        errdefer alloc.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        budget_ptr.* = .{
            .child = arena.allocator(),
            .limit = budget.proportionalLimit(size, decode_multiplier),
        };

        var lib = Library{ .arena = arena, .budget = budget_ptr };
        loadInto(budget_ptr.allocator(), db, &lib) catch |err| return switch (err) {
            error.OutOfMemory => if (budget_ptr.exceeded)
                error.LibraryTooLarge
            else
                error.OutOfMemory,
            else => err,
        };
        return lib;
    }

    /// Row lookup for any primary-key table — `lib.byId(ol.Artist, 3)`.
    /// Ids absent from the table, including the 0 = "no foreign key"
    /// convention, return null.
    pub fn byId(self: *const Library, comptime T: type, id: i64) ?*const T {
        inline for (id_tables) |t| {
            if (T == t.row) {
                const idx = @field(self, t.map.?).get(id) orelse return null;
                return &@field(self, t.rows)[idx];
            }
        }
        @compileError("Library has no by-id map for " ++ @typeName(T));
    }

    /// The join to the pdb side: `content.path` values are
    /// device-root-absolute (`/Contents/...`), the value shape of the pdb
    /// [Track](#rekordlib.pdb.Track) `file_path` — the two id spaces are otherwise
    /// independent.
    pub fn contentByPath(self: *const Library, path: []const u8) ?*const Content {
        const idx = self.content_by_path.get(path) orelse return null;
        return &self.contents[idx];
    }

    /// Frees the instance and every value parsed into it.
    pub fn deinit(lib: *Library) void {
        const child = lib.arena.child_allocator;
        lib.arena.deinit();
        child.destroy(lib.arena);
        child.destroy(lib.budget);
    }

    /// Model equality: same rows, field by field, in load order. Derived
    /// indexes are not compared — they are functions of the rows.
    pub fn eql(self: *const Library, other: *const Library) bool {
        inline for (tables) |t| {
            const mine = @field(self, t.rows);
            const theirs = @field(other, t.rows);
            if (mine.len != theirs.len) return false;
            for (mine, theirs) |*a, *b| {
                if (!rowEql(t.row, a, b)) return false;
            }
        }
        if (self.property == null or other.property == null)
            return self.property == null and other.property == null;
        return rowEql(Property, &self.property.?, &other.property.?);
    }
};

/// The table-reading half of [Library.load](#rekordlib.onelibrary.Library.load), extracted so the
/// budget's error mapping wraps every fallible step in one place. Every
/// field of `lib` except the arena and budget is set here.
fn loadInto(a: std.mem.Allocator, db: Db, lib: *Library) LoadError!void {
    inline for (tables) |t|
        try loadTable(t.row, t.table, a, lib.budget, db, &@field(lib, t.rows));

    var props: []const Property = &.{};
    try loadTable(Property, "property", a, lib.budget, db, &props);
    if (props.len > 1) return error.SchemaMismatch;
    lib.property = if (props.len == 1) props[0] else null;

    inline for (id_tables) |t|
        @field(lib, t.map.?) = try indexById(a, @field(lib, t.rows), t.id.?);

    try lib.content_by_path.ensureTotalCapacity(a, @intCast(lib.contents.len));
    for (lib.contents, 0..) |*row, i| {
        const path = row.path orelse continue;
        const gop = lib.content_by_path.getOrPutAssumeCapacity(path);
        if (!gop.found_existing) gop.value_ptr.* = @intCast(i);
    }

    lib.playlist_contents_by_playlist =
        try groupRows(a, lib.playlist_contents, "playlist_id", "sequenceNo");
    lib.history_contents_by_history =
        try groupRows(a, lib.history_contents, "history_id", "sequenceNo");
    lib.my_tag_contents_by_my_tag =
        try groupRows(a, lib.my_tag_contents, "myTag_id", null);
    lib.my_tag_contents_by_content =
        try groupRows(a, lib.my_tag_contents, "content_id", null);
    lib.hot_cue_bank_cues_by_list =
        try groupRows(a, lib.hot_cue_bank_cues, "hotCueBankList_id", "sequenceNo");
}

/// Loads one table's rows, validating the column layout (count then every
/// name, in order) against the row type's declaration before reading —
/// the schema-pinned analog of the pdb `constant_fields` asserts.
fn loadTable(
    comptime T: type,
    comptime table: []const u8,
    a: std.mem.Allocator,
    decode_budget: *budget.Budget,
    db: Db,
    out_rows: *[]const T,
) LoadError!void {
    const sql = "SELECT * FROM " ++ table ++ ";";
    var stmt = try db.prepare(sql);
    defer stmt.finalize();

    const fields = bin.fieldsOf(T);
    if (stmt.columnCount() != fields.len) return error.SchemaMismatch;
    inline for (fields, 0..) |f, i| {
        if (!std.mem.eql(u8, stmt.columnName(i), f.name)) return error.SchemaMismatch;
    }

    // A list grown by appending strands every buffer it outgrows in the
    // arena, behind the row strings allocated in between: several times
    // the rows themselves, all of it charged to the budget, which
    // refused honest libraries of a few hundred tracks over it. Knowing
    // the count first is worth walking the table's pages twice
    // (decrypting them twice under SQLCipher, where the page cache does
    // not hold them).
    var rows: std.ArrayListUnmanaged(T) = .empty;
    try rows.ensureTotalCapacityPrecise(a, try countRows(T, table, decode_budget, db));
    // A writer committing between the two statements can leave more rows
    // than were counted; those few grow the list the stranding way.
    while ((try stmt.step()) == .row) try rows.append(a, try decodeRow(T, a, stmt));
    out_rows.* = rows.items;
}

/// The row count of `table`, counted no further than one row past what
/// the budget still has room for: a source minting rows from thin air
/// stops there, and the reservation its count asks for is then refused,
/// instead of the count running as long as the source cares to produce.
fn countRows(
    comptime T: type,
    comptime table: []const u8,
    decode_budget: *const budget.Budget,
    db: Db,
) LoadError!usize {
    const fits = decode_budget.remaining() / @sizeOf(T);
    var stmt = try db.prepare("SELECT count(*) FROM (SELECT 1 FROM " ++ table ++ " LIMIT ?1);");
    defer stmt.finalize();
    try stmt.bindInt(1, std.math.cast(i64, fits +| 1) orelse std.math.maxInt(i64));
    if (try stmt.step() != .row) return error.Sqlite;
    return @intCast(stmt.readInt(0));
}

/// Decodes one row into `T` in two passes over the comptime field list:
/// integers through SQLite's numeric conversion, text first borrowed from
/// the statement (valid until the next step) and then copied into one
/// arena allocation holding all of the row's strings contiguously. The
/// per-row pool replaces one allocation per text cell. Nullable columns
/// read NULL as null.
fn decodeRow(comptime T: type, a: std.mem.Allocator, stmt: Stmt) LoadError!T {
    const fields = bin.fieldsOf(T);
    var row: T = undefined;
    var texts: [fields.len]?[]const u8 = undefined;
    var len: usize = 0;
    inline for (fields, 0..) |f, i| {
        switch (f.type) {
            i64 => @field(row, f.name) = stmt.readInt(i),
            ?i64 => @field(row, f.name) = if (stmt.isNull(i)) null else stmt.readInt(i),
            ?[]const u8 => {
                texts[i] = if (stmt.isNull(i)) null else stmt.readText(i);
                if (texts[i]) |t| len += t.len;
            },
            else => @compileError("unsupported OneLibrary column type: " ++ @typeName(f.type)),
        }
    }
    const buf = try a.alloc(u8, len);
    var off: usize = 0;
    inline for (fields, 0..) |f, i| {
        switch (f.type) {
            ?[]const u8 => {
                if (texts[i]) |t| {
                    @memcpy(buf[off..][0..t.len], t);
                    @field(row, f.name) = buf[off..][0..t.len];
                    off += t.len;
                } else {
                    @field(row, f.name) = null;
                }
            },
            else => {},
        }
    }
    return row;
}

/// Field-wise equality of one row pair
/// ([Library.eql](#rekordlib.onelibrary.Library.eql)'s inner loop).
fn rowEql(comptime T: type, a: *const T, b: *const T) bool {
    inline for (bin.fieldsOf(T)) |f| {
        if (!cellEql(f.type, @field(a, f.name), @field(b, f.name))) return false;
    }
    return true;
}

fn cellEql(comptime F: type, a: F, b: F) bool {
    return switch (F) {
        i64, ?i64 => a == b,
        ?[]const u8 => if (a) |x|
            (b != null and std.mem.eql(u8, x, b.?))
        else
            b == null,
        else => @compileError("unsupported OneLibrary column type: " ++ @typeName(F)),
    };
}

/// Builds one id → row-index map (see `id_tables`); SQLite's
/// PK constraint guarantees unique keys.
fn indexById(
    a: std.mem.Allocator,
    rows: anytype,
    comptime id_field: []const u8,
) LoadError!std.AutoHashMapUnmanaged(i64, u32) {
    var map: std.AutoHashMapUnmanaged(i64, u32) = .empty;
    try map.ensureTotalCapacity(a, @intCast(rows.len));
    for (rows, 0..) |row, i| map.putAssumeCapacity(@field(row, id_field), @intCast(i));
    return map;
}

/// Builds one junction grouping: key value → row indices, in row order;
/// `order_field`, when given, re-orders each group by that column
/// (`sequenceNo`) with NULLs last. Rows whose key is NULL are skipped.
fn groupRows(
    a: std.mem.Allocator,
    rows: anytype,
    comptime key_field: []const u8,
    comptime order_field: ?[]const u8,
) LoadError!std.AutoHashMapUnmanaged(i64, []u32) {
    var counts: std.AutoHashMapUnmanaged(i64, u32) = .empty;
    for (rows) |row| {
        const key = @field(row, key_field) orelse continue;
        const gop = try counts.getOrPut(a, key);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += 1;
    }
    var grouped: std.AutoHashMapUnmanaged(i64, []u32) = .empty;
    try grouped.ensureTotalCapacity(a, counts.count());
    var it = counts.iterator();
    while (it.next()) |entry| {
        // one exact allocation per key: a grown-and-copied list would
        // strand both its buffers in the arena
        const indices = try a.alloc(u32, entry.value_ptr.*);
        entry.value_ptr.* = 0; // the count becomes the write cursor
        grouped.putAssumeCapacity(entry.key_ptr.*, indices);
    }
    for (rows, 0..) |row, i| {
        const key = @field(row, key_field) orelse continue;
        const cursor = counts.getPtr(key).?;
        grouped.getPtr(key).?.*[cursor.*] = @intCast(i);
        cursor.* += 1;
    }
    if (order_field) |field| {
        var groups = grouped.valueIterator();
        while (groups.next()) |indices| orderIndices(rows, field, indices.*);
    }
    return grouped;
}

fn orderIndices(rows: anytype, comptime field: []const u8, indices: []u32) void {
    const Order = SeqOrder(@TypeOf(rows), field);
    std.sort.pdq(u32, indices, Order{ .rows = rows }, Order.lessThan);
}

/// Sort context ordering row indices by one nullable-i64 column, NULLs
/// last, ties by row order.
fn SeqOrder(comptime Rows: type, comptime field: []const u8) type {
    return struct {
        rows: Rows,

        fn lessThan(self: @This(), a: u32, b: u32) bool {
            const sa = @field(self.rows[a], field) orelse std.math.maxInt(i64);
            const sb = @field(self.rows[b], field) orelse std.math.maxInt(i64);
            return if (sa == sb) a < b else sa < sb;
        }
    };
}

// ---------------------------------------------------------------------------
// OneLibrary write layer
// ---------------------------------------------------------------------------

/// The corrected schema: every CREATE statement of the real with_anlz
/// `exportLibrary.db`, verbatim and in creation order: no FOREIGN KEY
/// and no NOT NULL anywhere; `content.djPlayCount` present;
/// `recommendedLike.createdDate` INTEGER; the real column spellings
/// (`artist_id_originalArtist`, `OutFileOffsetInBlock`, `isComplation`);
/// and the four indexes real files carry. rbox 0.1.5's migration drifts
/// on every one of these points. The stored `sqlite_master.sql` text of
/// a db this creates is byte-identical to the fixture's.
const schema_sql =
    \\CREATE TABLE content(content_id integer primary key, title varchar, titleForSearch varchar, subtitle varchar, bpmx100 integer, length integer, trackNo integer, discNo integer, artist_id_artist integer, artist_id_remixer integer, artist_id_originalArtist integer, artist_id_composer integer, artist_id_lyricist integer, album_id integer, genre_id integer, label_id integer, key_id integer, color_id integer, image_id integer, djComment varchar, rating integer, releaseYear integer, releaseDate varchar, dateCreated varchar, dateAdded varchar, path varchar, fileName varchar, fileSize integer, fileType integer, bitrate integer, bitDepth integer, samplingRate integer, isrc varchar, djPlayCount integer, isHotCueAutoLoadOn integer, isKuvoDeliverStatusOn integer, kuvoDeliveryComment varchar, masterDbId integer, masterContentId integer, analysisDataFilePath varchar, analysedBits integer, contentLink integer, hasModified integer, cueUpdateCount integer, analysisDataUpdateCount integer, informationUpdateCount integer);
    \\CREATE TABLE genre(genre_id integer primary key, name varchar);
    \\CREATE TABLE artist(artist_id integer primary key, name varchar, nameForSearch varchar);
    \\CREATE TABLE album(album_id integer primary key, name varchar, artist_id integer, image_id integer, isComplation integer, nameForSearch varchar);
    \\CREATE TABLE label(label_id integer primary key, name varchar);
    \\CREATE TABLE key(key_id integer primary key, name varchar);
    \\CREATE TABLE color(color_id integer primary key, name varchar);
    \\CREATE TABLE playlist(playlist_id integer primary key, sequenceNo integer, name varchar, image_id integer, attribute integer, playlist_id_parent integer);
    \\CREATE TABLE playlist_content(playlist_id integer, content_id integer, sequenceNo integer);
    \\CREATE TABLE hotCueBankList(hotCueBankList_id integer primary key, sequenceNo integer, name varchar, image_id integer, attribute integer, hotCueBankList_id_parent integer);
    \\CREATE TABLE hotCueBankList_cue(hotCueBankList_id integer, cue_id integer, sequenceNo integer);
    \\CREATE TABLE history(history_id integer primary key, sequenceNo integer, name varchar, attribute integer, history_id_parent integer);
    \\CREATE TABLE history_content(history_id integer, content_id integer, sequenceNo integer);
    \\CREATE TABLE image(image_id integer primary key, path varchar);
    \\CREATE TABLE cue(cue_id integer primary key, content_id integer, kind integer, colorTableIndex integer, cueComment varchar, isActiveLoop integer, beatLoopNumerator integer, beatLoopDenominator integer, inUsec integer, outUsec integer, in150FramePerSec integer, out150FramePerSec integer, inMpegFrameNumber integer, outMpegFrameNumber integer, inMpegAbs integer, outMpegAbs integer, inDecodingStartFramePosition integer, outDecodingStartFramePosition integer, inFileOffsetInBlock integer, OutFileOffsetInBlock integer, inNumberOfSampleInBlock integer, outNumberOfSampleInBlock integer);
    \\CREATE TABLE menuItem(menuItem_id integer primary key, kind integer, name varchar);
    \\CREATE TABLE category(category_id integer primary key, menuItem_id integer, sequenceNo integer, isVisible integer);
    \\CREATE TABLE sort(sort_id integer primary key, menuItem_id integer, sequenceNo integer, isVisible integer, isSelectedAsSubColumn integer);
    \\CREATE TABLE property(deviceName varchar, dbVersion varchar, numberOfContents integer, createdDate varchar, backGroundColorType integer, myTagMasterDBID integer);
    \\CREATE TABLE recommendedLike(content_id_1 integer, content_id_2 integer, rating integer, createdDate integer);
    \\CREATE TABLE myTag(myTag_id integer primary key, sequenceNo integer, name varchar, attribute integer, myTag_id_parent integer);
    \\CREATE TABLE myTag_content(myTag_id integer, content_id integer);
    \\CREATE INDEX index_playlist_content_playlist_id on playlist_content(playlist_id);
    \\CREATE INDEX index_myTag_content_myTag_id on myTag_content(myTag_id);
    \\CREATE INDEX index_myTag_content_content_id on myTag_content(content_id);
    \\CREATE INDEX index_hotCueBankList_cue_hotCueBankList_id on hotCueBankList_cue(hotCueBankList_id);
;

/// The eight fixed track colors a fresh export carries (rbox's migration
/// inserts the same rows): [color_specs](#rekordlib.util.color_specs) projected onto
/// [Color](#rekordlib.onelibrary.Color) rows.
const default_colors = proj: {
    var rows: [util.color_specs.len]Color = undefined;
    for (util.color_specs, 0..) |spec, i| rows[i] = .{ .color_id = spec.id, .name = spec.name };
    break :proj rows;
};

/// The 27 browse-column headers a fresh export carries:
/// [column_specs](#rekordlib.util.column_specs) projected onto
/// [MenuItem](#rekordlib.onelibrary.MenuItem) rows.
const default_menu_items = proj: {
    var rows: [util.column_specs.len]MenuItem = undefined;
    for (util.column_specs, 0..) |spec, i| rows[i] = .{
        .menuItem_id = spec.id,
        .kind = spec.kind,
        .name = spec.name,
    };
    break :proj rows;
};

/// The browse-category layout over `menuItem` a fresh export carries.
/// Row 23 — the `HOT CUE BANK` column — is seeded `(0, 0)` as in the real
/// file; rbox's migration inserts `(11, 1)` there (a drift, like its DDL).
const default_categories = [_]Category{
    .{ .category_id = 1, .menuItem_id = 1, .sequenceNo = 0, .isVisible = 0 },
    .{ .category_id = 2, .menuItem_id = 2, .sequenceNo = 1, .isVisible = 1 },
    .{ .category_id = 3, .menuItem_id = 3, .sequenceNo = 2, .isVisible = 1 },
    .{ .category_id = 4, .menuItem_id = 4, .sequenceNo = 3, .isVisible = 1 },
    .{ .category_id = 5, .menuItem_id = 17, .sequenceNo = 5, .isVisible = 1 },
    .{ .category_id = 6, .menuItem_id = 5, .sequenceNo = 0, .isVisible = 0 },
    .{ .category_id = 7, .menuItem_id = 6, .sequenceNo = 0, .isVisible = 0 },
    .{ .category_id = 8, .menuItem_id = 7, .sequenceNo = 0, .isVisible = 0 },
    .{ .category_id = 9, .menuItem_id = 8, .sequenceNo = 0, .isVisible = 0 },
    .{ .category_id = 10, .menuItem_id = 9, .sequenceNo = 0, .isVisible = 0 },
    .{ .category_id = 11, .menuItem_id = 10, .sequenceNo = 0, .isVisible = 0 },
    .{ .category_id = 12, .menuItem_id = 11, .sequenceNo = 4, .isVisible = 1 },
    .{ .category_id = 15, .menuItem_id = 13, .sequenceNo = 0, .isVisible = 0 },
    .{ .category_id = 17, .menuItem_id = 24, .sequenceNo = 9, .isVisible = 1 },
    .{ .category_id = 18, .menuItem_id = 20, .sequenceNo = 7, .isVisible = 1 },
    .{ .category_id = 19, .menuItem_id = 14, .sequenceNo = 0, .isVisible = 0 },
    .{ .category_id = 20, .menuItem_id = 15, .sequenceNo = 0, .isVisible = 0 },
    .{ .category_id = 21, .menuItem_id = 16, .sequenceNo = 0, .isVisible = 0 },
    .{ .category_id = 22, .menuItem_id = 19, .sequenceNo = 6, .isVisible = 1 },
    .{ .category_id = 23, .menuItem_id = 18, .sequenceNo = 0, .isVisible = 0 },
    .{ .category_id = 26, .menuItem_id = 27, .sequenceNo = 8, .isVisible = 1 },
    .{ .category_id = 27, .menuItem_id = 22, .sequenceNo = 10, .isVisible = 1 },
};

/// The track-list column layout over `menuItem` a fresh export carries;
/// ids 14 and 24/25 are absent in real files too.
const default_sorts = [_]Sort{
    .{ .sort_id = 0, .menuItem_id = 25, .sequenceNo = 1, .isVisible = 1, .isSelectedAsSubColumn = 0 },
    .{ .sort_id = 1, .menuItem_id = 26, .sequenceNo = 2, .isVisible = 1, .isSelectedAsSubColumn = 0 },
    .{ .sort_id = 2, .menuItem_id = 2, .sequenceNo = 3, .isVisible = 1, .isSelectedAsSubColumn = 0 },
    .{ .sort_id = 3, .menuItem_id = 3, .sequenceNo = 4, .isVisible = 1, .isSelectedAsSubColumn = 0 },
    .{ .sort_id = 4, .menuItem_id = 5, .sequenceNo = 5, .isVisible = 1, .isSelectedAsSubColumn = 0 },
    .{ .sort_id = 5, .menuItem_id = 6, .sequenceNo = 6, .isVisible = 1, .isSelectedAsSubColumn = 0 },
    .{ .sort_id = 6, .menuItem_id = 1, .sequenceNo = 0, .isVisible = 0, .isSelectedAsSubColumn = 0 },
    .{ .sort_id = 7, .menuItem_id = 21, .sequenceNo = 0, .isVisible = 0, .isSelectedAsSubColumn = 0 },
    .{ .sort_id = 8, .menuItem_id = 14, .sequenceNo = 0, .isVisible = 0, .isSelectedAsSubColumn = 0 },
    .{ .sort_id = 9, .menuItem_id = 8, .sequenceNo = 0, .isVisible = 0, .isSelectedAsSubColumn = 0 },
    .{ .sort_id = 10, .menuItem_id = 9, .sequenceNo = 0, .isVisible = 0, .isSelectedAsSubColumn = 0 },
    .{ .sort_id = 11, .menuItem_id = 10, .sequenceNo = 0, .isVisible = 0, .isSelectedAsSubColumn = 0 },
    .{ .sort_id = 12, .menuItem_id = 11, .sequenceNo = 7, .isVisible = 1, .isSelectedAsSubColumn = 0 },
    .{ .sort_id = 13, .menuItem_id = 15, .sequenceNo = 0, .isVisible = 0, .isSelectedAsSubColumn = 0 },
    .{ .sort_id = 15, .menuItem_id = 13, .sequenceNo = 0, .isVisible = 0, .isSelectedAsSubColumn = 0 },
    .{ .sort_id = 16, .menuItem_id = 23, .sequenceNo = 0, .isVisible = 0, .isSelectedAsSubColumn = 0 },
    .{ .sort_id = 17, .menuItem_id = 22, .sequenceNo = 0, .isVisible = 0, .isSelectedAsSubColumn = 0 },
};

/// One explicit transaction: `deinit` rolls back unless
/// `commit` ran, so
/// `var tx = try Tx.begin(db); errdefer tx.deinit();`
/// is the whole failure protocol of a multi-statement mutation.
const Tx = struct {
    db: Db,
    spent: bool = false,

    fn begin(db: Db) SqlError!Tx {
        try db.exec("BEGIN IMMEDIATE;");
        return .{ .db = db };
    }

    fn commit(tx: *Tx) SqlError!void {
        try tx.db.exec("COMMIT;");
        tx.spent = true;
    }

    /// A rollback failure is swallowed — there is nothing left to do
    /// but leave the connection to [Db.close](#rekordlib.onelibrary.Db.close).
    fn deinit(tx: *Tx) void {
        if (!tx.spent) {
            // The rollback clears what a failed step reported.
            tx.db.note();
            tx.db.exec("ROLLBACK;") catch {};
        }
        tx.spent = true;
    }
};

/// The `writable` subset of `tables`: the entity families the
/// device writer ([DeviceExport](#rekordlib.device_export.DeviceExport)) mirrors (dimensions, content
/// through [Writer.insertContent](#rekordlib.onelibrary.Writer.insertContent), playlists,
/// play-history sessions, my-tags). Cue and hot-cue-bank authoring is
/// absent on purpose — fresh exports carry no rows there and rbox offers
/// no inserts for them either.
const write_tables = filterTables(struct {
    fn isWritable(t: Table) bool {
        return t.writable;
    }
}.isWritable);

/// Options of [Writer.create](#rekordlib.onelibrary.Writer.create).
pub const CreateOptions = struct {
    /// Writes the db without the OL passphrase — the plaintext side of
    /// [Db.openPlaintext](#rekordlib.onelibrary.Db.openPlaintext) (fixtures and plain-SQLite
    /// consumers).
    plaintext: bool = false,
    /// Written to `property.createdDate` (`'YYYY-MM-DD'` in real
    /// exports). The library reads no clock; the caller supplies the date.
    created_date: []const u8,
    /// Written to `property.myTagMasterDBID` — derived from the master db
    /// in real exports; writers may leave 0 (rbox does).
    my_tag_master_dbid: i64 = 0,
    /// Receives SQLite's detail when the create, or a write that
    /// follows it, fails with `error.Sqlite`.
    diagnostic: ?*Diagnostic = null,
};

/// A OneLibrary db opened for writing: [create](#rekordlib.onelibrary.Writer.create) builds a fresh
/// export's db (schema, seeded defaults, the property singleton),
/// [open](#rekordlib.onelibrary.Writer.open) attaches to an existing one, and both write through
/// prepared SQL over the read-side row models — borrowed input is fine.
/// Appends are first-class: [updateAllContents](#rekordlib.onelibrary.Writer.updateAllContents)
/// rewrites whole `content` rows, and
/// [deleteContentCascadeAll](#rekordlib.onelibrary.Writer.deleteContentCascadeAll) removes a track
/// everywhere it appears. The schema carries no foreign keys, so no
/// method validates ids — tree and junction semantics belong to the
/// caller (the device writer, [DeviceExport](#rekordlib.device_export.DeviceExport)).
pub const Writer = struct {
    db: Db,

    /// Error of [create](#rekordlib.onelibrary.Writer.create): `LibraryAlreadyExists` — the exclusive
    /// claim refusing to build over an existing file.
    pub const CreateError = SqlError ||
        std.Io.File.OpenError ||
        error{LibraryAlreadyExists};

    /// Creates a fresh OneLibrary db at `path`: the real schema (see
    /// `schema_sql`), the four seeded tables' default rows, and the
    /// property singleton, all in one transaction — a failed create
    /// leaves no file behind. The db is keyed with the OL
    /// passphrase unless `plaintext` is set, and starts in WAL journal
    /// mode like exports Rekordbox writes.
    pub fn create(io: std.Io, path: [:0]const u8, options: CreateOptions) CreateError!Writer {
        const cwd = std.Io.Dir.cwd();
        // Claim the target exclusively: no window between an access
        // check and the create in which another writer could appear.
        if (cwd.createFile(io, path, .{ .exclusive = true })) |claim| {
            claim.close(io);
        } else |err| switch (err) {
            error.PathAlreadyExists => return error.LibraryAlreadyExists,
            else => return err,
        }

        const db = try Db.openFlags(
            io,
            path,
            path,
            c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE,
            !options.plaintext,
            options.diagnostic,
        );
        errdefer {
            db.close();
            cwd.deleteFile(io, path) catch {};
        }

        // journal_mode cannot change inside a transaction; everything
        // else lands or leaves as one unit.
        try db.exec("PRAGMA journal_mode = WAL;");
        var tx = try Tx.begin(db);
        errdefer tx.deinit();
        try db.exec(schema_sql);
        try insertRows(db, "color", &default_colors);
        try insertRows(db, "menuItem", &default_menu_items);
        try insertRows(db, "category", &default_categories);
        try insertRows(db, "sort", &default_sorts);

        try insertRow(db, "property", Property{
            .deviceName = "",
            .dbVersion = "10000",
            .numberOfContents = 0,
            .createdDate = options.created_date,
            .backGroundColorType = 0,
            .myTagMasterDBID = options.my_tag_master_dbid,
        });
        try tx.commit();

        return .{ .db = db };
    }

    /// Opens an existing OneLibrary db (keyed, read-write). A failure's
    /// detail — of the open, and of the writes that follow — lands in
    /// `diag` when one is given.
    pub fn open(io: std.Io, path: [:0]const u8, diag: ?*Diagnostic) SqlError!Writer {
        return .{ .db = try Db.openFlags(io, path, path, c.SQLITE_OPEN_READWRITE, true, diag) };
    }

    /// Folds the WAL back into the main file and truncates it, landing a
    /// complete db without closing the handle (the
    /// [DeviceExport.save](#rekordlib.device_export.DeviceExport.save) hook).
    pub fn checkpoint(self: Writer) SqlError!void {
        try self.db.exec("PRAGMA wal_checkpoint(TRUNCATE);");
    }

    /// Checkpoints and closes. The file keeps its WAL-mode header flag —
    /// exactly the shape of exports Rekordbox writes — and closing the
    /// last connection removes the sidecar files.
    pub fn close(self: Writer) SqlError!void {
        const folded = self.checkpoint();
        self.db.close();
        try folded;
    }

    /// Inserts one row of any `write_tables` family, primary key
    /// included: ids are the caller's to mint
    /// ([nextId](#rekordlib.onelibrary.Writer.nextId), or an ext tag's id when mirroring
    /// my-tags). A duplicate key fails with `error.Sqlite` and inserts
    /// nothing.
    pub fn insert(self: Writer, row: anytype) SqlError!void {
        const T = @TypeOf(row);
        if (T == Content)
            @compileError("insertContent maintains property.numberOfContents; use it for content rows");
        return insertRow(self.db, comptime tableOf(T), row);
    }

    /// Inserts many rows of one `write_tables` family atomically —
    /// the bulk path for mirroring a library-sized batch. `rows` is any
    /// slice, array, or tuple of like-typed rows (`&batch`,
    /// `&.{ row, row }`). A [Content](#rekordlib.onelibrary.Content) batch maintains
    /// `property.numberOfContents` once, like
    /// [insertContent](#rekordlib.onelibrary.Writer.insertContent); ids are the caller's to mint,
    /// and any failure — a duplicate key included — rolls the whole
    /// batch back.
    pub fn insertAll(self: Writer, rows: anytype) SqlError!void {
        if (rows.len == 0) return;
        const T = rowOf(@TypeOf(rows));
        var tx = try Tx.begin(self.db);
        errdefer tx.deinit();
        try insertRows(self.db, comptime tableOf(T), rows);
        if (T == Content) try maintainNumberOfContents(tx.db);
        try tx.commit();
    }

    /// Inserts one `content` row and keeps `property.numberOfContents`
    /// equal to the table count — both atomically, so a failure leaves
    /// the count consistent.
    pub fn insertContent(self: Writer, row: Content) SqlError!void {
        var tx = try Tx.begin(self.db);
        errdefer tx.deinit();
        try insertRow(self.db, "content", row);
        try maintainNumberOfContents(tx.db);
        try tx.commit();
    }

    /// Deletes the `content` row with `content_id` and maintains
    /// `property.numberOfContents`. Junction rows referencing the track
    /// are left in place — the schema carries no FK, and rbox's delete
    /// leaves them too.
    pub fn deleteContent(self: Writer, content_id: i64) SqlError!void {
        var tx = try Tx.begin(self.db);
        errdefer tx.deinit();
        var stmt = try self.db.prepare("DELETE FROM content WHERE content_id = ?1;");
        defer stmt.finalize();
        try stmt.bindInt(1, content_id);
        if ((try stmt.step()) != .done) return error.Sqlite;
        try maintainNumberOfContents(tx.db);
        try tx.commit();
    }

    /// Rewrites many `content` rows by primary key atomically: every
    /// column of each row is written, so the caller builds the complete
    /// new row — copy the current one, patch it, pass it here. Any
    /// failure rolls the whole batch back; a `content_id` no row carries
    /// updates nothing and is not an error.
    pub fn updateAllContents(self: Writer, rows: []const Content) SqlError!void {
        return self.updateAll(Content, rows);
    }

    /// [updateAllContents](#rekordlib.onelibrary.Writer.updateAllContents)
    /// for any keyed `write_tables`
    /// family — a renamed or moved playlist node, a renamed my-tag: every
    /// column of each row is rewritten by primary key, atomically.
    pub fn updateAll(self: Writer, comptime T: type, rows: []const T) SqlError!void {
        if (rows.len == 0) return;
        var tx = try Tx.begin(self.db);
        errdefer tx.deinit();
        var stmt = try self.db.prepare(comptime updateSql(tableOf(T), T));
        defer stmt.finalize();
        const pk = comptime pkOf(T);
        for (rows) |row| {
            inline for (bin.fieldsOf(T), 1..) |f, i|
                try bindCell(stmt, i, @field(row, f.name));
            // The WHERE key binds last: the primary key again.
            try bindCell(stmt, bin.fieldsOf(T).len + 1, @field(row, pk));
            if ((try stmt.step()) != .done) return error.Sqlite;
            try stmt.resetAndClear();
        }
        try tx.commit();
    }

    /// Removes many tree rows of `T` — [Playlist](#rekordlib.onelibrary.Playlist),
    /// [History](#rekordlib.onelibrary.History), or
    /// [MyTag](#rekordlib.onelibrary.MyTag) — with the junction rows
    /// naming them, all atomically. Only the listed ids go: the schema
    /// carries no FK, so a folder's or category's children are the
    /// caller's to list.
    pub fn deleteCascadeAll(self: Writer, comptime T: type, ids: []const i64) SqlError!void {
        if (ids.len == 0) return;
        const table = comptime tableOf(T);
        const pk = comptime pkOf(T);
        const junction = comptime junctionOf(T);
        var tx = try Tx.begin(self.db);
        errdefer tx.deinit();
        const sqls = [_][:0]const u8{
            "DELETE FROM " ++ junction ++ " WHERE " ++ pk ++ " = ?1;",
            "DELETE FROM " ++ table ++ " WHERE " ++ pk ++ " = ?1;",
        };
        inline for (sqls) |sql| {
            var stmt = try self.db.prepare(sql);
            defer stmt.finalize();
            for (ids) |id| {
                try stmt.bindInt(1, id);
                if ((try stmt.step()) != .done) return error.Sqlite;
                try stmt.resetAndClear();
            }
        }
        try tx.commit();
    }

    /// Replaces the whole membership of many playlists atomically: each
    /// item — a struct carrying `playlist_id` and a `content_ids` slice
    /// — loses its `playlist_content` rows and gains one per content id,
    /// numbered densely from 1 in slice order. The shape behind removing
    /// or reordering entries: the caller states the list it wants.
    pub fn replaceAllPlaylistContents(self: Writer, items: anytype) SqlError!void {
        if (items.len == 0) return;
        var tx = try Tx.begin(self.db);
        errdefer tx.deinit();
        var clear = try self.db.prepare("DELETE FROM playlist_content WHERE playlist_id = ?1;");
        defer clear.finalize();
        var add = try self.db.prepare(
            "INSERT INTO playlist_content (playlist_id, content_id, sequenceNo) VALUES (?1, ?2, ?3);",
        );
        defer add.finalize();
        for (items) |item| {
            try clear.bindInt(1, item.playlist_id);
            if ((try clear.step()) != .done) return error.Sqlite;
            try clear.resetAndClear();
            for (item.content_ids, 1..) |content_id, sequence_no| {
                try add.bindInt(1, item.playlist_id);
                try add.bindInt(2, content_id);
                try add.bindInt(3, @intCast(sequence_no));
                if ((try add.step()) != .done) return error.Sqlite;
                try add.resetAndClear();
            }
        }
        try tx.commit();
    }

    /// Removes many track-to-tag junctions atomically: every
    /// `myTag_content` row matching a pair's `myTag_id` and `content_id`
    /// goes, duplicates included. Pairs with a null id match nothing.
    pub fn removeAllFromMyTag(self: Writer, pairs: []const MyTagContent) SqlError!void {
        if (pairs.len == 0) return;
        var tx = try Tx.begin(self.db);
        errdefer tx.deinit();
        var stmt = try self.db.prepare(
            "DELETE FROM myTag_content WHERE myTag_id = ?1 AND content_id = ?2;",
        );
        defer stmt.finalize();
        for (pairs) |pair| {
            try stmt.bindInt(1, pair.myTag_id orelse continue);
            try stmt.bindInt(2, pair.content_id orelse continue);
            if ((try stmt.step()) != .done) return error.Sqlite;
            try stmt.resetAndClear();
        }
        try tx.commit();
    }

    /// Removes many tracks everywhere they appear, all atomically per
    /// batch: each `content_id` loses its `content` row plus its junction
    /// rows in `playlist_content`, `history_content`, and `myTag_content` (the schema carries
    /// no FK, so the deletes are spelled out), and
    /// `property.numberOfContents` follows the table count. Unlike
    /// [deleteContent](#rekordlib.onelibrary.Writer.deleteContent), which mirrors rbox's
    /// leave-the-junctions stance for single rows, this is the device
    /// writer's cascade ([DeviceExport](#rekordlib.device_export.DeviceExport)) for a removed
    /// track — its junctions name nothing once the content row is gone.
    pub fn deleteContentCascadeAll(self: Writer, content_ids: []const i64) SqlError!void {
        if (content_ids.len == 0) return;
        var tx = try Tx.begin(self.db);
        errdefer tx.deinit();
        const sqls = [_][:0]const u8{
            "DELETE FROM playlist_content WHERE content_id = ?1;",
            "DELETE FROM history_content WHERE content_id = ?1;",
            "DELETE FROM myTag_content WHERE content_id = ?1;",
            "DELETE FROM content WHERE content_id = ?1;",
        };
        inline for (sqls) |sql| {
            var stmt = try self.db.prepare(sql);
            defer stmt.finalize();
            for (content_ids) |content_id| {
                try stmt.bindInt(1, content_id);
                if ((try stmt.step()) != .done) return error.Sqlite;
                try stmt.resetAndClear();
            }
        }
        try maintainNumberOfContents(tx.db);
        try tx.commit();
    }

    /// `max(primary key) + 1` over `T`'s table — 1 when the table is
    /// empty, since id 0 is the null foreign key. Count-based, not
    /// monotonic: it reuses the id of a deleted last row, exactly like
    /// SQLite's own rowid assignment.
    pub fn nextId(self: Writer, comptime T: type) SqlError!i64 {
        const sql = comptime "SELECT COALESCE(MAX(" ++ pkOf(T) ++ "), 0) + 1 FROM " ++ tableOf(T) ++ ";";
        return self.db.scalarInt(sql);
    }

    /// The singleton property row's track count.
    pub fn numberOfContents(self: Writer) SqlError!i64 {
        return self.db.scalarInt("SELECT numberOfContents FROM property LIMIT 1;");
    }

    /// The append statements behind the playlist and history junction methods.
    const playlist_append_sql = junctionAppendSql("playlist_content", "playlist_id");
    const history_append_sql = junctionAppendSql("history_content", "history_id");

    /// Appends a track to a playlist, assigning the next dense 1-based
    /// `sequenceNo` under that playlist (real exports number entries from
    /// 1) and returning it. One atomic INSERT.
    pub fn addContentToPlaylist(self: Writer, playlist_id: i64, content_id: i64) SqlError!i64 {
        var stmt = try self.db.prepare(playlist_append_sql ++ " RETURNING sequenceNo;");
        defer stmt.finalize();
        try stmt.bindInt(1, playlist_id);
        try stmt.bindInt(2, content_id);
        if ((try stmt.step()) != .row) return error.Sqlite;
        const sequence_no = stmt.readInt(0);
        if ((try stmt.step()) != .done) return error.Sqlite;
        return sequence_no;
    }

    /// Appends many tracks to playlists atomically. `pairs` is a slice
    /// or array of structs carrying `playlist_id` and `content_id`
    /// fields (unlike [insertAll](#rekordlib.onelibrary.Writer.insertAll), a plain `for` iterates
    /// `pairs`, so a tuple literal is not an accepted shape); any
    /// failure rolls the whole batch back.
    pub fn addAllToPlaylist(self: Writer, pairs: anytype) SqlError!void {
        if (pairs.len == 0) return;
        var tx = try Tx.begin(self.db);
        errdefer tx.deinit();
        var stmt = try self.db.prepare(playlist_append_sql ++ ";");
        defer stmt.finalize();
        for (pairs) |pair| {
            try stmt.bindInt(1, pair.playlist_id);
            try stmt.bindInt(2, pair.content_id);
            if ((try stmt.step()) != .done) return error.Sqlite;
            try stmt.resetAndClear();
        }
        try tx.commit();
    }

    /// Appends a track to a play-history session, assigning and returning
    /// the next dense 1-based `sequenceNo`. One atomic INSERT.
    pub fn addContentToHistory(self: Writer, history_id: i64, content_id: i64) SqlError!i64 {
        var stmt = try self.db.prepare(history_append_sql ++ " RETURNING sequenceNo;");
        defer stmt.finalize();
        try stmt.bindInt(1, history_id);
        try stmt.bindInt(2, content_id);
        if ((try stmt.step()) != .row) return error.Sqlite;
        const sequence_no = stmt.readInt(0);
        if ((try stmt.step()) != .done) return error.Sqlite;
        return sequence_no;
    }

    /// The batch shape of [addContentToHistory](#rekordlib.onelibrary.Writer.addContentToHistory);
    /// `pairs` is a slice or array of structs with `history_id` and
    /// `content_id` fields. Any failure rolls the whole batch back.
    pub fn addAllToHistory(self: Writer, pairs: anytype) SqlError!void {
        if (pairs.len == 0) return;
        var tx = try Tx.begin(self.db);
        errdefer tx.deinit();
        var stmt = try self.db.prepare(history_append_sql ++ ";");
        defer stmt.finalize();
        for (pairs) |pair| {
            try stmt.bindInt(1, pair.history_id);
            try stmt.bindInt(2, pair.content_id);
            if ((try stmt.step()) != .done) return error.Sqlite;
            try stmt.resetAndClear();
        }
        try tx.commit();
    }
};

/// Count-derived `numberOfContents` maintenance, inside the caller's
/// transaction.
fn maintainNumberOfContents(db: Db) SqlError!void {
    try db.exec("UPDATE property SET numberOfContents = (SELECT COUNT(*) FROM content);");
}

/// A junction append whose `sequenceNo` derives inside the statement
/// (`max + 1` under the key, 1-based), so it continues past rows on disk.
fn junctionAppendSql(comptime table: []const u8, comptime key: []const u8) [:0]const u8 {
    comptime return "INSERT INTO " ++ table ++ " (" ++ key ++
        ", content_id, sequenceNo) VALUES (?1, ?2, " ++
        "(SELECT COALESCE(MAX(sequenceNo), 0) + 1 FROM " ++ table ++
        " WHERE " ++ key ++ " = ?1))";
}

/// The SQL table behind a writable row type.
fn tableOf(comptime T: type) []const u8 {
    inline for (write_tables) |t| {
        if (T == t.row) return t.table;
    }
    @compileError("Writer does not write " ++ @typeName(T));
}

/// The junction table whose rows name a tree row of `T` by `T`'s primary
/// key column.
fn junctionOf(comptime T: type) []const u8 {
    return switch (T) {
        Playlist => "playlist_content",
        History => "history_content",
        MyTag => "myTag_content",
        else => @compileError(@typeName(T) ++ " has no junction table"),
    };
}

/// The primary-key column of a row type — the first field, which every
/// keyed model declares first (schema order). Junction rows fail the
/// check: their first column is nullable.
fn pkOf(comptime T: type) []const u8 {
    const field = bin.fieldsOf(T)[0];
    if (field.type != i64)
        @compileError(@typeName(T) ++ " has no primary-key first column");
    return field.name;
}

/// One INSERT, built and bound from the row's comptime layout — the
/// write-side mirror of `decodeRow`: null fields bind NULL, empty
/// strings bind as themselves, and SQLite reads the text at the step
/// without copying it.
fn insertRow(db: Db, comptime table: []const u8, row: anytype) SqlError!void {
    var stmt = try db.prepare(comptime insertSql(table, @TypeOf(row)));
    defer stmt.finalize();
    try bindAndStep(stmt, row);
}

/// Many INSERTs of one table through one prepared statement — the path
/// behind [Writer.insertAll](#rekordlib.onelibrary.Writer.insertAll) and
/// [Writer.create](#rekordlib.onelibrary.Writer.create)'s seeding: prepare once, then bind, step, and
/// [resetAndClear](#rekordlib.onelibrary.Stmt.resetAndClear) per row instead of paying a
/// prepare/finalize pair per row.
fn insertRows(db: Db, comptime table: []const u8, rows: anytype) SqlError!void {
    const T = rowOf(@TypeOf(rows));
    var stmt = try db.prepare(comptime insertSql(table, T));
    defer stmt.finalize();
    if (comptime tupleArg(@TypeOf(rows))) {
        // an anonymous batch literal coerces to the array it denotes,
        // so one plain loop covers every accepted shape
        const arr: [rows.len]T = if (@typeInfo(@TypeOf(rows)) == .pointer) rows.* else rows;
        for (arr) |row| try stepRow(stmt, row);
    } else {
        for (rows) |row| try stepRow(stmt, row);
    }
}

fn stepRow(stmt: Stmt, row: anytype) SqlError!void {
    try bindAndStep(stmt, row);
    try stmt.resetAndClear();
}

/// The row type of an [insertAll](#rekordlib.onelibrary.Writer.insertAll) or
/// `insertRows` batch argument: a slice, an array or tuple, or a
/// pointer to either — the shapes a caller spells naturally (`&batch`,
/// `&.{ row, row }`). `std.meta.Elem` alone rejects tuple pointers, the
/// type of an anonymous literal argument.
fn rowOf(comptime rows: type) type {
    switch (@typeInfo(rows)) {
        .pointer => |p| switch (p.size) {
            .slice => return p.child,
            .one => switch (@typeInfo(p.child)) {
                .array => |a| return a.child,
                .@"struct" => |s| return tupleRow(s, rows),
                else => {},
            },
            else => {},
        },
        .array => |a| return a.child,
        .@"struct" => |s| return tupleRow(s, rows),
        else => {},
    }
    @compileError("expected a slice, array, or tuple of rows, found " ++ @typeName(rows));
}

/// The row type of a (non-empty) tuple argument.
fn tupleRow(comptime s: std.builtin.Type.Struct, comptime rows: type) type {
    if (!s.is_tuple or s.field_types.len == 0)
        @compileError("expected a slice, array, or tuple of rows, found " ++ @typeName(rows));
    return s.field_types[0];
}

/// True for a tuple argument or a pointer to one.
fn tupleArg(comptime rows: type) bool {
    return switch (@typeInfo(rows)) {
        .@"struct" => |s| s.is_tuple,
        .pointer => |p| p.size == .one and
            @typeInfo(p.child) == .@"struct" and @typeInfo(p.child).@"struct".is_tuple,
        else => false,
    };
}

fn bindAndStep(stmt: Stmt, row: anytype) SqlError!void {
    inline for (bin.fieldsOf(@TypeOf(row)), 1..) |f, i|
        try bindCell(stmt, i, @field(row, f.name));
    if ((try stmt.step()) != .done) return error.Sqlite;
}

fn insertSql(comptime table: []const u8, comptime T: type) [:0]const u8 {
    comptime {
        // content's 47 columns push the concatenation past the default quota
        @setEvalBranchQuota(100_000);
        var sql: []const u8 = "INSERT INTO " ++ table ++ " (";
        for (bin.fieldsOf(T), 0..) |f, i| {
            if (i > 0) sql = sql ++ ", ";
            sql = sql ++ f.name;
        }
        sql = sql ++ ") VALUES (";
        for (bin.fieldsOf(T), 0..) |_, i| {
            if (i > 0) sql = sql ++ ", ";
            sql = sql ++ std.fmt.comptimePrint("?{d}", .{i + 1});
        }
        return sql ++ ");";
    }
}

/// An `UPDATE ... SET` over every column, keyed by the first field — the
/// primary key, bound once more after the last column (see
/// [Writer.updateAllContents](#rekordlib.onelibrary.Writer.updateAllContents)).
fn updateSql(comptime table: []const u8, comptime T: type) [:0]const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        const fields = bin.fieldsOf(T);
        var sql: []const u8 = "UPDATE " ++ table ++ " SET ";
        for (fields, 0..) |f, i| {
            if (i > 0) sql = sql ++ ", ";
            sql = sql ++ f.name ++ " = " ++ std.fmt.comptimePrint("?{d}", .{i + 1});
        }
        return sql ++ " WHERE " ++ fields[0].name ++
            " = " ++ std.fmt.comptimePrint("?{d}", .{fields.len + 1}) ++ ";";
    }
}

fn bindCell(stmt: Stmt, i: usize, cell: anytype) SqlError!void {
    return switch (@TypeOf(cell)) {
        i64 => stmt.bindInt(i, cell),
        ?i64 => if (cell) |v| stmt.bindInt(i, v) else stmt.bindNull(i),
        ?[]const u8 => if (cell) |v| stmt.bindTextStatic(i, v) else stmt.bindNull(i),
        else => @compileError("unsupported OneLibrary column type: " ++ @typeName(@TypeOf(cell))),
    };
}

const testing = std.testing;

test {
    _ = @import("pbkdf2.zig");
}

test "cbc matches NIST SP 800-38A F.2.5 (AES-256-CBC)" {
    // pure std.crypto - runs in every build mode, no sqlcipher needed
    const key = hex("603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4");
    const iv = hex("000102030405060708090a0b0c0d0e0f");
    const pt = hex(
        "6bc1bee22e409f96e93d7e117393172a" ++
            "ae2d8a571e03ac9c9eb76fac45af8e51" ++
            "30c81c46a35ce411e5fbc1191a0a52ef" ++
            "f69f2445df4f9b17ad2b417be66c3710",
    );
    const ct = hex(
        "f58c4c04d6e5f1ba779eabfb5f7bfbd6" ++
            "9cfc4e967edb808d679f777bc6702c7d" ++
            "39f23369a9d9bacfa530e26304231461" ++
            "b2eb05e2c39be9fcda6c19078c6a9d1b",
    );

    var buf: [64]u8 = undefined;
    try cbc(true, key, iv, &buf, &pt);
    try testing.expectEqualSlices(u8, &ct, buf[0..pt.len]);
    try cbc(false, key, iv, &buf, &ct);
    try testing.expectEqualSlices(u8, &pt, buf[0..ct.len]);

    // the preconditions are real errors, not debug asserts
    try testing.expectError(error.BufferTooSmall, cbc(true, key, iv, buf[0..8], &pt));
    try testing.expectError(error.NotBlockAligned, cbc(true, key, iv, &buf, pt[0..20]));
}

fn hex(comptime s: []const u8) [s.len / 2]u8 {
    var out: [s.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, s) catch unreachable;
    return out;
}

test "a failed static text bind lands in the diagnostic" {
    if (mode == .off) return;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, ".zig-cache/tmp/{s}/a.db", .{&tmp.sub_path}, 0);

    var diag: Diagnostic = .{};
    var w = try Writer.create(io, path, .{ .plaintext = true, .created_date = "2026-11-29", .diagnostic = &diag });
    defer w.close() catch {};
    var stmt = try w.db.prepare("SELECT ?1;");
    defer stmt.finalize();
    try testing.expectError(error.Sqlite, stmt.bindTextStatic(2, "x"));
    try testing.expectEqualStrings("column index out of range", diag.message());
}
