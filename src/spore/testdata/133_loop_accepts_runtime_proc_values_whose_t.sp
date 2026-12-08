.cont = \(y: B8) Bit { (#xor (#eq y 5) 1) }
.step = \(y: B8) B8 { (#match y { 3 => 4, 4 => 5 }) }
.runp = \(x: B8, s: (#Proc B8 Bit), t: (#Proc B8 B8)) B8 { (#loop x s t) }
.run2 = \(x: B8) B8 { (runp x cont step) }

