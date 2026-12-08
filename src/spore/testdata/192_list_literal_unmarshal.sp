.n = ["a", "b", "c"]

\Unit {
    (#check (#listlen n) 3)
    (#check (n 0) "a")
    (#check (n 1) "b")
    (#check (n 2) "c")
}
