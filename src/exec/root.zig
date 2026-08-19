const std = @import("std");
const sys = @import("../sys/root.zig");
const myc = @import("mycelium");
const stores = @import("stores");

const Linux = @import("linux/linux.zig");
const Wasm = @import("wasm/wasm.zig");
const Mvm = @import("mvm/mvm.zig");
const Download = @import("download/download.zig");
const Spore = @import("spore/spore.zig");

const ExecutorKind = enum { linux, wasm, mvm, download, spore };

const sub_executors = .{
    .{ .kind = .linux, .Exec = Linux.Executor },
    .{ .kind = .wasm, .Exec = Wasm.Executor },
    .{ .kind = .mvm, .Exec = Mvm.Executor },
    .{ .kind = .download, .Exec = Download.Executor },
    .{ .kind = .spore, .Exec = Spore.Executor },
};

const OpRoute = struct { cid: stores.CID, kind: ExecutorKind };

const op_route_count = blk: {
    var n: usize = 0;
    for (sub_executors) |e| {
        n += e.Exec.op_names.len;
    }
    break :blk n;
};

fn buildOpRoutes() [op_route_count]OpRoute {
    @setEvalBranchQuota(2_000_000);
    var routes: [op_route_count]OpRoute = undefined;
    var i: usize = 0;
    for (sub_executors) |e| {
        for (e.Exec.op_names) |name| {
            routes[i] = .{ .cid = stores.hash(name), .kind = e.kind };
            i += 1;
        }
    }
    return routes;
}

const op_routes = buildOpRoutes();

pub const Executor = struct {
    linux: Linux.Executor = .{},
    wasm: Wasm.Executor = .{},
    mvm: Mvm.Executor = .{},
    download: Download.Executor = .{},
    spore: Spore.Executor = .{},

    pub fn init() Executor {
        return .{};
    }

    pub fn exec(self: *Executor, jc: *sys.JobCtx, task: sys.Task) !myc.AnyValue {
        const cid = task.op_name.ref.cid;
        for (op_routes) |r| {
            if (r.cid == cid) {
                return switch (r.kind) {
                    .linux => self.linux.exec(jc, task),
                    .wasm => self.wasm.exec(jc, task),
                    .mvm => self.mvm.exec(jc, task),
                    .download => self.download.exec(jc, task),
                    .spore => self.spore.exec(jc, task),
                };
            }
        }
        return error.UnknownOp;
    }
};

test {
    _ = @import("wasm/wasm.zig");
    _ = @import("linux/linux.zig");
    _ = @import("mvm/mvm.zig");
    _ = @import("download/download.zig");
    _ = @import("download/download_test.zig");
    _ = @import("spore/spore.zig");
}
