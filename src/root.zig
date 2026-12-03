//! Read, write, and create Rekordbox device-export files.
//!
//! * `anlz`: ANLZ analysis files.
//! * `beatgrid`: Rekordbox's beat analysis, unit by unit.
//! * `bin`: binary reading and writing helpers.
//! * `device_export`: device-export layout and entry point.
//! * `onelibrary`: OneLibrary database files.
//! * `pdb`: `*.pdb` database files.
//! * `setting`: Rekordbox settings files.
//! * `util`: wire types shared across formats.

pub const anlz = @import("anlz.zig");
pub const beatgrid = @import("beatgrid.zig");
pub const bin = @import("bin.zig");
pub const device_export = @import("device_export.zig");
pub const onelibrary = @import("onelibrary.zig");
pub const pdb = @import("pdb.zig");
pub const setting = @import("setting.zig");
pub const util = @import("util.zig");

// Root-level re-exports for convenience
pub const DeviceExport = device_export.DeviceExport;
pub const Anlz = anlz.Anlz;

test {
    _ = anlz;
    _ = beatgrid;
    _ = @import("budget.zig");
    _ = device_export;
    // The vendored SQLCipher links against the provider hook it exports.
    _ = onelibrary;
    _ = @import("xor.zig");
}
