// Destructuring #match patterns: TaggedUnion cases, Struct fields, positional
// products, and array/list elements. `'name` binds the matched value; a bare
// symbol pins (matches when the value equals that symbol's current value).
.M = (#TaggedUnion {.nothing = Unit .just = B32})
.S = (#Struct {.x = B32 .y = B32})
.P = (#Product B32 B32)
.A = (#Array B32 3)
.L = (#List B32)

// A TaggedUnion arm matches its named case and binds the payload; arms are
// tried in order, so the constant guard wins over the general binding.
.maybeVal = \(m: M) B32 {
	(#match m {
		{.just = 0}    => 100,
		{.just = 'x}   => x,
		{.nothing = _} => 0,
		_              => 0,
	})
}

// A Struct arm binds the named fields (order-independent).
.sumStruct = \(s: S) B32 {
	(#match s {
		{.y = 'b .x = 'a} => (#add a b),
	})
}

// A positional product pattern binds fields in declaration order.
.posProduct = \(p: P) B32 {
	(#match p {
		{'a, 'b} => (#add a b),
		{}       => 0,
	})
}

// A bare symbol pins against an in-scope value instead of binding.
.pinProduct = \(p: P, x: B32) B32 {
	(#match p {
		{x, 'b} => b,
		_       => 99,
	})
}

// An array pattern binds elements; the length must match the array's.
.firstArray = \(a: A) B32 {
	(#match a {
		['x, _, _] => x,
	})
}

// A list pattern matches exactly its length, so `[]` and `['x, 'y]` differ.
.sumList = \(l: L) B32 {
	(#match l {
		[]         => 0,
		['x]       => x,
		['x, 'y]   => (#add x y),
		_          => 99,
	})
}

// Constant and pin sub-guards compose with the length/case gates; the
// payload/order extraction is only evaluated once the length or case matches.
.guardList = \(l: L, k: B32) B32 {
	(#match l {
		[0, 'v] => v,
		[k, 'v] => (#add v 1),
		_       => 99,
	})
}

.guardArray = \(a: A) B32 {
	(#match a {
		[0, _, _] => 1,
		_         => 0,
	})
}

// A string literal matches by its bytes; `_` is the catch-all.
.strName = \(s: String) B32 {
	(#match s {
		"windows" => 1,
		_         => 0,
	})
}

\Unit {
	(#check (maybeVal {.just = 5}) 5)
	(#check (maybeVal {.just = 0}) 100)
	(#check (maybeVal {.nothing = {}}) 0)
	(#check (sumStruct {.x = 3 .y = 4}) 7)
	(#check (posProduct {3, 4}) 7)
	(#check (pinProduct {3, 7} 3) 7)
	(#check (pinProduct {3, 7} 4) 99)
	(#check (firstArray ((#Array B32 3) [8, 9, 10])) 8)
	(#check (sumList []) 0)
	(#check (sumList [4]) 4)
	(#check (sumList [4, 5]) 9)
	(#check (sumList [4, 5, 6]) 99)
	(#check (guardList [0, 7] 3) 7)
	(#check (guardList [3, 7] 3) 8)
	(#check (guardList [3, 7] 4) 99)
	(#check (guardList [0] 3) 99)
	(#check (guardArray ((#Array B32 3) [0, 1, 2])) 1)
	(#check (guardArray ((#Array B32 3) [1, 2, 3])) 0)
	(#check (strName "windows") 1)
	(#check (strName "linux") 0)
}
