//! pipeline is the continuous-build module: a WorkTree watches a directory and
//! publishes snapshots of its contents, and a Pipeline turns snapshot
//! generations into build jobs. PathSet is the query language a Pipeline
//! builds for.
pub const WorkTree = @import("worktree.zig").WorkTree;
pub const Handle = @import("worktree.zig").Handle;
pub const Snapshot = @import("worktree.zig").Snapshot;
pub const Pipeline = @import("pipeline.zig").Pipeline;
pub const TaskBuilder = @import("pipeline.zig").TaskBuilder;

test {
    _ = @import("worktree.zig");
    _ = @import("pipeline.zig");
}
