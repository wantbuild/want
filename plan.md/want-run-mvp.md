# `want run` MVP

Goal: `want run build/bash.sp` spawns the spore program `build/bash.sp` from the
command line. That is the MVP — `want run` works as expected.

## Current state

`want` already has working pieces:

- **Executors** (`src/exec/`): `linux.cspawn` (containers), `download.oci_image`
  (Docker pulls), `mvm.apply` (runs mycelium programs), `spore.compile`/`spore.run`.
- **Spore compiler** (`src/spore/compiler.zig`): `def`/`defn`/`import`/`main`,
  macros, `let`/`match`/`cond`/`concat`/`unite`/`xor`, and function application.
- **mvm VM** (`src/mvm/vm.zig`): a pure interpreter over the mycelium ISA.
- **CLI** (`src/cmd/main.zig`): `build`, `ui`, `exec`, `sp build`/`sp run`.

## The core gap

`build/bash.sp` needs to call host operations (`docker.pull` ->
`download.oci_image`, `linux.run` -> `linux.cspawn`), but there is no mechanism
for a spore program to invoke a host op. The `interact` primitive is declared in
`preamble.sp` and parsed/printed, but:

- `compileSExpr` in `compiler.zig` falls through to
  `else => return error.UnsupportedBody` for `interact`/`post`/`load`/`apply`/
  `eval`/`const`/`proc`.
- The mvm VM has no `interact` instruction (`ASK`/`DO` are `NotImplemented`),
  and the VM has no host-callback to spawn sub-jobs.

Everything else is secondary to this one missing primitive.

## Plan

### Phase 1 — `interact` primitive (critical path)

The mvm VM becomes host-aware via an `IOHandler`:

1. **`IOHandler`** (`src/mvm/`): holds an `interact` function pointer, roughly
   `fn (ctx: *anyopaque, port: myc.Port, value: myc.AnyValue, store: stores.RW)
   anyerror!myc.AnyValue`. The VM stores an optional `IOHandler` (null in
   pure/test contexts).
2. **ISA** (`src/mycelium/isa.zig`): add an `interact` instruction carrying a
   port token + value node (or wire the existing `ASK`/`DO`, currently
   `NotImplemented`).
3. **VM** (`src/mvm/vm.zig`): implement it in `evalNode` — resolve port + value,
   call `io_handler.interact(...)`, return the result.
4. **`mvm.apply` executor** (`src/exec/mvm/mvm.zig`): build the `IOHandler` from
   its `jc: *sys.JobCtx` + `System`. Its `interact`:
   - `system.get_port(token)` -> if `.sys`, proceed; any other port
     (stdin/stdout/etc.) -> error for now.
   - Read the marshalled task (op_name + input) from `value`, `jc.spawn` it,
     `await`, write the result into the store.
5. **Compiler** (`src/spore/compiler.zig`): implement `interact` (and
   `post`/`load`/`apply`/`eval`/`const`/`proc`) in `compileSExpr`.

Ports like stdin/stdout are just opaque tokens passed through spore programs;
they only become meaningful when they reach the linux executor as
proof-of-permission to bind.

### Phase 2 — want stdlib embedding (separate from spore stdlib)

- Add `generateWantStdLib` (mirroring `generateStdLib`) walking the top-level
  `stdlib/`, embedded as a JSON source exposed from the `want` module (not
  `spore_stdlib`).
- `src/want/root.zig` exposes it so `run` can pass it to the spore Builder
  alongside the worktree source and the spore stdlib.

### Phase 3 — complete the want stdlib packages

- `build`: `spawn` (wraps `interact` through the sys port), `DERIVED`, `Ctx`
  construction, `stdin`/`stdout`/`stderr` (read ports from ctx).
- `linux`: `run` with `fds`, `MountSrc` variants
  (`procfs`/`sysfs`/`cgroup2fs`/`emptyDir`/`fs`), `fileAtPath`.
- `docker`: `imageURL`, `pull`, `rootfs`, `fileAtPath`, plus a pinned `umoci`
  binary via `download.file` (new).
- `fs`: `tree`, `ent`, `pick`; `ziglang`: `newConfig`, `buildExec` (for
  `execs.want`).

### Phase 4 — `docker.rootfs` (umoci extraction, no new download op)

`docker.rootfs` offloads OCI layer application (tar + gzip + whiteouts +
hardlinks + devices) to `umoci`, run inside a container. Rationale: hand-writing
whiteout/`.wh..wh..opq`/hardlink/device handling is a large amount of
correctness-sensitive code; `umoci unpack` is a proven unpacker.

- `download.oci_image` stays the only download op (umoci runs with no network).
- `docker.pull` -> `download.oci_image` -> image `wantfs.Root`, unchanged.
- The `docker` package downloads a pinned `umoci` static binary via
  `download.file` (URL + hash).
- `docker.rootfs` composes a `linux.run` task that:
  1. syncs the image tree into the container via an `.in` mount (Phase 5),
  2. runs `umoci unpack --image <img> --rootless <out>`,
  3. syncs `<out>` back out via an `.out` mount, returning the rootfs
     `wantfs.Root`.
- `docker.fileAtPath` picks a single file out of the extracted rootfs (via
  `fs.pick`) rather than reading the raw image.

Open sub-decisions (recorded, resolved during implementation):
- **Image layout for umoci**: umoci expects an OCI layout (`oci-layout` +
  `index.json` + `blobs/sha256/<hex>`); `download.oci_image` currently emits a
  flat `index/manifest/config/blob/*` tree. Choose (a) emit the OCI layout
  directly, or (b) rearrange during the `.in` sync/import step.
- **Compression**: layers are gzip for `debian:bookworm-slim`; zstd is deferred
  (umoci handles it if its static build includes zstd).

### Phase 5 — linux executor (wantfs<->container sync + `linux.run` fds)

Fully specified in its own document: `plan.md/linux-executor.md`. Summary:

- A wantfs tree is not mounted; it is copied across the container boundary
  through an **inherited directory fd** (fds reference namespace-independent
  inodes): host materializes wantfs -> staging dir -> fd, the shim copies
  `dirfd -> tmpfs` (input) or `tmpfs -> dirfd` (output), and the host imports the
  output dir back into wantfs.
- Requires implementing `.snapshot` (currently `SnapshotMountsNotImplemented` at
  `linux.zig:70`), an output mount variant, and a `FdConfig` role annotation in
  `config.zig`.
- `linux.run` fds: port-backed stdin/stdout/stderr on `CSpawnTask`, resolved via
  `system.get_port`.

### Phase 6 — top-level `run` command

- Add `run` to `src/want/root.zig` (sibling of `build`), dispatched from
  `main.zig` as `want.run(...)` (alongside `want.build`).
- `run` views the worktree, builds the `Ctx` namespace (stdin/stdout/stderr
  ports + the sys port), compiles the spore program with the want stdlib, and
  runs it via `mvm.apply`.
