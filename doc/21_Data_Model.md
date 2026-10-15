# Data Model

## Mycelium
Want stores all data in the [Mycelium](./600_Mycelium.md) format.
Mycelium is a serialization format like JSON or Protocol Buffers.
In addition to the functionality of those two technologies, Mycelium allows functions to be sent over the wire and stored.

Mycelium uses cryptographic hashes as references.
So all data-structures stored in Mycelium are cryptographic commitments to the full transitive closure of a node in the data structure.

Mycelium allows Want to cache anything in a meaningful representation.
This covers Bits, Bytes, Strings, Programs, and Procedures, as well as Lists, Arrays, Products, and Sums of all those.
Instead of converting those to another less accurate format like JSON, which also throws away any concept of reference, Mycelium allows a faithful representation.

## The Want Filesystem (WantFS)
WBS stores all file data in the WantFS format.
WantFS is built on top of Mycelium, and inherits the property of being content-addressed, and copy-on-write.

WantFS is used to represent file data whenever it has to be cached, or presented as the input to a build step.
The output of want files is also stored in WantFS.

The first step in a build is to import the module from the local filesystem into WantFS.
