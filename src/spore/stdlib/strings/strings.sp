/// Byte-level string helpers mirroring a subset of Go's strings package.
/// A String is a List of Bytes.

.len = \(s: String) B32 {
	(#listlen s)
}

/// lte reports whether a <= b, by counting i up from 0 until it reaches
/// one of them.
lteFrom = \(a: B32, b: B32, i: B32) Bit {
	(#match (#eq i a) {
		1 => 1,
		0 => (#match (#eq i b) {
			1 => 0,
			0 => (#apply self ((#Product B32 B32 B32) {a, b, (#add i 1)})),
		}),
	})
}

lte = \(a: B32, b: B32) Bit {
	(lteFrom a b 0)
}

/// slice returns s[beg..end).
sliceFrom = \(s: String, i: B32, end: B32, acc: String) String {
	(#match (#eq i end) {
		1 => acc,
		0 => (#apply self ((#Product String B32 B32 String) {s, (#add i 1), end, (#concat acc (#list [(s i)]))})),
	})
}

slice = \(s: String, beg: B32, end: B32) String {
	(sliceFrom s beg end "")
}

/// matchAt reports whether p occurs in s at index k, over n bytes.
matchAt = \(s: String, p: String, k: B32, i: B32, n: B32) Bit {
	(#match (#eq i n) {
		1 => 1,
		0 => (#match (#eq (s (#add k i)) (p i)) {
			1 => (#apply self ((#Product String String B32 B32 B32) {s, p, k, (#add i 1), n})),
			0 => 0,
		}),
	})
}

/// findStart returns the k for which k + n == len(s). It is only called
/// when n <= len(s).
findStart = \(s: String, n: B32, k: B32) B32 {
	(#match (#eq (#add k n) (len s)) {
		1 => k,
		0 => (#apply self ((#Product String B32 B32) {s, n, (#add k 1)})),
	})
}

.hasPrefix = \(s: String, p: String) Bit {
	n = (len p)

	(#match (lte n (len s)) {
		1 => (matchAt s p 0 0 n),
		0 => 0,
	})
}

.hasSuffix = \(s: String, p: String) Bit {
	n = (len p)

	(#match (lte n (len s)) {
		1 => (matchAt s p (findStart s n 0) 0 n),
		0 => 0,
	})
}

containsFrom = \(s: String, p: String, k: B32, n: B32) Bit {
	(#match (lte (#add k n) (len s)) {
		1 => (#match (matchAt s p k 0 n) {
			1 => 1,
			0 => (#apply self ((#Product String String B32 B32) {s, p, (#add k 1), n})),
		}),
		0 => 0,
	})
}

.contains = \(s: String, p: String) Bit {
	(containsFrom s p 0 (len p))
}

indexFrom = \(s: String, p: String, k: B32, n: B32) (Maybe B32) {
	(#match (lte (#add k n) (len s)) {
		1 => (#match (matchAt s p k 0 n) {
			1 => {.just = k},
			0 => (#apply self ((#Product String String B32 B32) {s, p, (#add k 1), n})),
		}),
		0 => {.nothing = {}},
	})
}

/// index returns the first index of p in s, or Nothing when p is absent.
.index = \(s: String, p: String) (Maybe B32) {
	(indexFrom s p 0 (len p))
}

countFrom = \(s: String, p: String, k: B32, n: B32, c: B32) B32 {
	(#match (lte (#add k n) (len s)) {
		1 => (#match (matchAt s p k 0 n) {
			1 => (#apply self ((#Product String String B32 B32 B32) {s, p, (#add k n), n, (#add c 1)})),
			0 => (#apply self ((#Product String String B32 B32 B32) {s, p, (#add k 1), n, c})),
		}),
		0 => c,
	})
}

/// count counts non-overlapping instances of p in s. An empty p counts
/// the insertion points: len(s) + 1.
.count = \(s: String, p: String) B32 {
	n = (len p)

	(#match (#eq n 0) {
		1 => (#add (len s) 1),
		0 => (countFrom s p 0 n 0),
	})
}

splitBytes = \(s: String, i: B32, acc: (#List String)) (#List String) {
	(#match (#eq i (len s)) {
		1 => acc,
		0 => (#apply self ((#Product String B32 (#List String)) {s, (#add i 1), (#concat acc (#list [(#list [(s i)])]))})),
	})
}

splitFrom = \(s: String, sep: String, k: B32, start: B32, n: B32, acc: (#List String)) (#List String) {
	(#match (lte (#add k n) (len s)) {
		1 => (#match (matchAt s sep k 0 n) {
			1 => (#apply self ((#Product String String B32 B32 B32 (#List String)) {s, sep, (#add k n), (#add k n), n, (#concat acc (#list [(slice s start k)]))})),
			0 => (#apply self ((#Product String String B32 B32 B32 (#List String)) {s, sep, (#add k 1), start, n, acc})),
		}),
		0 => (#concat acc (#list [(slice s start (len s))])),
	})
}

/// split slices s around each instance of sep; an empty sep splits into
/// single bytes.
.split = \(s: String, sep: String) (#List String) {
	(#match (#eq (len sep) 0) {
		1 => (splitBytes s 0 []),
		0 => (splitFrom s sep 0 0 (len sep) []),
	})
}

joinFrom = \(parts: (#List String), sep: String, i: B32, n: B32, acc: String) String {
	piece = (parts i)
	next  = (#match (#eq i 0) {
		0 => (#concat (#concat acc sep) piece),
		1 => (#concat acc piece),
	})

	(#match (#eq i n) {
		1 => acc,
		0 => (#apply self ((#Product (#List String) String B32 B32 String) {parts, sep, (#add i 1), n, next})),
	})
}

/// join concatenates the elements of parts with sep between them.
.join = \(parts: (#List String), sep: String) String {
	(joinFrom parts sep 0 (#listlen parts) "")
}

repeatFrom = \(s: String, count: B32, i: B32, acc: String) String {
	(#match (#eq i count) {
		1 => acc,
		0 => (#apply self ((#Product String B32 B32 String) {s, count, (#add i 1), (#concat acc s)})),
	})
}

.repeat = \(s: String, count: B32) String {
	(repeatFrom s count 0 "")
}

.trimPrefix = \(s: String, prefix: String) String {
	(#match (hasPrefix s prefix) {
		1 => (slice s (len prefix) (len s)),
		0 => s,
	})
}

.trimSuffix = \(s: String, suffix: String) String {
	n = (len suffix)

	(#match (hasSuffix s suffix) {
		1 => (slice s 0 (findStart s n 0)),
		0 => s,
	})
}

isSpace = \(b: B8) Bit {
	(#match b {
		32 => 1,
		9  => 1,
		10 => 1,
		13 => 1,
		_  => 0,
	})
}

trimLead = \(s: String, i: B32, n: B32) B32 {
	(#match (#eq i n) {
		1 => i,
		0 => (#match (isSpace (s i)) {
			1 => (#apply self ((#Product String B32 B32) {s, (#add i 1), n})),
			0 => i,
		}),
	})
}

trimTrail = \(s: String, i: B32, n: B32, last: B32) B32 {
	(#match (#eq i n) {
		1 => last,
		0 => (#apply self ((#Product String B32 B32 B32) {s, (#add i 1), n, (#match (isSpace (s i)) {1 => last, 0 => (#add i 1)})})),
	})
}

/// appendByte appends one byte to s.
.appendByte = \(s: String, b: Byte) String {
	(#concat s (#list [b]))
}

appendBytesFrom = \(s: String, bytes: (#Array Byte 8), i: B32, n: B32) String {
	(#match (#eq i n) {
		1 => s,
		0 => (#apply self ((#Product String (#Array Byte 8) B32 B32) {(#concat s (#list [(bytes i)])), bytes, (#add i 1), n})),
	})
}

/// appendB64 appends the 8 little-endian bytes of v to s.
.appendB64 = \(s: String, v: B64) String {
	(appendBytesFrom s (#cast (#Array Byte 8) v) 0 8)
}

appendB32From = \(s: String, bytes: (#Array Byte 4), i: B32, n: B32) String {
	(#match (#eq i n) {
		1 => s,
		0 => (#apply self ((#Product String (#Array Byte 4) B32 B32) {(#concat s (#list [(bytes i)])), bytes, (#add i 1), n})),
	})
}

/// appendB32 appends the 4 little-endian bytes of v to s.
.appendB32 = \(s: String, v: B32) String {
	(appendB32From s (#cast (#Array Byte 4) v) 0 4)
}

/// trimSpace trims leading and trailing ASCII whitespace.
.trimSpace = \(s: String) String {
	start = (trimLead s 0 (len s))
	end   = (trimTrail s 0 (len s) 0)

	(#match (lte end start) {
		1 => "",
		0 => (slice s start end),
	})
}
