.f = \(xs: (#Array B32 3), k: B32) (#Array B32 3) { (#map xs \(x: B32) B32 { (#add x k) }) }

