// Standard preamble for spore compilations.
// Defines built-in symbols available in every spore program.

// Directives
(def def #def)
(def import #import)
(def main #main)
(def test #test)
(def macro #macro)

// Body forms
(def let #let)
(def match #match)
(def concat #concat)

// Value forms
(def eq #eq)
(def add #add)
(def field #field)
(def listslot #listslot)
(def list #list)
(def typed #typed)
(def uncraft #uncraft)
(def which #which)

// Core primitives
(def eval #eval)
(def apply #apply)
(def const #const)
(def interact #interact)
(def post #post)
(def load #load)
(def panic #panic)
(def unwrapAnyValue #unwrapAnyValue)
(def proc #proc)
(def closure #closure)

// TYPES BEGIN
(def List #List)
(def Array #Array)
(def Product #Product)
(def Sum #Sum)
(def Distinct #Distinct)
(def Struct #Struct)
(def TaggedUnion #TaggedUnion)
(def Bit #Bit)

/// Lazy defines a Lazy type
(def Lazy #Lazy)

/// Proc defines a Proc type
(def Proc #Proc)

/// Port defines a Port type with motor M and sensor S.
(def Port #Port)

(def Byte (Array #Bit 8))
(def B256 (Array #Bit 256))
(def String (List Byte))
(def Unit (Product))
(def Empty (Sum))

/// StructField names one field of a Struct: its name and its index within the
/// underlying Product.
(def StructField (Product String Byte))

/// StructDesc records, in field order, each field's name and its index in the
/// Struct's base Product type.
(def StructDesc (List StructField))

/// SumCase names one case of a TaggedUnion: its name and its index within the
/// underlying Sum.
(def SumCase (Product String Byte))

/// SumInfo records, in case order, each case's name and its index in the
/// TaggedUnion's base Sum type.
(def SumInfo (List SumCase))

(def Maybe (#macro {elem} (Sum elem Unit)))

// TYPES END

(def lazy #lazy)
