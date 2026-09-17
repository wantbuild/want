(#def Entry (#Product String AnyValue))
(#def NS (#List Entry))

/// getIdx scans the namespace from index i forward for a name match. When i
/// has reached the namespace's length, the entry is past the end and Nothing
/// is returned. Otherwise the entry at i is checked: a match yields Just, and
/// a miss recurses on i+1.
(#def getIdx \{ns: NS, i: B32, name: String} (Maybe AnyValue) {
    (#let {len: (#field (#uncraft ns) 1)}
        (#match (#eq i len) {
            0: (#match (#eq name (#field (#listslot ns i) 0)) {
                    0: (#apply self (#typed (#Product {ns: NS, i: B32, name: String}) {0: ns, 1: (#add i 1), 2: name})),
                    1: {just: (#field (#listslot ns i) 1)},
                }),
            1: {nothing: {}},
        }))
})

/// get returns the value stored at name in the namespace, or Nothing when no
/// entry matches.
(#def get \{ns: NS, name: String} (Maybe AnyValue) {
    (getIdx ns 0 name)
})