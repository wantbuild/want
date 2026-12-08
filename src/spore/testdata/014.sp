// (add a b) performs unsigned modulo-2^32 addition.
.plus = \(a: B32, b: B32) B32 {(#add a b)}

\Unit {
    (#check (plus 1 2) 3)
    (#check (plus 4294967295 1) 0)
    (#check (plus 4294967295 4294967295) 4294967294)
    (#check (plus 2147483648 2147483648) 0)
}
