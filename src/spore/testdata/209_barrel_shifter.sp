// The bits package's barrel shifter and rotate: shifts away from zero (shaz)
// and into zero (shiz), and rotations away from (rotaz) and into (rotiz) zero,
// all by a variable amount.
bits = (#import "core:bits")

\Unit {
	(#check (bits.b64shiz (B64 128) 3) (B64 16))
	(#check (bits.b64shiz (B64 18446744073709551615) 63) (B64 1))
	(#check (bits.b64shiz (B64 42) 0) (B64 42))
	(#check (bits.b64shaz (B64 1) 3) (B64 8))
	(#check (bits.b64shaz (B64 1) 63) (B64 9223372036854775808))
	(#check (bits.b32shiz (B32 64) 2) (B32 16))
	(#check (bits.b32shiz (B32 4294967295) 31) (B32 1))
	(#check (bits.b32shaz (B32 1) 4) (B32 16))
	(#check (bits.b32shaz (B32 1) 0) (B32 1))
	(#check (bits.b32rotiz (B32 1) 1) (B32 2147483648))
	(#check (bits.b32rotaz (B32 2147483648) 1) (B32 1))
	(#check (bits.b32rotiz (B32 2147483649) 4) (B32 402653184))
	(#check (bits.b32rotiz (B32 42) 0) (B32 42))
	(#check (bits.b64rotiz (B64 1) 1) (B64 9223372036854775808))
	(#check (bits.b64rotaz (B64 9223372036854775808) 1) (B64 1))
}
