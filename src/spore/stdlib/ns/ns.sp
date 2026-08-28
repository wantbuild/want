(def Entry (Product String AnyValue))
(def NS (List Entry))

/// get returns the value stored at name in the namespace.
(def get \{ns: NS, name: String} AnyValue {
    // TODO
    (#anyValue (#typed (Product) {}) )
})
