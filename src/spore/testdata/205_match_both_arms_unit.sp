// Bug 1: a #match whose arms are both Unit -- an empty `{}` and a
// Unit-returning call/apply -- must unify, not report UniteMismatch. The
// trailing call runs the match so the lowering is exercised at runtime too.
.MaybeB = (Maybe B32)
.del = \(x: B32) Unit { {} }

.f = \(m: (Maybe B32)) Unit {
    _ = (#match (#which m) {
        1 => (del (m 1)),
        0 => {},
    })

    {}
}

(f {.just = 5})
