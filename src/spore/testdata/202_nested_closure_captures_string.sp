// Bug 4a: a nested #filter predicate captures an enclosing String (a Ref).
// The intermediate lambda references nothing itself, so it must still carry
// the capture for the nested lambda to close over it.
.outer = \(k: String) (#Closure (#List String) (#List String) String) {
    \(xs: (#List String)) (#List String) { (#filter xs \(s: String) Bit { (#eq s k) }) }
}
.f = \(u: Unit) (#List String) { ((outer "a") ((#List String) ["a", "b"])) }
