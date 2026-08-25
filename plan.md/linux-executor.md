# Linux executor: wantfs<->container sync + fds

Status: design locked, not implemented.
Parent plan: `plan.md/want-run-mvp.md` (Phase 5).

## Goal

Extend the linux container executor (`src/exec/linux/`) so that:

1. **sync** — a `wantfs` filesystem tree can be materialized *into* a container's
   root (input), and a container path can be captured *out* into `wantfs`
   (output).
2. **fds** — a container process can bind host stdin/stdout/stderr via ports.

This is what lets `umoci` (run inside a container) unpack an OCI image into a
rootfs and hand that rootfs back as a `wantfs.Root`, and what lets
`build/bash.sp`'s `linux.run` mount a rootfs and attach stdio.

## Background: current architecture

Files:

- `src/exec/linux/config.zig` — the JSON config handed to the shim
  (`MountConfig`, `TmpFSConfig`, `NetworkConfig`, `FdConfig`, `ContainerConfig`).
- `src/exec/linux/spawn.zig` — host side: builds the shim's JSON config, spawns
  the shim with the payload binary as a memfd, fd plumbing.
- `src/exec/linux/shim.zig` — the libc-free shim running in the container:
  unshares namespaces, mounts a tmpfs root, chroots, execs the payload.
- `src/exec/linux/linux.zig` — the `linux.cspawn` executor: `CSpawnTask`,
  converts to `SpawnConfig`, reads the binary from wantfs, returns the exit code.
- `src/exec/linux/payload_test_main.zig` — a tiny payload that writes
  `"spawn-ok\n"` to `args[1]`.

Key facts:

- The container root is a **tmpfs** mounted over the job's `rootfs` dir, inside a
  **private mount namespace** (`NEWNS` + `MS.PRIVATE` at `shim.zig:103,131-132`).
  The host (`cspawn`) cannot traverse it.
- The shim `fork`s after unsharing: the parent `waitpid`s + `exit_group`s; the
  child mounts, chroots, and `exec`s the payload (`shim.zig:41-69`).
- Existing mount sources: `host_rw`/`host_ro` (bind), `tmpfs`, `empty_dir`,
  `procfs`, `sysfs`, `cgroup2fs`, `devpts`, `devtmpfs`, `symlink`
  (`config.zig:1-15`).
- `CSpawnTask.Mount.Src.snapshot` (a `wantfs.Root`) is declared but returns
  `error.SnapshotMountsNotImplemented` (`linux.zig:70`).
- `FdConfig` only has `{ fd: Fd }` (a pass-through fd, unused by the shim).
  `ContainerConfig.fds` is hardcoded empty at `spawn.zig:44`.

## Core design

A wantfs tree is **not mounted**; it is copied across the container boundary
through an **inherited directory fd**. File descriptors reference inodes, which
are mount-namespace-independent, so a directory fd opened on the host remains
usable inside the shim after `unshare`/`chroot`.

- **input**: host materializes the wantfs tree into a staging host dir, opens it,
  passes its fd. The shim copies `dirfd -> tmpfs` at the mount point (before
  exec).
- **output**: host opens an empty staging dir, passes its fd. After the payload
  exits, the shim copies `tmpfs -> dirfd`. The host then imports that dir into
  wantfs.

The shim does a plain recursive dir copy (filesystem-agnostic) and never knows
about wantfs; the host is the only party that translates wantfs<->host-dir.

## Work items

### 1. `wantfs` <-> host-dir helpers

Home: `src/wantfs/wantfs.zig` (wantfs introspection) or a new leaf module
imported by the linux executor.

- `materialize(io, ro: stores.RO, root: wantfs.Root, dir: std.Io.Dir) !void`
  - Unmarshal `root.idx.entries` to `[]MEntry` (pattern in `wantfs.readFile`).
  - Reconstruct each entry's full path from the delta-encoded `MKey`
    (`append`/`backup`/`end_at_delta`); reference the reconstruction in
    `src/want/init.zig:50-96`.
  - `.info` -> create directory (mode `0o040000`) or create/truncate regular
    file (mode `0o100000`).
  - `.extent` -> read the extent bytes from `ro` and write them to the current
    file (extents are ordered within a path; `end_at` gives offsets to validate).
- `importDir(io, alloc, wo: stores.WO, dir: std.Io.Dir) !wantfs.Root`
  - Recursively walk `dir` and build the tree with `wantfs.Writer`
    (`startFile` for dirs/files with mode, `appendData` for content). Paths must
    be added in strictly increasing byte order (`Writer.startFile` asserts this);
    a sorted depth-first walk satisfies it.
  - Stream large files: read in `stores.MAX_BLOB_SIZE` chunks and `appendData`
    per chunk, rather than buffering whole files.

Limitation (flag, do not block on it): wantfs does not represent symlinks
(`Info` carries only `mode`; the tar extractor skips them at
`download.zig:extractTar` `.sym_link => {}`). For this phase, **skip symlinks in
both directions**. A debian rootfs round-trip will be missing `/bin -> usr/bin`
etc. until wantfs gains link-target storage; track that as a separate item.

### 2. Shim: copy-in / copy-out via inherited dir fd

`config.zig` — extend `FdConfig` with direction + destination:

```zig
pub const FdConfig = union(enum) {
    inherit: Fd,                                 // existing pass-through (was `fd`)
    copy_in: struct { fd: Fd, dst: []const u8 },  // copy dir fd -> container dst (pre-exec)
    copy_out: struct { fd: Fd, dst: []const u8 }, // copy container dst -> dir fd (post-exit)
};
```

`shim.zig`:

- **closeExtraFds** (`shim.zig:235`): keep open every fd referenced by any
  `FdConfig` variant, not just the old `fd`.
- **copy-in** (child, after `applyMountsAfterEnter`, before `execFromFd`): for
  each `copy_in`, recursively copy the directory at `fd` into tmpfs path `dst`
  (create parents, `openat`/`getdents64` to list, `openat`/`read`/`write` for
  files, `mkdirat` for dirs; preserve `mode` where practical).
- **copy-out** (parent, after `waitpid`, before `exit_group`): for each
  `copy_out`, recursively copy the tmpfs path `dst` (relative to the still-open
  cwd = the job rootfs dir) into the directory `fd`. On failure, exit non-zero
  (best-effort; the host treats a failed shim exit as an output-capture failure).

The recursive copy must use raw `std.os.linux` syscalls (`openat`, `getdents64`,
`fstatat`, `mkdirat`, `unlinkat`, `read`/`write`) — the shim is libc-free.

### 3. `spawn.zig`: fd plumbing

- Add `fds: []config.FdConfig` to `SpawnConfig`.
- Pass it through to `ContainerConfig.fds` (replace the hardcoded `&.{}` at
  `spawn.zig:44`).
- Open the sync directory fds on the host before spawning and clear
  `FD_CLOEXEC` on them (existing `fcntl` loop at `spawn.zig:47-52`), ensuring the
  recorded fd numbers match what is inherited.
- Manage fd-number collisions with the reserved payload memfd (fd 4) and shim
  memfd.

### 4. `linux.zig`: `cspawn` wiring

- Implement `Mount.Src.snapshot`: materialize the `wantfs.Root` into a staging
  dir under `jc.job.dir` (e.g. `sync-in/<n>`), open it, and emit a `copy_in`
  `FdConfig` for the mount point. (`{fs: rootfs}` in bash.sp maps here.)
- Add an output mount variant, e.g. `Mount.Src.output`: allocate a fresh empty
  staging dir under `jc.job.dir` (`sync-out/<n>`), open it, emit a `copy_out`
  `FdConfig`; after the child exits, `importDir` that staging dir into wantfs.
- **Result shape**: `cspawn` currently returns `u8` (exit code). It must now
  also return the captured output trees. Change the result to a struct
  `{ exit_code: u8, outputs: []wantfs.Root }` (marshalled via zigcelium), and
  update the existing `sys_test.zig` cspawn test and any consumers that unwrap a
  bare `u8`.

### 5. `linux.run` fds (port-backed stdio)

In `linux.zig` (`cspawn` + `CSpawnTask`):

- Add a port variant to `CSpawnTask.Input`/`Output` (e.g. `Input.port: myc.Port`)
  so stdin/stdout/stderr can be bound to a host port. Resolve via
  `jc.job.system.get_port`:
  - `.stdin` port -> `FDConfig.inherit` (stdin).
  - `.stdout`/`.stderr` ports -> for now map to job logs (`.log`), until real
    stdout port plumbing exists.
- This is how `build.stdin`/`build.stdout`/`build.stderr` ports (bash.sp's
  `fds`) reach the executor as proof-of-permission.

## Tests

Mirror the existing two layers (all Linux-only, `SkipZigTest` otherwise).

- `src/exec/linux/spawn_test.zig` (shim/spawn level):
  - **copy-in**: `SpawnConfig` with a `copy_in` fd pointing at a staging dir
    containing a file; payload reads it (extend `payload_test_main.zig` with a
    read/echo mode, or add a second payload) and verifies content.
  - **copy-out**: payload writes a file into the container (via an existing
    `tmpfs`/`empty_dir` mount) and a `copy_out` fd is provided; after exit,
    assert the host staging dir contains the file.
- `src/sys/sys_test.zig` (executor level):
  - **snapshot**: build a `wantfs.Root` with a file, `cspawn` with
    `Mount.Src.snapshot` at a path, payload reads it (exit 0 iff present).
  - **output**: `cspawn` with an output mount, payload writes a file, assert the
    returned output `wantfs.Root` contains it (walk via the new helpers).
  - **fd binding**: `cspawn` with port-backed stdin/stdout (if in scope).

Build/run:

- `zig build test` (aggregate) runs the sys module, which includes the linux
  executor tests via `src/root.zig` -> `src/exec/root.zig` ->
  `src/exec/linux/linux.zig` (`refAllDecls` + `spawn_test.zig`).
- `zig build want` runs just the `sys`/`want` module tests while the rest of the
  tree may be broken.
- The payload binary must be rebuilt if `payload_test_main.zig` changes
  (`zig build` regenerates `src/embedded/want-payload-test`).

## Dependencies / ordering

- Item 1 (wantfs helpers) is prerequisite for Item 4.
- Items 2–3 (shim + spawn fd plumbing) are prerequisite for end-to-end
  copy-in/copy-out tests.
- Item 5 (fds) is independent and can be parallelized.
- Phases 1 (interact) and 3 (want stdlib) of the parent plan are NOT
  prerequisites; this work is testable in isolation at the `SpawnConfig`/
  `cspawn` level.

## Open questions / risks

- **Result shape**: struct `{exit_code, outputs}` vs. a single `Root` when there
  is exactly one output mount.
- **Symlinks**: wantfs needs link-target storage before rootfs round-trips are
  faithful.
- **fd numbering**: keep inherited sync fds from colliding with the reserved
  payload/shim memfd fds.
- **Snapshot at `""` (container root)**: `copy_in` into `""` interacts with the
  tmpfs-at-root scheme; verify, or require a subpath and adjust bash.sp.
- **copy-out failure signalling**: how the host detects a partial/failed
  copy-out (shim exit status vs. an explicit marker).