// Nested #match patterns: a TaggedUnion case whose payload is itself a
// TaggedUnion. The inner case is only inspected when the outer case is
// active (the composed guard short-circuits). `'name` binds.
.Maybe = (#TaggedUnion {.nothing = Unit .just = B32})
.Nested = (#TaggedUnion {.wrap = Maybe .plain = B32})

.get = \(m: Maybe) B32 {
	(#match m {
		{.just = 'v}   => v,
		{.nothing = _} => 0,
		_              => 0,
	})
}

.unwrap = \(n: Nested) B32 {
	(#match n {
		{.wrap = {.just = 'v}}   => v,
		{.wrap = {.nothing = _}} => 0,
		{.plain = 'v}            => v,
		_                        => 0,
	})
}

\Unit {
	(#check (get {.just = 7}) 7)
	(#check (get {.nothing = {}}) 0)
	(#check (unwrap {.wrap = {.just = 9}}) 9)
	(#check (unwrap {.wrap = {.nothing = {}}}) 0)
	(#check (unwrap {.plain = 3}) 3)
}
