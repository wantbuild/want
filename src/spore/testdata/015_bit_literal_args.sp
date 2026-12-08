// The literal 1 is emitted as the leaf Bit the #Bit parameter declares.
.and = \(a: #Bit, b: #Bit) #Bit {
    {0, 0} => 0,
    {1, 0} => 0,
    {0, 1} => 0,
    {1, 1} => 1,
}
.f = \(a: #Bit, b: #Bit) #Bit {(and a 1)}

\Unit {
    (#check (f 0 0) 0)
    (#check (f 1 0) 1)
}
