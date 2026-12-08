.cont = \(y: B8) Bit { (#xor (#eq y 5) 1) }
.step = \(y: B8) B8 { (#match y { 3 => 4, 4 => 5 }) }
.run = \(x: B8) B8 { (#loop x cont step) }

