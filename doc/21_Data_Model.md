# Data Model

Want stores all data in two layers: the *Mycelium* data model, and the *Want
Filesystem* (`wantfs`) built on top of it.

## Mycelium
Mycelium is a set of formats for hash-linked data structures.  It supports:

- **Bits**: fixed-width sequences of bits (`Bit`, `B8`, `B16`, `B32`, `B64`, `B256` in Spore).
- **Arrays**: a fixed-length run of a single element type.
- **Products**: a fixed-length tuple of heterogeneous types, e.g. `(Product String String)`.
- **Sums**: a tag plus one of several cases (`#TaggedUnion`).
- **Lists**: a dynamically sized sequence of a single element type.
- **Procs**: procedures that compute an output from an input.
- **Lazys**: delayed computations that produce a value when forced.

Mycelium is a binary format, not human readable.  Spore is the human-readable
syntax used to write Mycelium values and types.

Values are **content-addressed**: every value can be reduced to a *CID* (a
cryptographic content identifier).  Passing a CID around is equivalent to
passing the value it names, and equal values always produce the same CID.

**AnyValue** is a value that can represent any other Mycelium value along with
its type.  AnyValues are how most data moves between executors and through the
job system, and boxes are made and opened explicitly in Spore with `#anyValue`
and `#unwrapAnyValue`.

## The Want Filesystem (`wantfs`)
The Want Filesystem is a content-addressed filesystem: the thing that
builds read from and write to.

The first step in a build is to import the module from the local filesystem
into wantfs.

A file is a sequence of bytes plus a mode (the UNIX permission and type bits).
Files support random access and are immutable: changing the bytes produces a
different file.

In the wire format a file is represented as an *info* entry (its mode) followed
by one or more *extent* entries (its bytes).  Splitting long files into extents
lets large files be referenced without copying their contents, and allows large files to be synced incrementally.  Symbolic links are stored as files too: the mode carries the symlink type bits and the contents are the link target.

Throughout Want, filesystem data is passed around as CIDs.  The `FS` type used
by the build standard library is a tree.
