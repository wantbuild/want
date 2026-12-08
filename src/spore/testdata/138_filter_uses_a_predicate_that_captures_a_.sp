.keep = \(xs: (#List B32), k: B32) (#List B32) { (#filter xs \(x: B32) Bit { (#eq x k) }) }
.f = \(u: Unit) (#List B32) { (keep ((#List B32) (#list [(B32 1), (B32 2), (B32 2), (B32 3)])) 2) }

