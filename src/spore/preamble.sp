// Standard preamble for spore compilations.
// Defines built-in symbols available in every spore program.

// Directives
(def def #def)
(def defn #defn)
(def import #import)
(def main #main)
(def macro #macro)

// Body forms
(def let #let)
(def match #match)
(def cond #cond)
(def condNot #condNot)
(def concat #concat)
(def unite #unite)
(def xor #xor)

// Value forms
(def eq #eq)
(def field #field)
(def listslot #listslot)
(def typed #typed)

// Core primitives
(def eval #eval)
(def apply #apply)
(def const #const)
(def interact #interact)
(def post #post)
(def load #load)
(def proc #proc)
(def closure #closure)

// TYPES BEGIN
(def List #List)
(def Array #Array)
(def Product #Product)
(def Sum #Sum)
(def Distinct #Distinct)
(def Bit #Bit)

/// Lazy defines a Lazy type
(def Lazy #Lazy)

/// Proc defines a Proc type
(def Proc #Proc)

/// Port defines a Port type with motor M and sensor S.
(def Port #Port)

(def Byte (Array #Bit 8))
(def String (List Byte))
(def Unit (Product))
(def Empty (Sum))

// (def Maybe (#macro {elem} (Sum elem Unit)))
(def Maybe (#macro {elem} (Sum elem Unit)))

// TYPES END

(def lazy #lazy)
