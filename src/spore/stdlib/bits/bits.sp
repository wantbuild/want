.B8   = (#Array #Bit 8)
.B16  = (#Array #Bit 16)
.B32  = (#Array #Bit 32)
.B64  = (#Array #Bit 64)
.B128 = (#Array #Bit 128)
.B256 = (#Array #Bit 256)

/// AND performs bitwise AND
.AND = \(a: #Bit, b: #Bit) #Bit {
	{0, 0} => 0,
	{1, 0} => 0,
	{0, 1} => 0,
	{1, 1} => 1,
}

/// OR performs OR on two bits
.OR = \(a: #Bit, b: #Bit) #Bit {
	{0, 0} => 0,
	{1, 0} => 1,
	{0, 1} => 1,
	{1, 1} => 1,
}

/// XOR performs XOR on two bits
.XOR = \(a: #Bit, b: #Bit) #Bit {
	{0, 0} => 0,
	{1, 0} => 1,
	{0, 1} => 1,
	{1, 1} => 0,
}

/// b32AND ANDs two B32s bitwise
.b32AND = \(a: B32, b: B32) B32 {
	(#zip a b AND)
}

/// b32OR ORs two B32s bitwise
.b32OR = \(a: B32, b: B32) B32 {
	(#zip a b OR)
}

/// SP32 and SP64 are the barrel shifter's loop state: the value, the shift
/// amount, the output bit being placed, and the partial result.
SP32 = (#Product B32 B32 B32 B32)
SP64 = (#Product B64 B32 B32 B64)

// The loop procs are named rather than inline: `#loop` takes a Proc operand,
// and a named lambda is unambiguously one.
cont32 = \(s: SP32) Bit {(#xor (#eq (#add (s 2) (s 1)) 32) 1)}
cont64 = \(s: SP64) Bit {(#xor (#eq (#add (s 2) (s 1)) 64) 1)}

stepS32 = \(s: SP32) SP32 {
	(SP32 {(s 0), (s 1), (#add (s 2) 1), ((s 3) (s 2) ((s 0) (#add (s 2) (s 1))))})
}
stepS64 = \(s: SP64) SP64 {
	(SP64 {(s 0), (s 1), (#add (s 2) 1), ((s 3) (s 2) ((s 0) (#add (s 2) (s 1))))})
}
stepL32 = \(s: SP32) SP32 {
	(SP32 {(s 0), (s 1), (#add (s 2) 1), ((s 3) (#add (s 2) (s 1)) ((s 0) (s 2)))})
}
stepL64 = \(s: SP64) SP64 {
	(SP64 {(s 0), (s 1), (#add (s 2) 1), ((s 3) (#add (s 2) (s 1)) ((s 0) (s 2)))})
}

/// b32shiz shifts `x` into zero by `n` bits, zero-filling the top. It walks the
/// output once, placing `x[i+n]` until `i+n` reaches the width; the bits above
/// the shift stay zero. `n` is a shift amount in `0 <= n < 32`.
.b32shiz = \(x: B32, n: B32) B32 {
	((#loop (SP32 {x, n, 0, (B32 0)}) cont32 stepS32) 3)
}

/// b32shaz shifts `x` away from zero by `n` bits, zero-filling the bottom. `n` is a shift
/// amount in `0 <= n < 32`.
.b32shaz = \(x: B32, n: B32) B32 {
	((#loop (SP32 {x, n, 0, (B32 0)}) cont32 stepL32) 3)
}

/// b64shiz shifts `x` into zero by `n` bits, zero-filling the top. `n` is a shift
/// amount in `0 <= n < 64`.
.b64shiz = \(x: B64, n: B32) B64 {
	((#loop (SP64 {x, n, 0, (B64 0)}) cont64 stepS64) 3)
}

/// b64shaz shifts `x` away from zero by `n` bits, zero-filling the bottom. `n` is a shift
/// amount in `0 <= n < 64`.
.b64shaz = \(x: B64, n: B32) B64 {
	((#loop (SP64 {x, n, 0, (B64 0)}) cont64 stepL64) 3)
}

/// b32rotiz rotates `x` into zero (towards the low bit) by `n` bits, wrapping
/// the bits that fall off the bottom to the top. `n` is in `0 <= n < 32`.
.b32rotiz = \(x: B32, n: B32) B32 {
	m = (#add (B32 32) (#add (#xor n (B32 4294967295)) (B32 1)))

	(#xor (b32shiz x n) (b32shaz x m))
}

/// b32rotaz rotates `x` away from zero (towards the high bit) by `n` bits,
/// wrapping the bits that fall off the top to the bottom. `n` is in `0 <= n < 32`.
.b32rotaz = \(x: B32, n: B32) B32 {
	m = (#add (B32 32) (#add (#xor n (B32 4294967295)) (B32 1)))

	(#xor (b32shaz x n) (b32shiz x m))
}

/// b64rotiz rotates `x` into zero by `n` bits. `n` is in `0 <= n < 64`.
.b64rotiz = \(x: B64, n: B32) B64 {
	m = (#add (B32 64) (#add (#xor n (B32 4294967295)) (B32 1)))

	(#xor (b64shiz x n) (b64shaz x m))
}

/// b64rotaz rotates `x` away from zero by `n` bits. `n` is in `0 <= n < 64`.
.b64rotaz = \(x: B64, n: B32) B64 {
	m = (#add (B32 64) (#add (#xor n (B32 4294967295)) (B32 1)))

	(#xor (b64shaz x n) (b64shiz x m))
}
