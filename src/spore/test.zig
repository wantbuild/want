const std = @import("std");
const stores = @import("stores");
const myc = @import("mycelium");
const zmyc = @import("zigcelium");
const compiler = @import("compiler/compiler.zig");
const spore = @import("root.zig");

const Module = spore.Module;

/// TestOutcomeT is the marshalled form of the spore `testing.TestOutcome` type:
/// a `(Sum {pass: Unit, fail: AnyValue})`. A passing test is case 0 with a
/// Unit payload; a failing test is case 1 with the fault/error value as an
/// AnyValue payload (e.g. the AnyValue a `#panic` names).
pub const TestOutcomeT = myc.Sum(&.{ myc.Unit, myc.AnyValue });

/// TestEntry is the marshalled form of `(Product String TestOutcome)`: one
/// test's prefixed name and its outcome.
pub const TestEntry = struct {
    name: myc.String,
    outcome: TestOutcomeT,
};

/// RunResult is the marshalled form of `(List (Product String TestOutcome))`,
/// the value the spore.run_tests op returns.
pub const RunResult = myc.List(zmyc.typeOfMarshal(TestEntry));

/// ModuleResults is the marshalled form of one module's test outcome group:
/// `(Product String (List (Product String TestOutcome)))` — the module path
/// and its per-test results. It is the element of the spore.run_all_tests op's
/// result.
pub const ModuleResults = struct {
    module: myc.String,
    results: RunResult,
};

/// AllResults is the marshalled form of a run_all_tests result:
/// `(List (Product String (List (Product String TestOutcome))))`, one entry
/// per module that had tests.
pub const AllResults = myc.List(zmyc.typeOfMarshal(ModuleResults));

/// Spawned is an opaque handle to an in-flight test execution (e.g. a child
/// job), owned by the spawning layer.
pub const Spawned = *anyopaque;

/// WaitResult is the outcome of a single spawned test execution. Null `err`
/// means the test passed (its Proc returned normally); a non-null `err` is the
/// failure payload: for a `#panic` fault it is the faulting value wrapped in an
/// AnyValue, for other errors the marshalled application failure.
pub const WaitResult = struct {
    err: ?myc.AnyValue,
};

/// Runner launches, starts, and collects a single test-proc execution. The
/// concrete implementation (e.g. a sys child job in the exec layer) is
/// supplied by the caller; the orchestration in runTests is independent of it,
/// so the test running logic lives here in spore rather than in the executor.
///
/// All handles are created with `spawn` before any is started with `start`,
/// since the spawning layer may hold child pointers that are invalidated as
/// further children are spawned; only once the set is complete are the
/// pointers stable.
pub const Runner = struct {
    data: *anyopaque,
    spawn: *const fn (data: *anyopaque, alloc: std.mem.Allocator, io: std.Io, proc: myc.AnyValue) anyerror!Spawned,
    start: *const fn (data: *anyopaque, spawned: Spawned) anyerror!void,
    wait: *const fn (data: *anyopaque, io: std.Io, spawned: Spawned) anyerror!WaitResult,

    pub fn launch(self: *const Runner, alloc: std.mem.Allocator, io: std.Io, proc: myc.AnyValue) !Spawned {
        return self.spawn(self.data, alloc, io, proc);
    }

    pub fn begin(self: *const Runner, spawned: Spawned) !void {
        return self.start(self.data, spawned);
    }

    pub fn collect(self: *const Runner, io: std.Io, spawned: Spawned) !WaitResult {
        return self.wait(self.data, io, spawned);
    }
};

/// runTests runs every test of `mod` and marshals the result as a
/// `(List (Product String TestOutcome))`. Tests are the namespace symbols
/// prefixed with `test/`; each entry's Proc is validated against the
/// `testing.T -> Unit` shape (an empty-product in/out — the runner, not the
/// compiler, owns that check), and launched through `runner`. Every test is
/// launched before any is started or awaited, so the executor runs them
/// concurrently. A `test/` symbol whose Proc is not test-shaped is recorded as
/// a failure without running.
pub fn runTests(alloc: std.mem.Allocator, io: std.Io, ro: stores.RO, wo: stores.WO, mod: Module, runner: Runner) !RunResult {
    const entries = try zmyc.unmarshal([]compiler.NSEntry, alloc, io, ro, mod.ns);
    defer alloc.free(entries);

    const out = try alloc.alloc(TestEntry, entries.len);
    defer alloc.free(out);

    // A spawned handle per test; null when the test failed to launch and must
    // not be awaited.
    const handles = try alloc.alloc(?Spawned, entries.len);
    defer alloc.free(handles);
    @memset(handles, null);

    var count: usize = 0;
    for (entries) |e| {
        const nm = zmyc.unmarshal([]const u8, alloc, io, ro, e.key) catch continue;
        if (!std.mem.startsWith(u8, nm, "test/")) {
            alloc.free(nm);
            continue;
        }
        // The namespace is sorted by key, so tests run in name order.
        const name = try myc.String.init(io, wo, nm);
        alloc.free(nm);
        if (!isProcTest(alloc, io, ro, e.value)) {
            out[count] = .{ .name = name, .outcome = try failAny(io, wo, "test/ symbol is not a Proc[testing.T, Unit]") };
            count += 1;
            continue;
        }
        handles[count] = try runner.launch(alloc, io, e.value);
        out[count] = .{ .name = name, .outcome = pass() };
        count += 1;
    }

    // All handles are created; only now can they begin, since the spawning
    // layer's child pointers are only stable once no more children are spawned.
    for (handles[0..count]) |h| {
        if (h) |hh| try runner.begin(hh);
    }

    for (0..count) |i| {
        const h = handles[i] orelse continue;
        const wr = try runner.collect(io, h);
        out[i].outcome = if (wr.err) |e| fail(e) else pass();
    }

    return zmyc.marshal([]TestEntry, io, wo, out[0..count]);
}

/// unmarshalResult reads a RunResult (a marshalled `(List (Product String
/// TestOutcome))` carried in an AnyValue) back into its entry slice.
pub fn unmarshalResult(alloc: std.mem.Allocator, io: std.Io, ro: stores.RO, at: myc.AnyValue) ![]TestEntry {
    return zmyc.unwrapAnyValue([]TestEntry, io, alloc, ro, at);
}

/// failRunResult marshals a RunResult containing a single failing entry named
/// `module`, whose failure payload is `err` (or a synthesized message when
/// null). It is used by run_all_tests to record a module whose tests could not
/// be built or run.
pub fn failRunResult(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, wo: stores.WO, module: []const u8, err: ?myc.AnyValue) !RunResult {
    _ = .{ alloc, ro };
    const name = try myc.String.init(io, wo, module);
    const outcome = if (err) |e| fail(e) else try failAny(io, wo, "module tests failed");
    var entries = [_]TestEntry{.{ .name = name, .outcome = outcome }};
    return zmyc.marshal([]TestEntry, io, wo, entries[0..]);
}

/// isProcTest reports whether `proc` is a Proc whose input is the empty
/// product (the current `testing.T` shape) and whose output is Unit-like: the
/// empty product, or AnyValue (the compiler lowers a `Unit` return
/// annotation to an AnyValue output).
fn isProcTest(alloc: std.mem.Allocator, io: std.Io, ro: stores.RO, proc: myc.AnyValue) bool {
    if (proc._type.type2.code != .PROC) return false;
    var ht = myc.ManagedType.init(io, alloc, ro, proc._type) catch return false;
    defer ht.deinit();
    const pd = switch (ht.x) {
        .proc => |p| p,
        else => return false,
    };
    return isEmptyProduct(io, alloc, ro, pd.in) and isUnitLike(io, alloc, ro, pd.out);
}

fn isEmptyProduct(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, at: myc.AnyType) bool {
    var ht = myc.ManagedType.init(io, alloc, ro, at) catch return false;
    defer ht.deinit();
    return switch (ht.x) {
        .product => |fs| fs.len == 0,
        else => false,
    };
}

/// isUnitLike accepts the shapes a `(test "…" \… Unit {…})` body declares: an
/// explicit empty product, or the AnyValue the compiler emits for a `Unit`
/// return annotation.
fn isUnitLike(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, at: myc.AnyType) bool {
    if (isEmptyProduct(io, alloc, ro, at)) return true;
    return at.type2.code == .ANY_VALUE;
}

fn pass() TestOutcomeT {
    return TestOutcomeT.init(myc.Unit, 0, myc.Unit{ .data = .{} });
}

fn fail(e: myc.AnyValue) TestOutcomeT {
    return TestOutcomeT.init(myc.AnyValue, 1, e);
}

fn failAny(io: std.Io, wo: stores.WO, msg: []const u8) !TestOutcomeT {
    const s = try myc.String.init(io, wo, msg);
    const av = try zmyc.makeAnyValue(myc.String, io, wo, s);
    return TestOutcomeT.init(myc.AnyValue, 1, av);
}
