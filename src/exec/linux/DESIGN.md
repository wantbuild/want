# Linux Executor

The linux executor runs a process inside a container. `linux.cspawn` builds a
`ContainerConfig`, forks a small re-exec shim (`want-shim`) into new namespaces,
and the shim sets up the root filesystem and mounts before exec'ing the payload.
This document covers the containerization model, the mount types, and the
security implications — particularly around user namespaces and `/dev`.

## Namespaces and credentials

The shim creates a user namespace first and maps as many ids as the caller is
allowed to map:

1. **Root** (`euid == 0`): the shim reads its own `uid_map`/`gid_map` before
   unsharing and mirrors those ranges into the new namespace (each parent range
   `<inside> <outside> <count>` becomes `<inside> <inside> <count>`). The write
   must come from a process still in the parent namespace: the kernel requires
   `CAP_SETUID`/`CAP_SETGID` there for a multi-line map, and a process that has
   entered the new namespace does not hold them. The shim therefore forks a
   helper that stays outside and writes the maps once the namespace exists. A
   nested runtime can then use every id the caller's namespace maps, and
   `setgroups` stays allowed.
2. **Unprivileged with subordinate ids**: when `/etc/subuid` and `/etc/subgid`
   have ranges for the caller and the setuid `newuidmap`/`newgidmap` helpers
   are installed, the shim maps `0 -> <euid>` and `1.. -> <subid range>`. The
   helpers are forked *before* `unshare(CLONE_NEWUSER)` and exec'd from outside
   the new namespace — a setuid binary run inside it would not gain privilege,
   because the file's owner is not mapped there — and write the maps through
   the kernel's pidfd interface. `newgidmap` writes the gid map with privilege,
   so `setgroups` is *not* denied on this path. Tools such as `gosu` (used by
   the postgres image) therefore work.
3. **Unprivileged without subordinate ids**: only the caller's own id is
   mapped: `0 -> <euid>` / `0 -> <egid>`, with `setgroups` set to `deny`
   (required for an unprivileged `gid_map` write). See `writeUserMappings` and
   `setupNamespaces` in `shim.zig`.

Then the shim `unshare`s the remaining namespaces
(`CLONE_NEWNS | NEWPID | NEWUTS | NEWIPC | NEWNET | NEWCGROUP`), mounts a fresh
tmpfs as the root, pivots into it, and applies the mount config.

Consequences of the mapping:

- The payload sees itself as uid/gid 0; any id outside the mapped ranges is
  unmapped (it surfaces as the overflow id, 65534) and cannot be used. Images
  whose USER is not root need case 1 or 2; on the single-id fallback they fail
  at `setresuid`, and `vfs.ignore_chown_errors` only lets podman *load* them.
- `setgroups(2)` is denied on the single-id fallback (case 3) for the shim's
  namespace and all descendants. Runtimes that set supplementary groups must
  tolerate this (crun does under OCI isolation; some tools do not). On the
  subordinate-id path (case 2) `setgroups` stays allowed, but a process can
  only name gids mapped in the namespace.
- A nested user namespace (e.g. a container runtime running *inside* the shim)
  cannot map more ids than the shim has. With a subordinate-id range mapped,
  podman's rootful path needs no further mapping at all: image uids map
  directly onto the subuid range.

## Mounts

`Mount.Src` (`linux.zig`) is the wire union; `MountConfig.src` (`config.zig`) is
the shim's form:

| src | meaning |
| --- | --- |
| `snapshot` | read-only: the FS is materialized under the executor runtime dir (cached by content) and bind-mounted read-only. To write additions into a snapshot, compose an `overlay` whose lower is the snapshot. |
| `output` | a writable host-backed staging dir, captured back into wantfs after the payload exits. |
| `port` | a host directory bound from the build/system context (`host_ro`/`host_rw`), e.g. `cwd`, `devnull`. |
| `empty_dir` | a fresh empty directory (on the in-memory root tmpfs). |
| `tmpfs` | a fresh tmpfs with a caller-supplied byte limit. |
| `drive` | a fresh host-disk-backed scratch directory `drive-<n>` under the job dir, bound read-write and removed when the task ends. Never occupies RAM; the `size` parameter is advisory (not enforced). |
| `cache` | a named shared volume. With `cache_mode = empty` it is a fresh empty directory per mount; with `cache_mode = dirty` (the default) it is a persistent directory under the executor's state dir, bound read-write and shared across runs. Never occupies RAM. See below. |
| `overlay` | an overlayfs whose read-only lower and writable upper are each another mount source (e.g. a cached `snapshot` lower with a `drive` or `tmpfs` upper). The lower must be read-only (`snapshot` or a port); the upper must be writable (`drive`/`tmpfs`/`host_rw` port). Keeps snapshot materialization cached while sending additions to a chosen backing store. |
| `devpts` | a fresh devpts instance (`newinstance`). |
| `devnull` | binds the shim's `/dev/null`; a null device without a caller-named host path. |
| `devnodes` | binds the standard host device nodes and mounts `mqueue`; see below. |
| `procfs`/`sysfs`/`cgroup2fs` | fresh procfs/sysfs/cgroup2 mounts. |

A plain `snapshot` is a read-only bind, so it never hands out writability by
accident. An `overlay`'s upper is explicit: a `dir` upper reopens a caller
directory (a drive, or a `host_rw` port) and keeps `.upper`/`.work` there; a
`tmpfs` upper mounts a fresh bounded tmpfs at the destination (the root tmpfs
for `/`), named through a pinned fd so it never resolves through another
overlay's superblock; see `applyOverlayMounts`. The executor translates a
`drive` into an ordinary `host_rw` bind before the shim runs, so the shim has no
drive-specific code.

Snapshot materializations are cached under
`{WANT_STATE_DIR}/exec/linux/snapshots/v2/<content-hash>`. The generation suffix
is part of the on-disk format: an entry materialized by an older
`wantfs.materialize` can be wrong even when keyed by the right hash (for
example, missing symlinks or whole subtrees), and a published entry is never
re-materialized. A materialization semantics change therefore bumps the
generation, which makes every caller ignore the old directory. Old generations
are left in place; delete them by hand to reclaim the space.

Mount destinations are created before their mount is placed, so a destination
that does not already exist must be creatable. A read-only `snapshot` therefore
only accepts nested mounts whose paths already exist in the snapshot (e.g. a
tool tree under an unchanged `/etc`); a container root that needs new
mountpoints under it (the usual case) uses an `overlay` so the targets can be
created in its upper.

Because tmpfs is RAM, tmpfs uppers are deliberately small. The container root
(also the `/` overlay upper) and other tmpfs uppers default to ~10 MB; callers
that need real scratch give the overlay a `drive` upper instead, or name a
larger `tmpfs`. An `overlay` with a drive upper is the way to make a whole tree
writable without materializing it into RAM.

## Cache volumes

A `cache` mount names a shared volume instead of describing one: `(linux.cache
"zig-build")`. The executor's `cache_mode` decides what the name resolves to:

- `empty` — a fresh `empty_dir` per mount. The run is hermetic with respect to
  caches: nothing written under the mount survives the container.
- `dirty` — a persistent directory at
  `{WANT_STATE_DIR}/exec/linux/cache/v1/<name>`, created on first use and bound
  read-write. Every task that names the same cache sees the same directory,
  across runs and concurrently, which is what makes a build cache useful. The
  directory is never removed by the task cleanup (unlike a `drive`).

The default is `dirty`: naming a cache is the explicit opt-in to sharing state
across runs. A task that wants hermeticity can either avoid cache mounts or be
run with the executor's `cache_mode` set to `empty`.

Cache names come from untrusted task specs, so they are validated before any
path is opened: non-empty, at most 255 bytes, drawn from `[A-Za-z0-9._-]`, and
never `.` or `..`. This confines every cache to the executor's state dir.

Because a task with a cache mount is non-hermetic, the executor's result cache
skips `linux.cspawn` tasks that declare one (see `taskUsesCache`): their result
is neither served from nor stored in the task cache. Concurrency is the caller's
responsibility — two containers sharing a cache see each other's writes.

## Scratch cleanup

The executor removes its scratch — `rootfs`, the `sync-out` staging dir, and
every `drive-<n>` — whenever a `linux.cspawn` task ends, success or failure,
before the job's result is recorded. A plain recursive delete is tried first,
which covers everything the caller owns. It fails when the container mapped
subordinate ids and wrote as a non-root user: those files are owned on the host
by the caller's subuids, and a directory they own denies the unprivileged
caller entry, so the tree cannot be traversed. The paths the plain delete could
not remove are then handed to a `want-shim -cleanup` helper, which enters the
same user namespace mapping the container had and removes them as mapped root;
inside that namespace every id the container could have written as is mapped,
and mapped root overrides DAC on those ids. A `cache` volume is still never
removed.

Cleanup is best-effort: if the helper also fails, the paths that remain are
reported on stderr, but the job's result stands. The helper only runs for
leftovers, so a run that wrote nothing as a mapped non-root id pays no
namespace setup.

## Devices

Runtimes such as `crun` (used by podman) expect a populated `/dev`, and in a
user namespace we cannot provide one the "normal" way:

- **`devtmpfs` cannot be mounted.** Mounting a filesystem from a non-initial
  user namespace requires the `FS_USERNS_MOUNT` flag
  (`fs/super.c: mount_capable`); `devtmpfs`'s `file_system_type` declares no
  flags, so it needs `CAP_SYS_ADMIN` in the *initial* namespace. (`tmpfs`,
  `proc`, `sysfs`, `devpts`, `ramfs`, `mqueue`, `overlayfs` set the flag;
  `devtmpfs` does not.)
- **`mknod` is denied.** Device nodes cannot be created on a userns-owned
  filesystem, and even if they were, the kernel sets `SB_I_NODEV` on any
  superblock whose `s_user_ns != &init_user_ns`
  (`fs/super.c: alloc_super`), making them unusable.

So the only way to give the container working device nodes is to **bind
existing host nodes**, which bind mounts permit. `devnodes` binds a curated
set into `/dev` (while the host `/dev` is still visible, i.e. before chroot):

| path | source |
| --- | --- |
| `/dev/null`, `/dev/zero`, `/dev/full`, `/dev/random`, `/dev/urandom` | the matching host node |
| `/dev/tty` | `/dev/null` (substitution) |
| `/dev/mqueue` | a fresh `mqueue` mount |

`/dev/tty` is in the OCI default device set, so the path must exist for `crun`
to bind it. Binding the host's `/dev/tty` would expose **want's controlling
terminal** to the container, so it is substituted with `/dev/null`: the path
exists and the runtime is satisfied, without granting terminal access.

`mqueue` is mounted fresh (it sets `FS_USERNS_MOUNT`) rather than bound.

## Security model

The container is contained by the new user, mount, pid, uts, ipc, net, and
cgroup namespaces. The trust boundary is the host user that runs `want`:

- **Devices are the main host surface.** The shim sets up **no device cgroup
  or eBPF device filter**, so device access inside the container is bounded
  only by DAC and the user namespace. `devnodes` therefore binds a small
  whitelist rather than the whole host `/dev`: binding `/dev` wholesale (a
  recursive bind of the host devtmpfs is permitted in a userns) would also
  expose block devices, `/dev/mem`, `/dev/kmsg`, `/dev/kvm`, DRM, `/dev/net/tun`
  and more, which combined with `CAP_SYS_ADMIN` in the container's userns is a
  real kernel/sandbox-escape surface.
- **The bound nodes grant little new authority.** They are host devtmpfs inodes
  with world-accessible modes; the outer user could already open them. Access is
  checked against the container process's kuid/kgid, which map to that outer
  user, so root-only devices would be inaccessible even if bound (and are not).
  `/dev/tty` is the exception with real exposure, hence the substitution.
- **Host paths are explicit capabilities.** `host_ro`/`host_rw` mounts only
  come from ports the caller was given (`cwd`, `devnull`, worktrees); a script
  cannot mount an arbitrary host path it was not handed. A `cache` mount is the
  one executor-chosen host path: its name is validated and resolved beneath the
  executor's state dir, never taken as a path.
- **No network by default.** A container gets only the interfaces its spec
  names. `internet` requires an internet capability port and is proxied through
  a userspace TUN stack (`net.zig`); `private`/`loopback` need no capability.
- **Supplementary groups are denied on the single-id fallback** (`setgroups
  deny`), which prevents the userns trick of dropping groups to gain file
  access. On the subordinate-id path `setgroups` stays allowed (the helpers
  write the gid map with privilege), so `gosu` and similar tools work; a
  process can then only set groups from the mapped subgid range.

## Future work

- Device cgroup delegation or an explicit device allowlist per task.
- Cgroup delegation so runtimes can enforce resource limits.
- Cache eviction. Dirty caches grow without bound; listing and pruning them is
  left to the user for now (`{WANT_STATE_DIR}/exec/linux/cache/v1`).
- Enforce the `drive` size. A hard per-mount disk cap needs either a loop-backed
  filesystem image or a FUSE passthrough with a byte quota; neither is available
  to an unprivileged userns today (loop and block mounts require
  `CAP_SYS_ADMIN` in the initial namespace, and FUSE needs a userspace server).
