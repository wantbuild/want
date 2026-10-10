/// Tests for the bitwise primitives. Each test fails by faulting through
/// `#check`, so a failure reports its source location.

(#test "AND truth table" \() Unit {
    (#check (AND 0 0) 0)
    (#check (AND 0 1) 0)
    (#check (AND 1 0) 0)
    (#check (AND 1 1) 1)
})

(#test "OR truth table" \() Unit {
    (#check (OR 0 0) 0)
    (#check (OR 0 1) 1)
    (#check (OR 1 0) 1)
    (#check (OR 1 1) 1)
})

(#test "XOR truth table" \() Unit {
    (#check (XOR 0 0) 0)
    (#check (XOR 0 1) 1)
    (#check (XOR 1 0) 1)
    (#check (XOR 1 1) 0)
})

(#test "b32AND and b32OR are bitwise" \() Unit {
    (#check (b32AND 12 10) 8)
    (#check (b32OR 12 10) 14)
    (#check (b32AND 1 3) 1)
    (#check (b32OR 1 2) 3)
    (#check (b32AND 6 3) 2)
})
