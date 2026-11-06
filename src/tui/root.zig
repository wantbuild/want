//! tui is the CLI's terminal renderer for a build running on a tty. The live
//! region is a status bar, then completed wantfile/submodule sections,
//! then running sections with one row per target and the active job tree
//! beneath each active target; running work is kept at the bottom. `▶` and
//! `⏭` are aggregate built/cached markers. The region is always erased when
//! the build ends, leaving emitted logs and failure summaries in scrollback.
//! See DESIGN.md for the full layout.
//!
//! The module is deliberately free of presentation/UI code so the static CLI
//! can link it; it depends only on `sys`, `want`, and `exec`.

pub const Reporter = @import("reporter.zig").Reporter;
pub const Finish = @import("reporter.zig").Finish;
pub const model = @import("model.zig");
pub const render = @import("render.zig");

test {
    // Force analysis (and therefore test collection) of every file in the
    // module: a bare `pub const x = @import(...)` does not pull in a file's
    // tests on its own.
    _ = @import("model.zig");
    _ = @import("render.zig");
    _ = @import("reporter.zig");
}
