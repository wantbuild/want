// Chained assignments thread values through the current scope.
.f = \(a: B8) B8 {
    x = a
    y = x
    y
}

(#check (f 9) 9)
