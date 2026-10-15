//! tui is the CLI's terminal renderer: while a build runs on stdout is a tty,
//! tui is the CLI's terminal renderer: while a build runs on stdout is a tty,
//! it paints a live tree of the jobs this invocation spawned (the build's
//! root want.build job, the plan/sub-build/target jobs beneath it, and every
//! descendant), with a fixed top bar showing the build's start time, an OK
//! counter, running/failed counts, and elapsed time. A job that finishes keeps
//! its own line (with a check followed by a triangle when it ran, a flag when
//! its result came from the task cache) but collapses its descendants; failed
//! jobs stay rendered with a red x, along with the branch that led to them.
//!
//! The module is deliberately free of raylib (and of the `ui` module) so the
//! static CLI can link it; it depends only on `sys`, `want`, and `exec`.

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
