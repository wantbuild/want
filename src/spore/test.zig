const std = @import("std");
const stores = @import("stores");
const myc = @import("mycelium");
const zmyc = @import("zigcelium");
const compiler = @import("compiler/compiler.zig");
const codegen = @import("compiler/codegen.zig");
const Package = @import("package.zig");
const spore = @import("root.zig");
const mvm = @import("mvm");
const spore_testdata = @import("spore_testdata");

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

/// PackageResults is the marshalled form of one package's test outcome group:
/// `(Product String (List (Product String TestOutcome)))` — the package path
/// and its per-test results. It is the element of the spore.run_all_tests op's
/// result.
pub const PackageResults = struct {
    package: myc.String,
    results: RunResult,
};

/// AllResults is the marshalled form of a run_all_tests result:
/// `(List (Product String (List (Product String TestOutcome))))`, one entry
/// per package that had tests.
pub const AllResults = myc.List(zmyc.typeOfMarshal(PackageResults));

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

/// runTests runs every test of `pkg` and marshals the result as a
/// `(List (Product String TestOutcome))`. Tests are the namespace symbols
/// prefixed with `test/`; each entry's Proc is validated against the
/// `testing.T -> Unit` shape (an empty-product in/out — the runner, not the
/// compiler, owns that check), and launched through `runner`. Every test is
/// launched before any is started or awaited, so the executor runs them
/// concurrently. A `test/` symbol whose Proc is not test-shaped is recorded as
/// a failure without running.
pub fn runTests(alloc: std.mem.Allocator, io: std.Io, ro: stores.RO, wo: stores.WO, pkg: Package, runner: Runner) !RunResult {
    const entries = try zmyc.unmarshal([]compiler.NSEntry, alloc, io, ro, pkg.ns);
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
/// `package`, whose failure payload is `err` (or a synthesized message when
/// null). It is used by run_all_tests to record a package whose tests could not
/// be built or run.
pub fn failRunResult(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, wo: stores.WO, package: []const u8, err: ?myc.AnyValue) !RunResult {
    _ = .{ alloc, ro };
    const name = try myc.String.init(io, wo, package);
    const outcome = if (err) |e| fail(e) else try failAny(io, wo, "package tests failed");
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
    return at.type2 == myc.Type2.AnyValue;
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

test "testdata scripts compile and run their lazy main" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // The corpus is embedded at build time (src/spore/testdata -> JSON), so
    // an edit to it re-runs this test instead of hitting a cached binary.
    // Each file is a one-file package whose entry is the unassigned
    // expression under the empty namespace key; that entry is a Lazy, which
    // the test forces. Every file here must compile and run clean, except
    // `err.sp`, the harness's self-check: it must compile but its forced Lazy
    // must fault. Programs that should fail otherwise stay in Zig.
    var json_src = spore.JSONSource.init(spore_testdata.json);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, spore_testdata.json, .{});
    defer parsed.deinit();
    const corpus = switch (parsed.value) {
        .object => |obj| obj,
        else => return error.NotJSONObject,
    };

    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(allocator);
    var corpus_it = corpus.iterator();
    while (corpus_it.next()) |entry| {
        if (!std.mem.endsWith(u8, entry.key_ptr.*, ".sp")) continue;
        try names.append(allocator, entry.key_ptr.*);
    }
    std.mem.sort([]const u8, names.items, {}, lessThanName);

    const Outcome = struct { err: ?anyerror = null };
    const outcomes = try allocator.alloc(Outcome, names.items.len);
    defer allocator.free(outcomes);
    @memset(outcomes, .{});

    const Job = struct {
        io: std.Io,
        source: spore.Source,
        corpus: std.json.ObjectMap,
        name: []const u8,
        out: *Outcome,

        fn run(job: *@This()) std.Io.Cancelable!void {
            job.runInner() catch |e| {
                job.out.err = e;
                return;
            };
        }

        fn runInner(job: *@This()) !void {
            const job_io = job.io;
            const alloc = std.testing.allocator;

            // Each file gets its own store and session so the builds run
            // independently and concurrently.
            var store = stores.Mem.init(alloc);
            defer store.deinit();

            const srcs = [_]spore.Source{job.source};
            var session = try spore.Session.init(alloc, &srcs, .{ .store = store.rw() });
            defer session.deinit();

            var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
            defer diags.deinit();
            const src = job.corpus.get(job.name).?.string;
            const pkg = session.build(job_io, job.name, &diags) catch |e| {
                reportDiags(job.name, src, &diags);
                return e;
            };
            if (diags.count() != 0) {
                reportDiags(job.name, src, &diags);
                return error.CompileFailed;
            }

            // If there is an entry under "", exercise it: a Lazy is forced; a
            // Proc whose input is the empty product is applied to Unit. A
            // constant entry, a Proc with a non-Unit input, or no entry at all
            // just has to compile cleanly.
            if (!try pkg.hasMain(job_io, alloc, store.ro())) return;
            const entry = try pkg.main(job_io, alloc, store.ro());
            switch (entry._type.type2.code) {
                .LAZY => {
                    const prog = try myc.load(myc.AnyProg, job_io, store.ro(), entry.ref.cast(myc.AnyProg));
                    const desc = try myc.load(myc.LazyType, job_io, store.ro(), entry._type.ref.cast(myc.LazyType));
                    const evaluated = mvm.doEvalAny(job_io, alloc, store.ro(), store.wo(), .{ .prog = prog, .out = desc.out });

                    // `err.sp` is the corpus's negative case: it must compile
                    // but its forced Lazy must fault. Every other file runs
                    // clean.
                    if (std.mem.eql(u8, job.name, "err.sp")) {
                        _ = evaluated catch return;
                        return error.ExpectedFailure;
                    }
                    _ = try evaluated;
                },
                .PROC => {
                    var ht = try myc.ManagedType.init(job_io, alloc, store.ro(), entry._type);
                    defer ht.deinit();
                    const pd = switch (ht.x) {
                        .proc => |p| p,
                        else => return,
                    };
                    // Only a Unit-input proc has an argument we can supply;
                    // anything else is compile-only here.
                    if (pd.in.type2.code != .PRODUCT or pd.in.type2.data != 0) return;
                    const unit_at = try zmyc.deriveAnyType(myc.Unit, job_io, store.wo());
                    const wrapper = try codegen.wrapAnyValue(store.ro(), job_io, store.wo(), alloc, entry, unit_at);
                    const proc = myc.Proc(myc.AnyValue, myc.AnyValue){ .prog = wrapper };
                    const unit = try myc.AnyValue.init(myc.Unit, job_io, store.wo(), myc.Unit{ .data = .{} });
                    _ = try mvm.doApply(myc.AnyValue, myc.AnyValue, job_io, alloc, store.ro(), store.wo(), proc, unit);
                },
                else => {},
            }
        }
    };

    const jobs = try allocator.alloc(Job, names.items.len);
    defer allocator.free(jobs);

    var group: std.Io.Group = .init;
    for (names.items, 0..) |name, i| {
        jobs[i] = .{
            .io = io,
            .source = json_src.source(),
            .corpus = corpus,
            .name = name,
            .out = &outcomes[i],
        };
        group.async(io, Job.run, .{&jobs[i]});
    }
    try group.await(io);

    var first_err: ?anyerror = null;
    for (names.items, 0..) |name, i| {
        if (outcomes[i].err) |e| {
            std.debug.print("testdata/{s} failed: {s}\n", .{ name, @errorName(e) });
            if (first_err == null) first_err = e;
        }
    }
    if (first_err) |e| return e;
}

fn lessThanName(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// reportDiags prints each diagnostic with the source line its span points
/// at, so a failing testdata file's location is visible in the test log.
/// Spans may be zero when the error was recorded without a node.
fn reportDiags(name: []const u8, src: []const u8, diags: *const spore.Diagnostics) void {
    for (diags.items.items) |d| {
        std.debug.print("testdata/{s}: {s} at `{s}`\n", .{ name, d.msg, sourceLine(src, d.beg) });
    }
}

/// sourceLine returns the text of the line containing byte offset `at`,
/// trimmed of surrounding horizontal whitespace.
fn sourceLine(src: []const u8, at: usize) []const u8 {
    const i = @min(at, src.len);
    const beg = if (std.mem.lastIndexOfScalar(u8, src[0..i], '\n')) |j| j + 1 else 0;
    const end = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
    return std.mem.trim(u8, src[beg..end], " \t\r");
}
