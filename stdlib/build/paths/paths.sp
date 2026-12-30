/// paths.sp names the dependency declarations a build uses: a PathSet is
/// nothing (empty), everything (all), a single file (unit), every path under a
/// prefix, every path ending in a suffix, a conjunction (and) or a complement
/// (not). A target's input list is implicitly OR'd: the target reads any path
/// one of its specs contains.
///
/// The case names and order must mirror the host's pathset.PathSet wire shape
/// (`PathSetShape`), which the annotated descriptors compare; src/want/test.zig
/// asserts the two stay in sync.
.Set = (#TaggedUnion {
	.empty  = Unit
	.all    = Unit
	.unit   = String
	.prefix = String
	.suffix = String
	.not    = (#Ref Set)
	.and    = (#List (#Ref Set))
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

.not = \(x: Set) Set {
	{.not = (#post x)}
}

.and = \(xs: (#List Set)) Set {
	{.and = (#map xs \(x: Set) (#Ref Set) { (#post x) })}
}
