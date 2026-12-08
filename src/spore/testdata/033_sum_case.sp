// (x idx) reads the idx-th case of a Sum; (x) is WHICH.
.S = (#Sum B1 B8)
.s = ((#Sum B1 B8) 1: 7)
.f = \(x: S) B8 {(x 1)}
.g = \(x: S) B32 {(x)}

\Unit {
    (#check (f s) 7)
    (#check (g s) 1)
}
