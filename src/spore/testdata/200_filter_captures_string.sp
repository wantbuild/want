// Bug 4a: a #filter predicate that captures a String (a Ref).
.keep = \(xs: (#List String), k: String) (#List String) { (#filter xs \(s: String) Bit { (#eq s k) }) }
.f = \(u: Unit) (#List String) { (keep ((#List String) (#list [(String "a"), (String "b")])) "a") }
