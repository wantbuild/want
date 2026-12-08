.f = \(k: B32) B32 {
  stop = \(x: B32) Bit { (#xor (#eq x k) 1) }
  step = \(x: B32) B32 { (#add x 1) }
  (#loop (B32 0) stop step)
}

