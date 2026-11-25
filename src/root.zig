//! Read, write, and create Rekordbox device-export files.
//!
//! * `anlz`: ANLZ analysis files.
//! * `bin`: binary reading and writing helpers.
//! * `budget`: memory caps for decodes.
//! * `device_export`: device-export layout and entry point.
//! * `onelibrary`: OneLibrary database files.
//! * `pdb`: `*.pdb` database files.
//! * `setting`: Rekordbox settings files.
//! * `util`: wire types shared across formats.
//! * `xor`: repeating-key XOR obfuscation.

pub const anlz = @import("anlz.zig");
pub const bin = @import("bin.zig");
pub const budget = @import("budget.zig");
pub const device_export = @import("device_export.zig");
pub const onelibrary = @import("onelibrary.zig");
pub const pdb = @import("pdb.zig");
pub const setting = @import("setting.zig");
pub const util = @import("util.zig");
pub const xor = @import("xor.zig");

// Root-level re-exports for convenience
pub const DeviceExport = device_export.DeviceExport;
pub const Anlz = anlz.Anlz;

test {
    _ = anlz;
    _ = device_export;
    // The vendored SQLCipher links against the provider hook it exports.
    _ = onelibrary;
}
