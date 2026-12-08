.tri = \(x: B8) B8 {(#match x { 0 => 10, 1 => 20, 2 => 30 })}

\Unit {
    (#check (tri 0) 10)
    (#check (tri 1) 20)
    (#check (tri 2) 30)
}
