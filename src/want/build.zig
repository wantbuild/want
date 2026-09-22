const std = @import("std");
const sys = @import("sys");
const wantfs = @import("wantfs");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const spore = @import("spore");
const stores = @import("stores");
const pathset = @import("pathset.zig");

pub const MODULE_CONFIG_PATH = "WANT";
pub const WANT_EXT = ".want";
pub const WANTS_EXT = ".wants";

/// ModuleConfig is the parsed form of a module's root WANT file.
pub const ModuleConfig = struct {
    /// ignore is the set of path prefixes to skip. Each entry is a prefix
    /// pattern; the list as a whole is implicitly OR'd. The config layer
    /// carries a plain string list because pathset.PathSet itself cannot
    /// marshal through spore's evalScript: its NOT case is a self-pointer and
    /// its AND/OR cases are recursively typed, which zigcelium's comptime
    /// type mapping cannot express.
    ignore: []const []const u8,

    /// parse compiles `data` as a single-file spore script and evaluates its
    /// last expression into a ModuleConfig. The script's final table is
    /// name-keyed — e.g. `{ignore: ["zig-cache/"]}` — because ModuleConfig
    /// marshals as an annotated Distinct Struct. The result's blobs are
    /// synced into `dst`, so they outlive the private evaluation store. When
    /// `diags` is set, compile diagnostics are recorded into it
    /// (caller-owned) so an invalid config can be reported with the reason;
    /// parse returns error.CompileFailed in that case.
    pub fn parse(io: std.Io, alloc: std.mem.Allocator, dst: stores.WO, data: []const u8, diags: ?*spore.Diagnostics) !ModuleConfig {
        var builder = spore.Builder.init(alloc, &.{});
        defer builder.deinit();
        return builder.evalScriptD(ModuleConfig, diags, io, alloc, dst, data);
    }

    /// toPathSets converts the ignore list into one PathSet per entry, each a
    /// prefix spec (a PathSet holds a single spec; callers combine them as a
    /// list). An empty ignore list yields an empty slice. The result is owned
    /// by `alloc`; free each entry with PathSet.deinit and the slice with
    /// free.
    pub fn toPathSets(self: ModuleConfig, alloc: std.mem.Allocator) ![]pathset.PathSet {
        const sets = try alloc.alloc(pathset.PathSet, self.ignore.len);
        var done: usize = 0;
        errdefer {
            for (sets[0..done]) |*s| s.deinit(alloc);
            alloc.free(sets);
        }
        for (self.ignore, 0..) |p, i| {
            sets[i] = .{ .prefix = try alloc.dupe(u8, p) };
            done = i + 1;
        }
        return sets;
    }

    /// deinit frees memory allocated during parse.
    pub fn deinit(self: *ModuleConfig, alloc: std.mem.Allocator) void {
        for (self.ignore) |p| alloc.free(p);
        alloc.free(self.ignore);
    }
};

/// Module is a thing to build all at once.
pub const Module = struct {
    /// srcfs is the raw build input.
    srcfs: wantfs.Segment,
    /// cfgfs is a filtered version of the filesystem, which only contains the
    /// .want/.wants files relevant for planning.
    cfgfs: wantfs.Segment,
    /// modcfg is the ModuleConfig, parsed from the src.
    modcfg: ModuleConfig,

    /// load parses the module config (MODULE_CONFIG_PATH at the root of
    /// `seg`) and filters the tree down to the planning files. A missing WANT
    /// file is error.NotAModule; a WANT file which does not parse as a
    /// ModuleConfig is error.InvalidModuleConfig (with the compile
    /// diagnostics recorded into `diags` when it is set).
    pub fn load(io: std.Io, alloc: std.mem.Allocator, s: stores.RW, seg: wantfs.Segment, diags: ?*spore.Diagnostics) !Module {
        const file_data = wantfs.readFileAlloc(io, alloc, s.ro(), seg, MODULE_CONFIG_PATH) catch |err| switch (err) {
            error.FileNotFound, error.MissingInfoEntry => return error.NotAModule,
            else => return err,
        };
        defer alloc.free(file_data);

        var modcfg = ModuleConfig.parse(io, alloc, s.wo(), file_data, diags) catch |err| switch (err) {
            error.CompileFailed => return error.InvalidModuleConfig,
            else => return err,
        };
        errdefer modcfg.deinit(alloc);

        const cfgfs = try filterCfgFS(io, alloc, s, seg);
        return .{ .modcfg = modcfg, .srcfs = seg, .cfgfs = cfgfs };
    }

    /// cfgFSPred selects the entries which participate in planning: every
    /// .want/.wants file, including its extents (which share the file's path).
    fn cfgFSPred(ent: wantfs.Entry) bool {
        const path = ent.key.path;
        return std.mem.endsWith(u8, path, WANT_EXT) or std.mem.endsWith(u8, path, WANTS_EXT);
    }

    /// filterCfgFS builds a fresh wantfs tree in `s` containing only the
    /// .want/.wants planning files. Each selected entry is pushed into a
    /// Writer in iteration (key) order; the file itself (its info entry) is
    /// logged as it is found, and the finished Segment is summarized. Extent
    /// blobs are content-addressed and shared by reference, so nothing is
    /// re-read or re-posted.
    fn filterCfgFS(io: std.Io, alloc: std.mem.Allocator, s: stores.RW, seg: wantfs.Segment) !wantfs.Segment {
        var it = try wantfs.Iter.init(io, alloc, s.ro(), seg, .{});
        defer it.deinit();
        var w = wantfs.Writer.init(alloc, s.wo());
        defer w.deinit();

        var file_count: u32 = 0;
        while (try it.next(io)) |entry| {
            if (!cfgFSPred(entry)) continue;
            // The info entry is the file itself; extents share its path.
            if (entry.key.end_at == 0) {
                std.log.info("planning file: {s}", .{entry.key.path});
                file_count += 1;
            }
            try w.push(io, entry);
        }

        const cfgfs = try w.flush(io);
        std.log.info("planning tree: {d} file(s), {d} entries", .{ file_count, cfgfs.idx.item_count });
        return cfgfs;
    }
};

// Work is something to compute.
pub const Work = union(enum) {
    fs: myc.Proc(myccanon.NS, wantfs.MSegment),
};

/// Target is something we are trying to build.
pub const Target = struct {
    /// dst is the set of paths that the target effects.
    dst: pathset.PathSet,
    /// src should produce a layer rooted at the repo base.
    /// it should only contain paths in dst.
    src: Work,
};

/// Plan is the set of targets that need to be built
pub const Plan = struct {
    targets: []const Target,

    /// query finds the first index of a Target that intersects with q.
    /// query can be called repeatedly, incrementing start_at = idx + 1
    /// start_at should be 0 initially to scan the whole list.
    pub fn query(p: Plan, q: pathset.PathSet, start_at: u32) ?u32 {
        if (start_at >= p.targets.len) return null;
        for (p.targets, 0..) |target, idx| {
            if (target.dst.intersects(q)) return idx;
        }
        return null;
    }

    /// deinit frees the Plan's memory: every target's dst PathSet and the
    /// targets slice itself. (Targets' Work values own no allocations.)
    pub fn deinit(self: *Plan, alloc: std.mem.Allocator) void {
        for (self.targets) |*t| @constCast(&t.dst).destroy(alloc);
        alloc.free(self.targets);
    }
};

/// planFromWire converts the wire Plan returned by the want.plan op
/// (sys.exec.want_exec.Plan) into a Plan: each target's dst path becomes a
/// unit-spec PathSet and its Work is carried over as-is. The result is owned
/// by `alloc`; free it with Plan.deinit.
pub fn planFromWire(alloc: std.mem.Allocator, wire: sys.exec.want_exec.Plan) !Plan {
    const targets = try alloc.alloc(Target, wire.targets.len);
    var done: usize = 0;
    errdefer {
        for (targets[0..done]) |*t| t.dst.destroy(alloc);
        alloc.free(targets);
    }
    for (wire.targets, 0..) |wt, i| {
        targets[i] = .{
            .dst = if (wt.dst.len == 0) .empty else .{ .unit = try alloc.dupe(u8, wt.dst) },
            .src = switch (wt.src) {
                .fs => |p| .{ .fs = p },
            },
        };
        done = i + 1;
    }
    return .{ .targets = targets };
}

/// renderDiags renders compile diagnostics against the config source they
/// refer to, as `WANT:<line>:<col>: <msg>` lines. The result is owned by
/// `alloc`; an empty diagnostics set renders to an empty slice.
pub fn renderDiags(alloc: std.mem.Allocator, src: []const u8, diags: *const spore.Diagnostics) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    for (diags.items.items) |d| {
        if (buf.items.len > 0) try buf.append(alloc, '\n');
        const pos = lineCol(src, d.beg);
        const text = try std.fmt.allocPrint(alloc, "WANT:{d}:{d}: {s}", .{ pos.line, pos.col, d.msg });
        defer alloc.free(text);
        try buf.appendSlice(alloc, text);
    }
    return buf.toOwnedSlice(alloc);
}

/// lineCol converts a byte offset into a 1-based line/column pair.
fn lineCol(src: []const u8, offset: u32) struct { line: usize, col: usize } {
    var line: usize = 1;
    var col: usize = 1;
    for (src, 0..) |c, i| {
        if (i >= offset) break;
        if (c == '\n') {
            line += 1;
            col = 1;
        } else {
            col += 1;
        }
    }
    return .{ .line = line, .col = col };
}

/// plan validates the Module.
pub fn plan(jc: *sys.JobCtx, mod: Module) !Plan {
    _ = jc;
    _ = mod;
    return error.NotImplemented;
}
