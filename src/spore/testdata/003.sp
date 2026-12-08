bits = (#import "core:bits")

/// lazys can be defined without using {}, with just a single expression.
lazy = \B32 (bits.b32AND 123 456)

// lazy as the unbound expression so it will be evaluated
lazy
