(def Entry (Product String AnyValue))
(def NS (List Entry))

/// get returns the value stored at name in the namespace. The lookup covers
/// entries 0..3 (the fixed capacity of a build Ctx: stdin, stdout, stderr,
/// sys). Each pair is selected by a cond/condNot carry so exactly one cell is
/// defined at every unite; the top level picks the pair containing the match.
(def get \{ns: NS, name: String} AnyValue {
    (unite (concat
        (condNot (eq (concat
            (eq name (field (listslot ns 0) 0))
            (eq name (field (listslot ns 1) 0))
        ) 0)
            (unite (concat
                (cond (eq name (field (listslot ns 0) 0)) (field (listslot ns 0) 1))
                (condNot (eq name (field (listslot ns 0) 0))
                    (cond (eq name (field (listslot ns 1) 0)) (field (listslot ns 1) 1)))
            )))
        (cond (eq (concat
            (eq name (field (listslot ns 0) 0))
            (eq name (field (listslot ns 1) 0))
        ) 0)
            (unite (concat
                (cond (eq name (field (listslot ns 2) 0)) (field (listslot ns 2) 1))
                (condNot (eq name (field (listslot ns 2) 0))
                    (cond (eq name (field (listslot ns 3) 0)) (field (listslot ns 3) 1)))
            )))
    ))
})
