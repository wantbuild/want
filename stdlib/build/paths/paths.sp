/// paths.sp names the dependency declarations a build uses: a PathSet is
/// nothing (empty), everything (all), a single file (unit), every path under a
/// prefix, or every path ending in a suffix. A target's input list is
/// implicitly OR'd: the target reads any path one of its specs contains.
///
/// The case order must mirror the host's pathset.PathSet
/// (`union(enum) { empty, all, unit, prefix, suffix }`), which the annotated
/// descriptors compare; src/want/test.zig asserts the two stay in sync.
.Set = (#TaggedUnion {
    .empty  = Unit
    .all    = Unit
    .unit   = String
    .prefix = String
    .suffix = String
})

.unit = \(x: String) Set {
    {.unit = x}
}

.prefix = \(x: String) Set {
    {.prefix = x}
}

.suffix = \(x: String) Set {
    {.suffix = x}
}
