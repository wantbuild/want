# Standard Library

Want ships a standard library of Spore packages.
Planning files can import these packages.
An import names a package (a directory of `.sp` files) or a single
file.
Standard-library packages are namespaced: the want standard library is `want:` and the spore standard library is `core:`.
An import with no colon resolves in the same source as the importing file — a module-relative path in your module, or a sibling package within a standard library:

```spore
ns    = (#import "core:ns")
build = (#import "want:build")
linux = (#import "want:os/linux")
paths = (#import "want:build/paths")
```

Callers are responsible for spawning and awaiting Jobs through their job port; the standard library functions take that port (`build.JobCtx`) as their first argument, by convention.
A tool package may set up a package-specific context
instead and take it first: the `zig` and `go` commands take a `zig.Ctx` or
`go.Ctx` (built with `new` from the job port, budget, platform, and version).

## `build`
The core of the build library (`stdlib/build`).

### Types
- `FS`: a wantfs tree.  This is the value a `do` proc returns and the type
  almost everything operates on.
- `Ctx`: the build context handed to a `do` proc:
  ```spore
  Ctx = (#Struct { .jobs = JobCtx .input = FS .secrets = (#List (#Port Unit Unit)) })
  ```
  `secrets` is empty unless the build publishes; see `SinkCtx` below.
- `SinkCtx`: the context handed to a unit file's `.sink` proc by `want build
  --publish`: `(#Struct { .jobs = JobCtx .input = FS .internet = (#Port Unit
  Unit) .env = NS .metadata = NS })`. `input` is the target's `do` result;
  `env` is the namespace of parameters granted to the file by the WANT's
  `.allow`, keyed by name, whose AnyValue is the secret port (`(#Port Unit
  Unit)`) or typed HTTP client port (`http.Client`) supplied for that name.
  Sinks run only for targets the build query names directly, and a publish
  build fails if a directly queried target (or its running sink) is granted a
  name that was not supplied.
- `JobCtx`: the jobs port used to spawn and await child Jobs.
- `Task`, `JobID`, `JobState`, `JobResult`: the job system's wire types.
- `Budget`: the resource ceiling a spawn requests for its child
  (`(#Struct { .memory = B64 .cpu = B64 .timeout = B64 })`). `memory` is
  bytes, `cpu` is microseconds per second, and `timeout` is seconds (0
  means no ceiling); a child running longer than `timeout` is cancelled.

### Jobs
- `spawn jc budget op input -> JobID`: start a child job for a Task under
  `budget`.
- `budget jc -> Budget`: the current job's spawn-time ceiling. Passing it to
  `spawn` propagates the ceiling down the tree unchanged.
- `await jc id -> AnyValue`: wait for a child; a failed child faults the parent.
- `inspect jc id -> JobState`: check a child without blocking.
- `awaitAny jc ids -> JobID`: wait for any of several children.
- `collectJobLogs jc id name -> String`: read a child's named log stream
  (`"stdout"`, `"stderr"`, ...) as its bytes. If the child's result came
  from the task cache, the bytes come from the job the cache recorded as the
  producer, so a cached task still exposes the logs that produced it; a
  stream that was never written reads as the empty string.

### Filesystem
- `pick jc root path -> FS`: re-root the tree at `path`; picking a file yields
  a flat single-file FS.
- `pickRoot jc root path -> FS`: the same operation, named for re-rooting a
  directory.
- `fileAt jc root path -> FS`: pick a single file (a synonym for `pick`).
- `place jc segment path -> FS`: mount `segment` at `path`, prefixing every
  entry's path; the inverse of `pick`.
- `fsAssemble jc ents -> FS`: mount named single-file FSes at their names:
  ```spore
  (build.fsAssemble jc [
      (build.ent "bin/hello" exe)
  ])
  ```
- `ls jc root path -> (#List String)`: the immediate children of a directory.
- `filterPaths jc root set -> FS`: keep only the entries of `root` whose path
  the PathSet `set` contains; entry paths are unchanged, so the filtered tree
  is not re-rooted.
- `emptyDir jc -> FS`: a tree with no entries.

### Downloads
- `downloadFile jc task -> FS`: fetch a file from one of `task.urls`, verified
  against `task.hash` under `task.algo` (`SHA1`, `SHA256`, or `BLAKE3`); a
  non-`NONE` `task.compression` decompresses the verified payload into the
  returned file.
- `downloadTree jc task -> FS`: fetch an archive (tar, zip, or deb) and expand
  it into a tree. `task.algo` names the archive's hash algorithm and
  `task.compression` the archive payload's compression (GZIP, XZ, ZSTD, or
  NONE); decompression is explicit, never sniffed.

### OCI
- `downloadOciImage jc task -> FS`: pull an OCI/Docker image into an OCI layout.
- `pushOciImage jc task -> PushedOCIImage`: push an OCI layout to a registry
  repository and attach the task's tags. The push is idempotent: blobs,
  manifests, and tags the registry already holds are skipped. The registry
  credentials come from `task.secrets`, a `--secrets` map whose exports
  include `.OCI_USERNAME` and `.OCI_PASSWORD`.
- `OCIImageTask` (`url`, `repo`, `algo`, `hash`), `PushOCIImageTask` (`url`,
  `repo`, `tags`, `image`, `secrets`), and `PushedOCIImage` (`digest`,
  `tags`): the OCI wire types.

Importing `build` also gives you its `download`, `job`, and `oci` modules'
exported functions, since a package is compiled from every immediate child
`.sp` file.

## `build/paths`
The PathSet constructors used in `.input` and `.output`:

- `Set`: the recursive PathSet type itself, the parameter type of
  `build.filterPaths`.
- `unit p -> Set`: the single path `p`.
- `prefix p -> Set`: every path beginning with `p`.
- `suffix s -> Set`: every path ending in `s`.
- `and sets -> Set`: the intersection of a list of PathSets.
- `not set -> Set`: the complement of a PathSet.

## Standard library packages

The remaining packages are summarized below. Each package directory has a
`SKILL.md` with usage recipes where applicable.

| Package | Summary |
| --- | --- |
| `os/linux` | Linux container facade over the machine-mode VM executor. |
| `os/linux/dist/alpine` | Pinned Alpine minirootfs and libgcc. |
| `os/linux/dist/debian` | Pinned Debian root filesystem and CA roots. |
| `os/linux/dist/arch` | Pinned Arch root filesystem and pacman package builder. |
| `os/linux/dist/appimage` | Builds AppImages from an AppDir with a pinned runtime and tools. |
| `os/linux/podman` | Pulls and unpacks OCI images with pinned umoci; runs containers and multi-service stacks in an Alpine podman VM. |
| `os/dnu` | Spore bindings for dnu guests: sandbox images and usermode VM tasks. |
| `os/dnu/linuxemu` | Linux guest runner configuration, mounts, and usermode VM task helpers. |
| `os/dnu/linuxemu/testutil` | Zig-in-linuxemu guest test helper. |
| `com/cloudflare` | Cloudflare Pages deployment guest and API helpers. |
| `com/github` | GitHub release asset upload guest and API helpers. |
| `db/postgres` | Pinned PostgreSQL server image helpers. |
| `db/redis` | Pinned Redis server image helpers. |
| `git` | Pinned static Git and commit-tree fetching. |
| `host` | Host tool context, terminal I/O, working-directory ports, and network grants. |
| `net/http` | HTTP client specs and request/session helpers. |
| `lang/go` | Pinned Go toolchain and build/test commands, including release pins. |
| `lang/python` | Pinned CPython and uv toolchains and commands, including release pins. |
| `lang/rust` | Pinned Rust toolchain and commands, including release pins. |
| `lang/odin` | Pinned Odin toolchain and build/test commands, including release pins. |
| `lang/wasm` | WASI runtime for running WebAssembly modules in a dnu usermode guest. |
| `lang/zig` | Pinned Zig toolchain and build commands, including release pins. |
| `vm` | Machine-mode and usermode VM task APIs. |
| `vm/crosvm` | Builds the pinned crosvm VMM and its Alpine dev environment. |
| `vm/qemu` | Pins and fetches a QEMU source distribution. |
| `doc/mdbook` | Renders Markdown books with pinned mdbook. |

Zig-only support packages (`mach`, `os/faayn`) provide the machine
abstractions and bare-metal runtime used by `os/dnu`; they are not Spore
packages.

## Spore core packages

The implicit `core:` standard library is summarized here as well:

| Package | Summary |
| --- | --- |
| `ns` | Namespace (`NS`) entries and lookup helpers. |
| `bits` | Bit-width aliases and bitwise primitives. |
| `strings` | Byte-level string helpers. |
| `spore` | Core Spore compiler types such as `Files`. |
| `testing` | Test outcome types and helpers. |
