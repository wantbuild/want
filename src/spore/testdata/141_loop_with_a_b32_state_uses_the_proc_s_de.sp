.cont = \(x: B32) Bit { (#xor (#eq x 9) 1) }
.step = \(x: B32) B32 { (#add x 1) }
.run = \(x: B32) B32 { (#loop x cont step) }

