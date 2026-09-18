/// paths.sp names the dependency declarations a build uses: a PathSet is
/// either a single file (unit) or every path under a prefix.
Set = (#TaggedUnion {
    .unit   = String
    .prefix = String
})

.unit = \(x: String) Set {
    {.unit = x}
}

.prefix = \(x: String) Set {
    {.prefix = x}
}
