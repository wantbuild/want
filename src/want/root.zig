pub const wantfs = @import("wantfs");
const sys = @import("sys");
const myc = @import("mycelium");
const spore = @import("spore");
const zigcelium = @import("zigcelium");
const want_init = @embedFile("embedded/want-init.wasm");

const wasm = sys.exec.wasm;

// StdLib is the want standard library: a JSONSource whose keys are package
// paths relative to the top-level stdlib/ (e.g. "build/build.sp") and whose
// values are the package sources. It is exposed from the want module (not
// spore_stdlib) so `run` can hand it to a spore Builder alongside the
// worktree source and the spore stdlib.
pub const StdLib = spore.JSONSource.init(@import("stdlib").json);

pub const ModuleConfig = struct {
    deps: struct { prefix: []const u8, root: wantfs.Root },
};

/// Module is a thing to build all at once.
pub const Module = struct {
    /// src is the input to a build.
    src: wantfs.Root,
    cfg: ModuleConfig,
};

/// Target is a thing to be computed when building a Module
pub const Target = struct {
    dst: wantfs.PathSet,
    from: union(enum(u2)) {
        want: myc.Proc(spore.NS, myc.AnyValue),
        wants: myc.Proc(spore.NS, myc.Unit),
    },
};

/// Plan is the set of things that need to be built in order to completely
/// build a Module
pub const Plan = struct {
    derived: []const Target,

    /// query finds the first index of a Target that intersects with q.
    /// query can be called repeatedly, incrementing start_at = idx + 1
    /// start_at should be 0 initially to scan the whole list.
    pub fn query(p: Plan, q: wantfs.PathSet, start_at: u32) ?u32 {
        if (start_at >= p.derived.len) return null;
        for (p.derived, 0..) |target, idx| {
            if (target.dst.intersects(q)) return idx;
        }
        return null;
    }
};

pub const Output = struct {
    input: Module,
    plan: Plan,
    target_outputs: []const wantfs.Root,
};

/// build spawns the want-init wasm binary (built from src/want/init.zig)
/// through the host wasm executor, the same path production takes. It mirrors
/// the "want-init runs on the wasm executor" test in src/want/test.zig.
pub fn build(bsys: *sys.System) !void {
    const io = bsys.io;
    const wasm_bytes = want_init;

    const rw = bsys.fsstore.rw();
    const wo = rw.wo();

    var writer = wantfs.Writer.init(bsys.alloc, io, wo);
    defer writer.deinit();
    const root = try writer.flush();
    const root_val = try zigcelium.makeAnyValue(wantfs.Root, io, wo, root);

    const op_name = try zigcelium.marshal([]const u8, io, wo, "wasm.run");
    const exec_task = wasm.Task{
        .wasm_binary = wasm_bytes,
        .input = root_val,
    };
    const input = try exec_task.toAnyValue(io, wo);

    const task = sys.Task{
        .op_name = op_name,
        .input = input,
    };

    const spawned = try bsys.spawn(rw.ro(), task);
    const job = spawned[1];
    _ = try job.await();
}
