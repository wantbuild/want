// An assignment binds a value the body returns.
.f = \() B8 {
    x = (B8 42)
    x
}

(#check (f) 42)
