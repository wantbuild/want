
Set = (#TaggedUnion {
    unit : String
    prefix : String
    suffix : String
})

unit = \{x: String} Set {
    {unit : x}
}

prefix = \{x: String} Set {
    {prefix : x}
}
