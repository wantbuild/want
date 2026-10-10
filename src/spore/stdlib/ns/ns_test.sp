/// Tests for the namespace helpers. A namespace is a List of
/// (String, AnyValue) entries. Each test fails by faulting through `#check`.

(#test "ns len counts entries" \() Unit {
    ns = (#list [(mkEntry "a" (#anyValue (B32 1)))])
    (#check (len ns) 1)
})

(#test "ns.get finds an entry" \() Unit {
    ns = (#list [
        (mkEntry "a" (#anyValue (B32 1))),
        (mkEntry "b" (#anyValue (B32 2))),
    ])
    v = (get ns "b")
    (#check (#which v) 1)
    (#check (#unwrapAnyValue B32 (v 1)) 2)
})

(#test "ns.get misses an entry" \() Unit {
    ns = (#list [(mkEntry "a" (#anyValue (B32 1)))])
    v = (get ns "zz")
    (#check (#which v) 0)
})
