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

## Executors
The executors are defined in `src/exec`.

### MVM
Computes the result of Mycelium programs.

### Linux Executor
Execute Linux ELF binaries in containers

### WASM Executor
Compute web assembly programs.

### Download Executor
Downloads additional data from external sources.
The Task format is carefully designed to be reproducible; a download may fail, but all successful downloads for the same Task are guaranteed to produce the same output.
This is the only executor which has access to the network.

## Build
Everything up until now is just to setup deterministic computation, structured concurrency, and caching.

WBS defines a build as a transformation from one filesystem tree containing a `WANT` file to another filesystem tree containing a superset of the files.

When `want build` is run:
1. Checks if the current working directory has a `WANT` file which is a valid module config, if not exit with "not a module error".
2. Find all files ending in `.want` and `.wants`.  Evaluate each to produce a build.Target or a (List build.Target).
3. Validate that the targets together are a valid build Plan.
4. Run the build according to the Plan.

Both `.want` and `.wants` files are evaluated independently, as single file Spore modules.
The last expression in the file must evaluate to 

### Target
A target is something to be built.
```spore
Target = (#Struct {
  // the derived paths that this depends on, implicitly excludes the current file's output paths.
  needs: (#List paths.Set), 
  // the function that will be called to produce the build.
  work: (#Proc build.Ctx build.FS), 
})
```
