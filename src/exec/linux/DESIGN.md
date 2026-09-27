# Linux Executor

The linux executor runs a process inside a container. `linux.cspawn` builds a
`ContainerConfig`, forks a small re-exec shim (`want-shim`) into new namespaces,
and the shim sets up the root filesystem and mounts before exec'ing the payload.
This document covers the containerization model, the mount types, and the
security implications — particularly around user namespaces and `/dev`.

## Namespaces and credentials

The shim, in order:

1. `unshare(CLONE_NEWUSER)`, then writes `uid_map`/`gid_map` mapping a **single**
   id: `0 -> <outer uid>` / `0 -> <outer gid>`, with `setgroups` set to
   `deny` (required for an unprivileged `gid_map` write). See
   `writeUserMappings` and `setupNamespaces` in `shim.zig`.
2. `unshare(CLONE_NEWNS | NEWPID | NEWUTS | NEWIPC | NEWNET | NEWCGROUP)`.
3. Mounts a fresh tmpfs as the root, chroots, and applies the mount config.

Consequences of the single-id mapping:

- The payload sees itself as uid/gid 0; every other id in the container is
  unmapped (they surface as the overflow id, 65534) and cannot be used.
- `setgroups(2)` is permanently denied in the shim's namespace and all
  descendants. Runtimes that set supplementary groups must tolerate this
  (crun does under OCI isolation; some tools do not).
- A nested user namespace (e.g. a container runtime running *inside* the shim)
  cannot map more ids than the shim has: with one mapped id, it can map at most
  one. Mapping ranges would require subuid/subgid or an outer namespace that
  already has a range.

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
- **Supplementary groups are denied** (`setgroups deny`), which prevents the
  userns trick of dropping groups to gain file access.

## Future work

- Device cgroup delegation or an explicit device allowlist per task.
- Cgroup delegation so runtimes can enforce resource limits.
- Cache eviction. Dirty caches grow without bound; listing and pruning them is
  left to the user for now (`{WANT_STATE_DIR}/exec/linux/cache/v1`).
- Enforce the `drive` size. A hard per-mount disk cap needs either a loop-backed
  filesystem image or a FUSE passthrough with a byte quota; neither is available
  to an unprivileged userns today (loop and block mounts require
  `CAP_SYS_ADMIN` in the initial namespace, and FUSE needs a userspace server).
