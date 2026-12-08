// #zip applies a proc pairwise over two equal-length arrays:
// 0b1100 & 0b1010 = 0b1000.
.and = {
  {0, 0} => 0,
  {1, 0} => 0,
  {0, 1} => 0,
  {1, 1} => 1,
}
.f = \(a: B32, b: B32) B32 { (#zip a b and) }

(#check (f 12 10) 8)
