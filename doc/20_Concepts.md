# Concepts

This section provides a conceptual overview of Want.
If something doesn't make sense or you want to learn more about Want's model, this is a good section to read.

## TLDR
> Want = content-addressed data + hermetic compute

Want represents all build inputs and outputs as values in a content-addressed data model called *Mycelium*.
Every value has a cryptographic hash, and equal values have equal hashes, so Want can tell whether two trees, files, or computations are identical without comparing their bytes.

A build is a transformation from an input filesystem (a Module, plus the outputs of its dependencies) to an output filesystem.
Everything a computation reads is named explicitly, and the only way to reach outside the module is through the small set of executors, so a computation can always be cached and replayed.

The pieces you will read about next:

- [Data Model](./21_Data_Model.md): how Mycelium values and the Want filesystem (`wantfs`) are shaped.
- [Tasks & Jobs](./22_Tasks_Jobs.md): how units of work are named, cached, and run.

## Spore
Want configuration and the standard library are written in *Spore*, a small
human-readable language that compiles to Mycelium values.
`.want`, `.wants`, and `WANT` files all contain Spore bodies.

## Executors
Executors are the small set of built-in operations that can touch the outside
world or run programs.  They are the only place where a computation can do
something non-deterministic (like use the network), and each is designed so
that its successful outputs are fully determined by its inputs.

- **want**: the filesystem operators (pick, place, list, ...).
- **download**: fetches data from the network, verified against a hash.
- **linux**: runs Linux binaries in a container.
- **wasm**: runs WebAssembly programs.
- **mvm**: runs Mycelium programs.
- **spore**: compiles and runs Spore programs.

Because every computation is described entirely by its *Task* (an operation
name and an input value), the same work is never performed twice.
