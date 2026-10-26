const std = @import("std");

/// Lazy wraps a resource whose setup should be delayed: a job starts setup on
/// a background task while it runs, and a caller that needs the payload blocks
/// in unwrap until setup finishes. A failed setup is recorded and reported to
/// every later unwrap rather than retried.
///
/// Every locking entry point takes the io to wait with; it must be the io the
/// lazy's callers and setup run under (the owning System's io). A lock whose
/// waits park in one io's futex domain and whose wakes signal another's loses
/// the wake.
pub fn Lazy(comptime T: type) type {
    return struct {
        userdata: *anyopaque,
        setup: *const SetupFn,
        payload: ?T = null,
        /// err records a failed setup: the payload will never materialize, so
        /// unwrap reports the error instead of running setup again.
        err: ?anyerror = null,
        /// closable records whether a taken payload can be produced again by
        /// setup. A ready payload (initReady) has no setup to re-run, so it
        /// must not be closed while its owner may still need it.
        closable: bool = true,
        mu: std.Io.RwLock = .init,

        pub const SetupFn = fn (user: *anyopaque, io: std.Io) anyerror!T;

        /// init builds a Lazy whose payload is produced by `setup(userdata)`
        /// on the first unwrap.
        pub fn init(userdata: *anyopaque, setup: *const SetupFn) @This() {
            return .{
                .userdata = userdata,
                .setup = setup,
            };
        }

        /// initReady builds a Lazy whose payload already exists.
        pub fn initReady(x: T) @This() {
            return .{
                .userdata = undefined,
                .setup = nullSetup,
                .payload = x,
                .closable = false,
            };
        }

        fn nullSetup(_: *anyopaque, _: std.Io) anyerror!T {
            return error.NullSetup;
        }

        /// unwrap returns the payload, running setup if it has not run yet.
        /// Blocking here is the point: setup runs on a background task, so the
        /// payload is usually ready before the caller needs it. `io` guards
        /// the payload lock and is the io setup's own operations run on: it
        /// must be the owning System's io (see the type docs).
        pub fn unwrap(self: *@This(), io: std.Io) !T {
            {
                try self.mu.lockShared(io);
                defer self.mu.unlockShared(io);
                if (self.payload) |payload| return payload;
                if (self.err) |err| return err;
            }
            try self.mu.lock(io);
            defer self.mu.unlock(io);
            if (self.payload) |payload| return payload;
            if (self.err) |err| return err;
            self.payload = self.setup(self.userdata, io) catch |err| {
                self.err = err;
                return err;
            };
            return self.payload.?;
        }

        /// hasRun reports whether setup has run to a result the lazy still
        /// holds: true while a payload (initReady, or a completed unwrap) or
        /// a recorded setup error is present. It is false before setup runs
        /// and again after take released the payload, so a cleanup path can
        /// tell whether there is a resource to release. Like unwrap, `io`
        /// must be the lazy's owning io (see the type docs).
        pub fn hasRun(self: *@This(), io: std.Io) bool {
            self.mu.lockSharedUncancelable(io);
            defer self.mu.unlockShared(io);
            return self.payload != null or self.err != null;
        }

        /// take removes and returns the payload so the caller can release it,
        /// leaving the Lazy to run setup again on the next unwrap. It returns
        /// null when nothing is set up (or setup failed). Like unwrap, `io`
        /// must be the lazy's owning io (see the type docs).
        pub fn take(self: *@This(), io: std.Io) ?T {
            self.mu.lockUncancelable(io);
            defer self.mu.unlock(io);
            const payload = self.payload;
            self.payload = null;
            return payload;
        }
    };
}
