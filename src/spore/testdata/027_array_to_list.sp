// An [a, b, c] literal compiles into a List(T) under an expected (List T).
.n = ((#List Byte) [1, 2, 3])

\Unit {
    (#check (#listlen n) 3)
    (#check (n 0) 1)
    (#check (n 1) 2)
    (#check (n 2) 3)
}
