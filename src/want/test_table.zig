//! test_table runs a data table of independent test cases concurrently.
//!
//! A table is a slice of rows; each row carries its own `name` (reported when
//! the row fails) and the data its runner needs:
//!
//!     const Case = struct { name: []const u8, … };
//!     const cases = [_]Case{ … };
//!     fn runCase(io: std.Io, alloc: std.mem.Allocator, c: Case) anyerror!void { … }
//!     test "…" { try test_table.run(sys.testIo(), std.testing.allocator, &cases, runCase, 4); }
//!
//! Rows run through `io` in batches of at most `max_in_flight`, so a heavy
//! row that owns a whole System cannot multiply memory use without bound;
//! waiting between batches keeps the peak proportional to the batch size.
//! Failures are collected by row name after every row in a batch has
//! finished, so one bad row neither cancels the others nor hides which one
//! failed.
//!
//! Pass sys.testIo(), not std.testing.io, whenever a row touches a System:
//! the test thread is the zio runtime's main executor, so a Threaded row
//! waiting on a job while the main executor waits on Threaded work deadlocks.

const std = @import("std");

pub fn run(
    io: std.Io,
    alloc: std.mem.Allocator,
    rows: anytype,
    comptime runRow: anytype,
    max_in_flight: usize,
) anyerror!void {
    const Row = @TypeOf(rows[0]);
    const batch_size = @max(1, max_in_flight);
    const futures = try alloc.alloc(std.Io.Future(anyerror!void), @min(batch_size, rows.len));
    defer alloc.free(futures);

    var failed: std.ArrayList([]const u8) = .empty;
    defer failed.deinit(alloc);
    var any_failed = false;

    var start: usize = 0;
    while (start < rows.len) {
        const end = @min(start + batch_size, rows.len);
        const batch = rows[start..end];
        for (batch, futures[0..batch.len]) |row, *future| {
            future.* = std.Io.async(io, Task(Row, runRow).start, .{ io, alloc, row });
        }
        for (batch, futures[0..batch.len]) |row, *future| {
            future.await(io) catch {
                any_failed = true;
                failed.append(alloc, row.name) catch {};
            };
        }
        start = end;
    }

    if (any_failed) {
        for (failed.items) |name| std.debug.print("case failed: {s}\n", .{name});
        std.debug.print("{d} case(s) failed\n", .{failed.items.len});
        return error.TestUnexpectedResult;
    }
}

/// Task gives `std.Io.async` a function declaration to start: the runner is a
/// comptime parameter, not a runtime value.
fn Task(comptime Row: type, comptime runRow: anytype) type {
    return struct {
        fn start(io: std.Io, alloc: std.mem.Allocator, row: Row) anyerror!void {
            return runRow(io, alloc, row);
        }
    };
}
