/// paths.sp names the dependency declarations a build uses: a PathSet is a
/// single file (unit), every path under a prefix, or every path ending in a
/// suffix. A target's input list is implicitly OR'd: the target reads any
/// path one of its specs contains.
.Set = (#TaggedUnion {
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
