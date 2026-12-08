.inc = \(x: B32) B32 {(#add x 1)}
.w64 = \(x: B32) B64 {(#concat x x)}
.f = \(x: B32) B64 {(#=> x inc w64)}
