<p align="center">
  <img src="www/logo.svg" alt="want logo" width="112" height="112">
</p>

<h1 align="center">Want Build System</h1>

## What is Want?
Want is a build system (WBS) for any kind of software project.
It provides an isolated, deterministic, build environment, that protects the developer from the software they are working on.

- Build inputs and outputs are represented as typed, content-addressed data structures.
- Task outputs are cached, to avoid repeated work.
- Each build task is run in an isolated environment: either a machine mode or user mode VM.
- Build outputs exist in the same namespace as source paths. Each path can only be written once during the build, and conflicts are detected.
- Access to external resources is mediated with a capability-based security model: network interfaces, HTTP clients, secrets, and host directories are represented as unforgeable tokens.
- `want build` runs the build.
- The build system has a native copy-on-write filesystem and exposes APIs for manipulating snapshots.

## Quick Links
- [wantbuild.io](https://wantbuild.io) (`build/www.want`)
- [doc.wantbuild.io](https://doc.wantbuild.io) (`build/doc.want`)

## Getting started

### Installation

Download a binary from the
[releases page](https://github.com/wantbuild/want/releases/latest) and put it
on your `PATH`.

Want currently has two dependencies: `qemu` and `git`.
These executables must be on your PATH.
QEMU is used for running machine-mode VMs, and all VMs that require emulating another architecture.
The host system's Git is used for incoming fetches (`download.git_commit_tree`) and for importing the
local revision a `build-git` build is sourced from; those commands pass `--` before any argument a task
could influence.
Uploading/pushing dependencies never runs Git on the host: `stdlib/git` boots a VM with a pinned static
Git and runs the push inside it, with the credentials mounted read-only and host-side option injection
impossible.

### Hello World

Make a directory, initialize a module, and add a target:

```shell
mkdir hello
cd hello
want init
```

A `hello.txt.want` file next to the `WANT` file describes one target:

```spore
// Import the "build" package from the "want" library source.
// The library sources are configured in `WANT`, you can pull in code by a URL and hash.
// build is bound to the package namespace
build = (#import "want:build")

// Selects path sets that are needed for this build.
// Selecting from the output of other wantfiles is supported.
// In this case, it is empty.
// The leading `.` exports the `input` symbol to the packages namespace.
.input = []

// The procedure to build the output filesystem.
// This needs to be rerun whenever something selected by `.input` changes.
.do = \(ctx: build.Ctx) build.FS {
  // use the `file` procedure in the `build` package to create a single file build.FS
  (build.file ctx.jobs "hello, world\n" 0o100644)
}
```

Then ask for the output:

```shell
$ want cat hello.txt
hello, world
```

`want build` does not write results into your working tree. Outputs live in
Want's content store, and you inspect them with `want ls`, `want cat`,
`want export`, or `want serve-http`.

When you do want generated files in the
tree, `want generate <query>` writes the matching derived files and refuses
to overwrite anything that belongs to the source snapshot.
Add generated paths to `.wantignore` so later builds do not mistake yesterday's output for an input.
Also add paths to `.gitignore` since you don't want to commit something you can generate.

## Examples

The [`example/`](./example) directory is its own module containing small,
self-contained projects, and this repository builds all of them for real. They
are also rendered on [wantbuild.io](https://wantbuild.io). There is a Go
binary with tests, a locked Python environment, a Rust crate, protobuf to Go
code generation, a verified tarball download, a pinned Git commit import, and
a container image pulled and run. Each build file is commented, so the
examples are a decent place to see how pinning and isolation work in practice.

## Contributing
The project is closed to drive-by contributions, but is actively seeking maintainers.
Development takes place on a private Git instance, and the source and artifacts are delivered to GitHub for consumption.
Please reach out if you are interested in contributing *and* maintaining a new feature.
There are no restrictions placed on the tools or processes used by maintainers; instead, emphasis is placed on understanding the system's design.

The issue tracker on GitHub is a good place to share and triage bugs.
Pull requests are not accepted on GitHub.
