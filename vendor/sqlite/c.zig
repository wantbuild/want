// The C bindings are a translate-c module named "c", built by build.zig from
// c/zig-sqlite.h. That header defines SQLITE_ENABLE_SESSION and
// SQLITE_ENABLE_PREUPDATE_HOOK before including sqlite3.h, so the session
// extension API is part of the import. Zig 0.17 removed @cImport; translate-c
// is the replacement.
pub const c = @import("c");

// versionGreaterThanOrEqualTo returns true if the SQLite version is >= to the major.minor.patch provided.
pub fn versionGreaterThanOrEqualTo(major: u8, minor: u8, patch: u8) bool {
    return c.SQLITE_VERSION_NUMBER >= @as(u32, major) * 1000000 + @as(u32, minor) * 1000 + @as(u32, patch);
}

comptime {
    if (!versionGreaterThanOrEqualTo(3, 21, 0)) {
        @compileError("must use SQLite >= 3.21.0");
    }
}
