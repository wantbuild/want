// An assignment binds a parameter for later statements.
.f = \(a: B8) B8 {
    x = a
    x
}

(#check (f 7) 7)
