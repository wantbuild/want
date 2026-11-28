const std = @import("std");

/// Timer is a device that can be used to block for a given amount of time.
pub const Timer = extern struct {
    /// woke_at_nanos is the last time the timer woke up.
    /// this is written by the environment
    /// it must be the first field so that a *Timer can be used directly
    /// as the addr to wait on.
    woke_at_nanos: u64,
    /// until_nanos is a time in the future.
    /// it is written by the guest to tell the environment how long to wait
    until_nanos: u64,

    pub fn initAt(x: *anyopaque) *Timer {
        return @ptrCast(@alignCast(x));
    }

    /// waitUntil blocks, through `io`, until the environment's clock reaches
    /// `x`. Sleeping is not a cancelation point, so it uses the uncancelable
    /// wait.
    pub fn waitUntil(self: *Timer, io: std.Io, x: u64) void {
        const now = self.woke_at_nanos;
        if (x <= now) return;
        self.until_nanos = x;
        // The environment advances `woke_at_nanos` when the deadline passes and
        // resumes the hart. The future is 64 bits while the futex interface is
        // 32; an `Io` that keeps 64-bit cursors reads the whole word.
        io.futexWaitUncancelable(u32, @ptrCast(&self.woke_at_nanos), @truncate(now));
    }

    pub fn wokeAtAddr(self: *Timer) *u64 {
        return self.woke_at_nanos;
    }
};
