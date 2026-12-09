const std = @import("std");
const pathset = @import("pathset.zig");
const myc = @import("mycelium");
const sys = @import("sys");
const exec = @import("exec");
const stores = @import("stores");
const myccanon = @import("myccanon");
const wantfs = @import("wantfs");
const zigcelium = @import("zigcelium");

pub const MODULE_CONFIG_PATH = "WANT";
pub const WANT_EXT = ".want";
pub const WANTS_EXT = ".wants";
pub const SPORE_EXT = ".sp";

/// Dep is one module dependency: the name it registers its source under (e.g.
/// "want" names the "want:" source) and the proc that produces the
/// dependency's filesystem when applied to a build context. On the wire it is
/// the plain product `(#Product String (#Proc build.Ctx build.FS))`, so a
/// WANT writes each dep as the tuple `{name, proc}`.
pub const Dep = struct {
    name: []const u8,
    build: DepWork,

    /// deinit frees memory allocated while parsing the config.
    pub fn deinit(self: Dep, alloc: std.mem.Allocator) void {
        alloc.free(self.name);
    }
};

/// Secret is one WANT `.secrets` grant: a pattern selecting the planning files
/// that may access a set of named secrets. The names are supplied on the
/// command line (`--secret NAME:PATH` or `--secrets NAME:PATH`) when the build
/// publishes; each matching file's build and sink contexts receive the granted
/// ports in grant order (see secretNamesFor). On the wire it is the plain
/// product `(#Product paths.Set (#List String))`.
pub const Secret = struct {
    /// paths selects the planning files the grant applies to, matched against
    /// each target's module-root-relative planning file path. `{.all = {}}`
    /// grants to the whole module.
    paths: pathset.PathSet,
    /// names are the secret names the matched files may access.
    names: []const []const u8,

    /// deinit frees memory allocated while parsing the grant.
    pub fn deinit(self: Secret, alloc: std.mem.Allocator) void {
        var paths = self.paths;
        paths.destroy(alloc);
        for (self.names) |name| alloc.free(name);
        alloc.free(self.names);
    }
};

/// Http is one WANT `.http` grant: a pattern selecting the planning files
/// that may access a set of named HTTP clients. It has exactly the shape of
/// Secret: the names are supplied on the command line (`--http NAME:PATH`,
/// where a PATH starting with `@` names a client spec in the config's http
/// directory) and resolve to host-granted `HTTPClient`s. On the wire it is
/// the plain product `(#Product paths.Set (#List String))`, so `Secret` and
/// `Http` are the same type and share `secretNamesFor`.
pub const Http = Secret;

/// ModuleConfig is the parsed form of a module's root WANT file. Path
/// filtering is configured separately by the root `.wantignore` file.
pub const ModuleConfig = struct {
    /// deps lists the module's dependencies, in declaration order. The planner
    /// resolves each dep's proc and registers the resulting filesystem as a
    /// spore source named "<name>:".
    deps: []const Dep,

    /// marshaller keeps Dep a plain Product on the wire (rather than an
    /// annotated Distinct Struct), matching the spore tuple `{name, proc}`
    /// users write in a WANT. Secret is excluded too: the WANT's optional
    /// `.secrets` export is compiled and read through this marshaller even
    /// though it is not a ModuleConfig field (see planner.parseConfig).
    pub const marshaller: zigcelium.Marshaller = .{
        .do_not_annotate = &.{ Dep, Secret },
        .marshalRefOpaque = wantfs.ref_opaque,
    };

    /// deinit frees memory allocated while parsing the config.
    pub fn deinit(self: *ModuleConfig, alloc: std.mem.Allocator) void {
        for (self.deps) |d| d.deinit(alloc);
        alloc.free(self.deps);
    }
};

/// GitInfo describes the Git revision a `build-git` build was sourced from.
/// It is carried in the build's metadata namespace under the key "git", so a
/// target's do proc can read it from `ctx.metadata`. It mirrors the spore
/// stdlib's build.GitInfo.
pub const GitInfo = struct {
    /// commit_id is the imported commit's object ID as a 256-bit integer: a
    /// sha1 ID occupies the low 160 bits (the zero-pad), matching the B256
    /// convention download.git_commit_tree uses.
    commit_id: u256,
    /// refs are the full names of the refs that point at the commit (e.g.
    /// "refs/heads/main"). Tags point at it too; they are listed separately.
    refs: [][]const u8,
    /// tags are the names of the tags that point at the commit (e.g. "v1.2.3").
    tags: [][]const u8,
    /// initial_ref is exactly the revision argument `build-git` was invoked
    /// with, after the default is applied: "HEAD" when no ref was given.
    initial_ref: []const u8,
};

/// gitMetadata builds the metadata namespace for a build sourced from a Git
/// revision: one "git" entry carrying `info`. A plain workspace build carries
/// an empty namespace instead (myccanon.makeNS with no entries).
pub fn gitMetadata(io: std.Io, wo: stores.WO, info: GitInfo) !myccanon.NS {
    var entries = [_]myccanon.NSEntry{.{
        .key = try myc.String.init(io, wo, "git"),
        .value = try exec.task_marshaller.makeAnyValue(GitInfo, io, wo, info),
    }};
    return myccanon.makeNS(io, wo, entries[0..]);
}

/// secretNamesFor returns the secret names granted to the planning file at
/// `path` (module-root-relative) by `secrets`, in grant order with
/// first-occurrence deduplication. The result is owned by `alloc`; its names
/// are borrowed from `secrets`.
pub fn secretNamesFor(secrets: []const Secret, alloc: std.mem.Allocator, path: []const u8) ![]const []const u8 {
    var names = std.array_list.Managed([]const u8).init(alloc);
    errdefer names.deinit();
    for (secrets) |s| {
        if (!s.paths.contains(path)) continue;
        for (s.names) |name| {
            var seen = false;
            for (names.items) |existing| {
                if (std.mem.eql(u8, existing, name)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) try names.append(name);
        }
    }
    return names.toOwnedSlice();
}

/// BuildCtx is the build context handed to a target's do proc: the build's
/// job port, the target's filtered input tree, the named secrets granted to
/// the target's planning file, and the build's metadata namespace. It mirrors
/// the spore stdlib's build.Ctx (`(#Struct {.jobs = JobCtx .input = FS
/// .secrets = (#List (#Port Unit Unit)) .metadata = ns.NS})`). By convention
/// the jobs port comes first, matching download.DownloadCtx. secrets is empty
/// unless the build is publishing and the planning file has grants (see
/// Build.makeTarget).
pub const BuildCtx = struct {
    jobs: exec.JobPort,
    input: wantfs.Segment,
    /// secrets is the list of named secret ports granted to the target's
    /// planning file, in WANT declaration order.
    secrets: []const myc.Port(void, void) = &.{},
    /// metadata is the build's metadata namespace: empty for a workspace
    /// build, or carrying a "git" GitInfo entry for `build-git`.
    metadata: myccanon.NS,
};

/// MycBuildCtx is BuildCtx mapped into its marshaled (mycelium) form: the
/// annotated Distinct the Proc type system and descriptors address. The Proc
/// in/out types must be mycelium value types, so Work uses this mapping even
/// though callers construct and consume the plain BuildCtx struct.
pub const MycBuildCtx = zigcelium.typeOfMarshal(BuildCtx);

/// MycFS is wantfs.Segment mapped into its marshaled (mycelium) form: the
/// opaque `Ref(Opaque)` the spore stdlib names build.FS.
pub const MycFS = exec.task_marshaller.typeOfMarshal(wantfs.Segment);

/// DepWork is a dependency's build proc: `(#Proc build.Ctx build.FS)`. Unlike
/// a target's Work (whose output is the permissive AnyValue), a dep's output
/// is the FS itself, since the planner reads it back as a wantfs.Segment.
pub const DepWork = myc.Proc(MycBuildCtx, MycFS);

/// Work is something to compute: the proc called to produce a target's
/// build (DESIGN Target.do: `Proc build.Ctx build.FS`). Its declared output
/// type is permissive (AnyValue), so a planning file's `\(ctx: build.Ctx)
/// build.FS` proc conforms; the real output descriptor rides in the value.
pub const Work = myc.Proc(MycBuildCtx, myc.AnyValue);

/// SinkCtx is the context handed to a unit wantfile's .sink proc: the build's
/// job port (so the sink can spawn child ops), the FS the target's do proc
/// produced (as `input`), an internet capability port, the HTTP client ports
/// granted to the unit file, the named secrets granted to the unit file, and
/// the build's metadata namespace. It mirrors the spore stdlib's build.SinkCtx
/// (`(#Struct {.jobs = JobCtx .input = FS .internet = (#Port Unit Unit) .http =
/// http.Clients .secrets = (#List (#Port Unit Unit)) .metadata = ns.NS})`). By
/// convention the jobs port comes first, matching build.Ctx and
/// download.DownloadCtx. http and secrets are empty unless the build grants
/// them.
pub const SinkCtx = struct {
    jobs: exec.JobPort,
    input: wantfs.Segment,
    internet: myc.Port(void, void),
    /// http is the list of HTTP client ports granted to the unit file: one
    /// per `--http` client, in grant order. Each is the typed `http.Client`
    /// from want:http.
    http: []const exec.HttpPort = &.{},
    /// secrets is the list of named secret ports granted to the unit file,
    /// in WANT declaration order.
    secrets: []const myc.Port(void, void) = &.{},
    /// metadata is the same namespace the target's BuildCtx carried.
    metadata: myccanon.NS,
};

/// MycSinkCtx is SinkCtx mapped into its marshaled (mycelium) form: the
/// annotated Distinct the Proc type system and descriptors address. SinkCtx
/// is capability-carrying, so SinkWork's in-type uses this mapping while the
/// host constructs and marshals the plain SinkCtx struct.
pub const MycSinkCtx = zigcelium.typeOfMarshal(SinkCtx);

/// SinkWork is a unit wantfile's sink proc: `(#Proc build.SinkCtx Unit)`. Its
/// output is Unit: a sink does its work through its context (jobs and the
/// internet capability) and returns nothing.
pub const SinkWork = myc.Proc(MycSinkCtx, myc.Unit);

/// Sink pairs a unit wantfile's .sink proc with the target whose do output it
/// consumes. The proc runs after the whole build is green (see Build.run),
/// applied to the do result as SinkCtx.input.
pub const Sink = struct {
    /// target indexes Plan.targets (after the plan's topological sort).
    target: u32,
    /// work is the .sink proc.
    work: SinkWork,
};

/// UnitFile is the shape a unit-wantfile (`.want`) compiles against: its
/// `.input`/`.do` exports name the fields (DESIGN unit-wantfile), plus an
/// optional `.sink` proc run after the target's do. The file's output path is
/// derived from its name (hello.txt.want produces hello.txt), so no output is
/// declared. Its input lists are pathset.PathSet wire values, whose spore
/// definition (stdlib/build/paths) is kept in case-order sync.
pub const UnitFile = struct {
    input: []const pathset.PathSet,
    do: Work,
    /// sink is the file's optional post-build side effect: absent when the
    /// file exports no `.sink`. An optional field is an optional export (see
    /// spore.packageAsStruct).
    sink: ?SinkWork,
};

/// MultiFile is the shape a multi-wantfile (`.wants`) compiles against: its
/// `.targets` export is the list of targets to build.
pub const MultiFile = struct {
    /// Item is the structure that users use to specify a Target in a MultiFile
    pub const Item = struct {
        /// input is relative to the Module root.
        input: []const pathset.PathSet,
        /// output is relative to directory containing the MultiFile.
        output: []const pathset.PathSet,
        /// do must return a wantfs.FS, which only has paths contained in output.
        /// if this returns an FS with a path not in output, it will fail the build.
        do: Work,
    };
    targets: []const Item,
};

/// Loc describes where a Target was defined.
pub const Loc = struct {
    /// path is the path within the module.
    path: []const u8,
    /// n is always 0 for unit files.
    n: u32,
};

/// Target is one parsed build target. unit marks a target from a unit-wantfile
/// (`.want`): its output is the single derived path (the filename minus .want)
/// and its entire result FS shifts into place beneath it — no output
/// filtering. A multi target (from `.targets`) filters its result through its
/// declared outputs instead. src is the planning file the target came from
/// (its provenance). input is the set of module-root-relative paths the
/// target's do proc depends on (after ./ normalization). output is the set of
/// PathSets the build may write to, interpreted in the frame of `root` — the
/// planning file's directory, which is also where the do proc's returned FS is
/// re-rooted.
pub const Target = struct {
    /// input is a list of paths this target reads from (relative to Module root)
    input: []const pathset.PathSet,
    /// output is a list of paths this target writes to (relative to Module root).
    /// These will be different than the outputs specified in the MultiFile, which
    /// will not yet have been prefixed with the module-relative path of the directory containing the MultiFile
    output: []const pathset.PathSet,
    defined_at: Loc,
    /// unit is 1 for a target from a unit-wantfile and 0 for a multi target.
    /// It is u1 (a 1-bit unsigned integer, Array[Bit, 1]) rather than bool:
    /// the flag is a bit string, not a lone Bit.
    unit: u1,
    work: Work,
    /// needs is the targets that this target depends on.
    needs: []u32,
    /// need_submodules is the submodules whose files this target reads: indexes
    /// into the plan's `submods`. The build waits for each of them before it
    /// assembles the target's input tree.
    need_submodules: []const u32 = &.{},
};

pub const MycTarget = zigcelium.typeOfMarshal(Target);

/// Plan is the parsed set of targets to build.
pub const Plan = struct {
    /// modcfg is the module config the plan was derived from: the parsed root
    /// WANT file.
    modcfg: ModuleConfig,
    /// secret_grants is the root WANT's optional `.secrets` export: which
    /// planning files may access which named secrets. Empty when the WANT
    /// exports no `.secrets`. It lives outside ModuleConfig because the WANT
    /// is sometimes a struct literal, whose body must name every declared
    /// field; keeping it a separate export leaves existing WANTs valid.
    secret_grants: []const Secret = &.{},
    /// http_grants is the root WANT's optional `.http` export: which planning
    /// files may access which named HTTP clients. Empty when the WANT exports
    /// no `.http`. Like secret_grants it lives outside ModuleConfig because
    /// the WANT is sometimes a struct literal, whose body must name every
    /// declared field.
    http_grants: []const Http = &.{},
    /// budget is the root WANT's optional `.budget` export: the total resource
    /// ceiling for this module's whole build, including everything its child
    /// jobs claim. It is a `build.Cost` (`sys.Cost`). It is null when the
    /// WANT exports no `.budget` (no module-level ceiling); when present every
    /// field is a literal ceiling, so a zero memory or cpu is a zero ceiling.
    /// Like secret_grants it lives outside ModuleConfig: the WANT is sometimes
    /// a struct literal, whose body must name every declared field, so a
    /// separate export leaves existing WANTs valid (see planner.parseConfig).
    budget: ?sys.Cost = null,
    targets: []const Target,
    /// sinks holds the unit wantfiles' .sink procs, one per unit target that
    /// exported one, in planning-file order. Each Sink's `target` indexes
    /// `targets` (rewritten by the planner's topological sort).
    sinks: []const Sink,
    /// submods names the module's direct submodules, relative to its root, in
    /// ascending path order (the order the module scan finds them in). A
    /// Target's need_submodules indexes this list.
    submods: []const []const u8,

    /// query finds the first index of a Target that intersects with q.
    /// query can be called repeatedly, incrementing start_at = idx + 1
    /// start_at should be 0 initially to scan the whole list.
    pub fn query(p: Plan, q: pathset.PathSet, start_at: u32) ?u32 {
        if (start_at >= p.targets.len) return null;
        for (p.targets, 0..) |target, idx| {
            for (target.input) |n| {
                if (n.intersects(q)) return idx;
            }
        }
        return null;
    }
};
