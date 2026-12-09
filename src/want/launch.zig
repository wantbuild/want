//! launch resolves a module's resource budget and starts its root want.build
//! job. The WANT's optional `.budget` export is compiled with spore and
//! clamped to the system's root budget, and the selected ceiling is handed to
//! the root job at spawn time. The job's resource set is then the budget its
//! whole subtree may draw, so the build op no longer has to claim the
//! difference itself.

const std = @import("std");
const sys = @import("sys");
const stores = @import("stores");
const spore = @import("spore");
const wantfs = @import("wantfs");
const myc = @import("mycelium");
const zigcelium = @import("zigcelium");
const myccanon = @import("myccanon");
const exec = @import("exec");

const models = @import("models.zig");
const planner = @import("planner.zig");
const pathset = @import("pathset.zig");

/// BudgetConfig is the only part of the root WANT launch reads: the optional
/// `.budget` export. The module is still compiled whole (every export and
/// import is type-checked), but launch assembles just this field. The
/// marshaller matches ModuleConfig's, so the `.budget` wire type launch reads
/// is exactly the one the planner reads when it parses the WANT.
const BudgetConfig = struct {
    budget: ?sys.Cost = null,

    pub const marshaller = models.ModuleConfig.marshaller;
};

/// launch starts the root `want.build` job for `rootfs`, scheduling it with
/// the ceiling the module's WANT asks for (its optional `.budget`) clamped,
/// dimension-wise, to the system's root budget (`system.budget`). A WANT
/// without a budget, or one launch cannot read or compile, runs under the
/// root budget alone; the build itself reports a broken WANT with the
/// planner's diagnostics. `query` selects the targets to build (empty selects
/// the whole plan), `publish` runs the plan's sinks, `secrets` are the named
/// secret ports a publish build may grant, `http` are the named HTTP clients
/// it may grant, and `metadata` is the build's metadata namespace.
pub fn launch(
    system: *sys.System,
    rootfs: wantfs.Segment,
    query: []const pathset.PathSet,
    publish: bool,
    secrets: []const exec.want_exec.NamedSecret,
    http: []const exec.want_exec.NamedHttp,
    metadata: myccanon.NS,
) !struct { sys.FQJobID, *sys.Job } {
    const io = system.io;
    const rw = system.store.rw();
    const budget = rootBudget(system, rootfs);
    const task = sys.Task{
        .op_name = try myccanon.SmallString.init(exec.want_exec.OP_BUILD),
        .input = try system.makeAnyValue(exec.want_exec.BuildTask, io, .{
            .srcfs = rootfs,
            .env = exec.want_exec.buildEnvID(io),
            .query = query,
            .publish = @intFromBool(publish),
            .secrets = if (publish) secrets else &.{},
            .http = if (publish) http else &.{},
            .metadata = metadata,
        }),
    };
    return try system.spawnWithBudget(rw.ro(), task, budget);
}

/// rootBudget returns the ceiling the root build job runs under: the module's
/// `.budget` clamped to `system.budget`, or `system.budget` when the WANT has
/// none. It is best-effort: a WANT that cannot be read or compiled yields the
/// root budget, and the build's own plan reports the failure.
fn rootBudget(system: *sys.System, rootfs: wantfs.Segment) sys.Cost {
    return moduleBudget(system, rootfs) catch |err| {
        std.log.debug("launch: cannot resolve the module budget: {s}", .{@errorName(err)});
        return system.budget;
    };
}

/// moduleBudget compiles the root WANT just far enough to read its optional
/// `.budget`, then clamps it to the root budget. The whole WANT is compiled
/// (against the WANT preamble and the compiled-in want stdlib), so a WANT that
/// imports packages or exports other fields still type-checks; only `.budget`
/// is assembled.
fn moduleBudget(system: *sys.System, rootfs: wantfs.Segment) !sys.Cost {
    const io = system.io;
    const rw = system.store.rw();
    const ro = rw.ro();

    // The compile, its imports, and the rendered stdlib are scratch: they only
    // have to outlive the Session and the unwrapped budget.
    var arena = std.heap.ArenaAllocator.init(system.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src = try wantfs.readFileAlloc(io, alloc, ro, rootfs, models.MODULE_CONFIG_PATH);

    // The compiled-in want stdlib backs both the WANT preamble's LATEST and
    // the bootstrap "want:" source, so the WANT can name it or import from it.
    const stdlib = try planner.wantStdLibRoot(alloc, io, rw.wo());
    const wf = try alloc.create(spore.WantFSSource);
    wf.* = spore.WantFSSource.init(ro, rootfs);
    const stdlib_wf = try alloc.create(spore.WantFSSource);
    stdlib_wf.* = spore.WantFSSource.init(ro, stdlib);
    const srcs = try alloc.alloc(spore.Source, 2);
    srcs[0] = wf.source();
    srcs[1] = stdlib_wf.source();
    srcs[1].prefix = "want:";
    const prelude = try wantPrelude(alloc, system, rw.wo(), stdlib);

    var session = try spore.Session.init(alloc, srcs, .{ .store = rw, .prelude = prelude });
    defer session.deinit();

    // A WANT assigns `.deps` and may assign `.secrets` and `.http`; those
    // exports must be declared for the body to compile, but launch assembles
    // only `.budget`, so they are extra expected entries rather than
    // BudgetConfig fields. Their wire types are derived under ModuleConfig's
    // marshaller, exactly as the planner derives them.
    const M = comptime zigcelium.marshallerOf(models.ModuleConfig);
    const extra = [_]spore.Expected.Entry{
        .{ .name = "deps", .ty = try zigcelium.deriveAnyType(M.typeOfMarshal([]const models.Dep), io, rw.wo()) },
        .{ .name = "secrets", .ty = try zigcelium.deriveAnyType(M.typeOfMarshal([]const models.Secret), io, rw.wo()) },
        .{ .name = "http", .ty = try zigcelium.deriveAnyType(M.typeOfMarshal([]const models.Http), io, rw.wo()) },
    };

    const pkg = try session.buildScriptExtra(BudgetConfig, null, io, alloc, src, &extra);
    const cfg = try spore.packageAsStruct(BudgetConfig, null, io, alloc, alloc, ro, pkg);
    const budget = cfg.budget orelse return system.budget;
    return system.budget.min(budget);
}

/// wantPrelude builds the WANT preamble (Ctx, FS, LATEST) a root WANT compiles
/// against, exactly as the Planner's bootstrap session does. `stdlib` is the
/// rendered want stdlib that LATEST names.
fn wantPrelude(alloc: std.mem.Allocator, system: *sys.System, wo: stores.WO, stdlib: wantfs.Segment) ![]spore.Binding {
    const io = system.io;
    const prelude = try alloc.alloc(spore.Binding, 3);
    prelude[0] = try anyTypeBinding(io, wo, "Ctx", models.MycBuildCtx);
    prelude[1] = try anyTypeBinding(io, wo, "FS", models.MycFS);
    prelude[2] = .{ .name = "LATEST", .value = try system.makeAnyValue(wantfs.Segment, io, stdlib) };
    return prelude;
}

/// anyTypeBinding builds one type-alias binding: an AnyValue whose dynamic
/// type is an AnyType, the shape the compiler unwraps for a type name in a
/// scope it did not compile.
fn anyTypeBinding(io: std.Io, wo: stores.WO, name: []const u8, comptime T: type) !spore.Binding {
    const at = try zigcelium.deriveAnyType(T, io, wo);
    return .{ .name = name, .value = try zigcelium.makeAnyValue(myc.AnyType, io, wo, at) };
}
