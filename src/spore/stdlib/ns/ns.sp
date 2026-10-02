.Entry = (#Product String AnyValue)
.NS    = (#List Entry)

.len = \(ns: NS) B32 {
    ((#uncraft ns) 1)
}

/// getIdx scans the namespace from index i forward for a name match. When i
/// has reached the namespace's length, the entry is past the end and Nothing
/// is returned. Otherwise the entry at i is checked: a match yields Just, and
/// a miss recurses on i+1.
getIdx = \(ns: NS, i: B32, name: String) (Maybe AnyValue) {
    l = ((#uncraft ns) 1)

    (#match (#eq i l) {
        0 => (#match (#eq name ((#listslot ns i) 0)) {
            0 => (#apply self ((#Product NS B32 String) {ns, (#add i 1), name})),
            1 => {.just = ((#listslot ns i) 1)},
        }),
        1 => {.nothing = {}},
    })
}

/// get returns the value stored at name in the namespace, or Nothing when no
/// entry matches.
.get = \(ns: NS, name: String) (Maybe AnyValue) {
    (getIdx ns 0 name)
}

/// mkEntry builds one namespace entry: the name and the erased value. A
/// concrete value passed as `value` is erased into a real AnyValue cell at
/// the call, so entries can carry any statically-typed value.
.mkEntry = \(name: String, value: AnyValue) Entry {
    {name, value}
}
