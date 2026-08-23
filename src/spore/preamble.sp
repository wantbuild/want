// Standard preamble for spore compilations.
// Defines built-in symbols available in every spore program.

// TYPES BEGIN
(def List !List)
(def Array !Array)
(def Product !Product)
(def Sum !Sum)

/// Lazy defines a Lazy type
(def Lazy !Lazy)

/// Proc defines a Proc type
(def Proc !Proc)

(def Byte (!Array Bit 8))
(def String (!List Byte))

// TYPES END

(def lazy !lazy)
