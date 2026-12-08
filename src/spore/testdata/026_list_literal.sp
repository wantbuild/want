// #list builds a mycelium List; the element type comes from the literal.
.m = (#list ["ab", "cd"])

\Unit {
    (#check (#listlen m) 2)
    (#check (m 0) "ab")
    (#check (m 1) "cd")
}
