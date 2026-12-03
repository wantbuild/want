/// Exercises the strings helpers. Failures fault through `#check`.

(#test "len counts bytes" \() Unit {
	(#check (len "") 0)

	(#check (len "abc") 3)
})

(#test "hasPrefix" \() Unit {
	(#check (hasPrefix "hello" "he"))

	(#check (hasPrefix "hello" "hello"))

	(#check (hasPrefix "hello" ""))

	(#check (hasPrefix "hello" "lo") 0)

	(#check (hasPrefix "he" "hello") 0)
})

(#test "hasSuffix" \() Unit {
	(#check (hasSuffix "hello" "lo"))

	(#check (hasSuffix "hello" "hello"))

	(#check (hasSuffix "hello" ""))

	(#check (hasSuffix "hello" "he") 0)

	(#check (hasSuffix "lo" "hello") 0)
})

(#test "contains" \() Unit {
	(#check (contains "hello world" "o w"))

	(#check (contains "hello" ""))

	(#check (contains "" ""))

	(#check (contains "hello" "hello"))

	(#check (contains "hello" "ol") 0)

	(#check (contains "" "a") 0)
})

(#test "index" \() Unit {
	v = (index "hello" "ll")

	(#check (#which v) 1)

	(#check (v 1) 2)
	w = (index "hello" "zz")

	(#check (#which w) 0)
	x = (index "abc" "")

	(#check (x 1) 0)
})

(#test "count" \() Unit {
	(#check (count "cheese" "e") 3)

	(#check (count "aaaa" "aa") 2)

	(#check (count "abc" "") 4)

	(#check (count "abc" "d") 0)
})

(#test "split and join round-trip" \() Unit {
	(#check (join (split "a,b,c" ",") ",") "a,b,c")

	(#check (join (split "a,,c" ",") ",") "a,,c")

	(#check (join (split ",a," ",") ",") ",a,")

	(#check (#eq (#listslot (split "a,b,c" ",") 1) "b"))

	(#check (#eq (#listslot (split "a," ",") 1) ""))

	(#check (join (split "" ",") ",") "")
})

(#test "split with an empty separator splits bytes" \() Unit {
	(#check (join (split "abc" "") ",") "a,b,c")

	(#check (join (split "" "") ",") "")
})

(#test "join concatenates" \() Unit {
	(#check (join ["a", "b", "c"] "-") "a-b-c")

	(#check (join ["a"] "-") "a")

	(#check (join [] "-") "")

	(#check (join ["", ""] "-") "-")
})

(#test "repeat" \() Unit {
	(#check (repeat "ab" 3) "ababab")

	(#check (repeat "x" 0) "")

	(#check (repeat "" 5) "")
})

(#test "trimPrefix and trimSuffix" \() Unit {
	(#check (trimPrefix "foobar" "foo") "bar")

	(#check (trimPrefix "foobar" "bar") "foobar")

	(#check (trimPrefix "foo" "foobar") "foo")

	(#check (trimSuffix "foobar" "bar") "foo")

	(#check (trimSuffix "foobar" "foo") "foobar")

	(#check (trimSuffix "bar" "foobar") "bar")
})

(#test "trimSpace" \() Unit {
	(#check (trimSpace "  hi  ") "hi")

	(#check (trimSpace "hi") "hi")

	(#check (trimSpace "") "")

	(#check (trimSpace "   ") "")

	(#check (trimSpace `
 hi
`) "hi")
})

(#test "appendB32 and appendB64 append little-endian bytes" \() Unit {
	b64 = (appendB64 "" (B64 1))

	(#check (len b64) 8)
	(#check (b64 0) (B8 1))
	(#check (b64 1) (B8 0))

	b32 = (appendB32 "" (B32 258))

	(#check (len b32) 4)
	(#check (b32 0) (B8 2))
	(#check (b32 1) (B8 1))
})
