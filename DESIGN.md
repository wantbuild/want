# Want Build System (WBS)

The Want Build System provides environments for sandboxed computation ideal for reproducible builds.
This document describes the high level architecture of WBS, and the key subsystems.

> AGENTS should not edit this file.  This is a source of high-quality information and decisions.

## Mycelium
Mycelium is a set of formats for hash-linked data structures.
- It supports things like Bits, Arrays, Sums, Products, and Lists.
- It also supports procedures (Procs) and delayed computations (Lazys)
- Mycelium is implemented in `src/mycelium`
- Mycelium is a binary format, not human readable.
- Mycelium AnyValues are capable of representing any other Value in Mycelium.  They are used for passing around most data in WBS. 

## Mycelium Virtual Machine (MVM)
The MVM is a virtual machine which can execute programs defined as Mycelium Values.
Want implements it's own MVM in `src/mvm`.
WBS has an MVM executor.

## Spore
Spore is a human-readable language, which can be used to define and perform computations on Mycelium values.
Spore is implemented in `src/spore`.
WBS uses Spore for its configuration files.
Spore programs are generally written in files ending in `.sp` or `_test.sp`.
The configuration files in WBS end in `.want`, `.wants` or `WANT`, but they contain valid Spore ASTs.
Spore syntax is used when talking about Mycelium Types.
```
e.g. (Product (Array Bit 32) String)
```

## Job System
Want implements a structured concurrency job system.
Job's can be spawned from an unamiguous description of work called a `Task`.

### Tasks
A Task is defined as:
```
(Product String AnyValue)
```

Job's execute until their Task is completed or an error is encountered.
Within the Job system, a running Job is able to:
- spawn child Jobs
- await the completion of one or more child Jobs
- check the status of a child Job, and view the result if it has completed.

When the parent Job finishes, it tears down all of the child Jobs.
Each Job is an opportunity for caching.
If a Task has already been computed, then a newly spawned Job for that Task can be immediately considered done, and the previous output used.

### Budgets
All computation in want is metered.
Want defines a Cost as the maximum cpu and memory that can be used at a given time, as well as the maximum duration (wallclock time) that a Job can take before it is considered a timeout failure.

The System determines the root budget (an instance of the Cost type), by either by a majority fraction (like 80%) of the hosts resources, or by the budget set in `WANT_CONFIG_DIR`.
The config overrides the default.

The `WANT` file module config also contains a `.budget` export.
The module budget is the maximum amount of resources that the build is known to make use of.
The module budget is min-clamped with the root budget.
The module budget cannot override the root budget, it can only constrain it further.
Additionally, every time a Job is spawned, a further constrained budget can be applied.
If a Job attempts to give a child a larger budget than it has itself, that is an immediate error.

A Job tree, starting from any Job and including its transitive children, shares a common pool of resources.
The job budget must be respected at every level.
So the Job tree cannot use more than the root limit.

## Executors
The executors are defined in `src/exec`.

### MVM
Computes the result of Mycelium programs.

### Linux Executor
Execute Linux ELF binaries in containers

### WASM Executor
Compute web assembly programs.

### IO Executor
Downloads additional data from external sources.
The Task format is carefully designed to be reproducible; a download may fail, but all successful downloads for the same Task are guaranteed to produce the same output.
This is the only executor which has access to the network.

Publish tasks also run through the IO Executor

## Modules
A Want Module is a tree of files with a file named `WANT` as a child in the root.
Not all trees containing `WANT` files are valid Want modules, but they are considered Want modules nontheless.
Want will refuse to build a tree that is not a module.

The root `WANT` file is the module's configuration: a Spore body that
evaluates to a module config. Its one field is `deps`, the module's
dependencies; each dep is a tuple of a name and a proc
(`(#Product String (#Proc build.Ctx build.FS))`) that produces the
dependency's filesystem from the build context:

```spore
.deps = [
    {"want", \(_: Ctx) FS LATEST},
]
```

The `WANT` file is compiled with a preamble binding `Ctx` (the build context
type, `build.Ctx`), `FS` (the filesystem type, `build.FS`), and `LATEST` (the
compiled-in want standard library as a filesystem). Each dep's proc is run at
plan time and its result is registered as a Spore source under `<name>:`, so
planning files import its packages as `<name>:pkg`. The spore standard
library (`core:`) is always implicit; the want standard library (`want:`)
comes from the default `want` dep above. `want init` writes that default.

## Build
Everything up until now is just to setup deterministic computation, structured concurrency, and caching.

WBS defines a build as a transformation from one filesystem tree containing a `WANT` file to another filesystem tree containing a superset of the files.

When `want build` is run:
1. Checks if the current working directory has a `WANT` file, if not exit with "not a module" error.
2. Scan recursively through all the files in the Module looking for more `WANT` files.  Submodules are removed from the current module, and built recursively.  i.e. submodules go back to step 1.  A submodule's build gets the query restricted to its subtree, plus the files the selected targets read from it, so it only builds what this module asks for.  `want ls <path>` and `want cat <path>` scope their queries the same way: they build what the path they print could come from.
3. Now we know that we have a Module, and what files are in it and not in it, plan the module build.  Find all files ending in `.want` and `.wants`. Evaluate each to produce a Target or a list of Targets.
4. Validate that the targets together are a valid build Plan.  Targets are not allowed to write to submodules, collide with other targets or existing source files, or import relative paths above the Module root.
5. Run the build according to the Plan.

Both `.want` and `.wants` files are evaluated independently, as single file Spore modules.
The files are evaluated as spore bodies and must produce the required fields as described below.

### Target
A target is something to be built.
```spore
Target = (#Struct {
  // the derived paths that this depends on, implicitly excludes the current file's output paths.
  input: (#List paths.Set), 
  // the function that will be called to produce the build.
  do: (#Proc build.Ctx build.FS), 
})
```

### Unit-WantFiles `.want`
```spore
.input = [
  (paths.unit "./input.txt"),
]
.do = \(ctx: build.Ctx) build.FS {
  ...
}
```

`input` should be a list of pathsets, which will be implicitly OR'd together.
0 length needs, means no dependenies.

Paths may not start with a `/`, that fails during the plan stage of the build.
All paths are assumed to be from the root of the repository, unless they start with a `./`.  Those are relative to the wantfile itself.
`./input.txt` would refer to the file `a/input.txt` if used in `a/build_my_output.want` in the following scenario, not the input at the root.
```
a/input.txt
a/build_my_output.want
input.txt
```

The build output logically contains the returned value from do rooted at the name of the file before `.want`. e.g. `hello.txt.want` generates the file `hello.txt`.
The build must fail in pre-planning if `hello.txt` exists in the build source filesystem.

### Multi-WantFiles `.wants`
Multi files define a set of targets to build.
Unlike in unit-file, each target must include the set of files that will be produced.

```spore
.targets = [
  {
    /// .input is a list of PathSets that will be implicitly unioned together
    .input = [
      (paths.unit "./input.txt")
    ]
    /// output is a list of PathSets that the build is allowed to write to.
    /// the files returned from build.FS will be run through this filter.
    /// files written to undeclared paths will fail the build.
    .output = [
      (paths.suffix ".out.txt")
    ]
    .do = \(ctx: build.Ctx) build.FS {
        // generate a bunch of files ending in ".out.txt"
    }
  }
]
```

Multi-files have each of their targets rooted at the parent of the .wants file.
e.g. a `protobuf.wants` file at the root of the repository would have the the return value from do, positioned at the repository root, and the outputs filtered from that point of view.

Multi-files are not able to write to paths outside of their parent directory.
If a file `a/b/c/protobuf.wants` existed, the result of it's do procedure would be rooted at `a/b/c/`, so if it generated a filesystem with `messages.pb.go` and `api.pb.go` the resulting filesystem would look like this
```spore
a/b/c/messages.pb.go
a/b/c/api.pb.go
```

A correct `.output` value would be something like:
```spore
.output = [
  (paths.unit "message.pb.go")
  (paths.unit "api.pb.go")
]
```

But this would also work, and is likely more common, since it allows the paths
to change, as long as they have the suffix `.pb.go`
```spore
.output = [
  (paths.suffix ".pb.go")
]
```

Want knows that this implicitly refers to `a/b/c/*.pb.go`, the .wants file doesn't need to add it's own prefix to it's outputs.

The inputs for both unit and multi wantfiles are always relative to the module root.
There is no need to declare an output for a unit-wantfile, but a multi-wantfile must declare it's outputs, and they are impliclity shifted to the parent directory of the multi-wantfile.
