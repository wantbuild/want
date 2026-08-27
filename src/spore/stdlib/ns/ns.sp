(def Entry (Product String AnyValue))
(def NS (List Entry))

/// get returns the value stored at name in the namespace. The lookup covers
/// entries 0..3 (the fixed capacity of a build Ctx: stdin, stdout, stderr,
/// sys). Each pair is selected by a cond/condNot carry so exactly one cell is
/// defined at every unite; the top level picks the pair containing the match.
(def get \{ns: NS, name: String} AnyValue {
    (#anyValue (#typed (Product) {}))
})
