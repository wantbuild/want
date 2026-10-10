.B8   = (#Array #Bit 8)
.B16  = (#Array #Bit 16)
.B32  = (#Array #Bit 32)
.B64  = (#Array #Bit 64)
.B128 = (#Array #Bit 128)
.B256 = (#Array #Bit 256)

/// AND performs bitwise AND
.AND = \(a: #Bit, b: #Bit) #Bit {
    {0, 0} => 0,
    {1, 0} => 0,
    {0, 1} => 0,
    {1, 1} => 1,
}

/// OR performs OR on two bits
.OR = \(a: #Bit, b: #Bit) #Bit {
    {0, 0} => 0,
    {1, 0} => 1,
    {0, 1} => 1,
    {1, 1} => 1,
}

/// XOR performs XOR on two bits
.XOR = \(a: #Bit, b: #Bit) #Bit {
    {0, 0} => 0,
    {1, 0} => 1,
    {0, 1} => 1,
    {1, 1} => 0,
}

/// b32AND ANDs two B32s bitwise
.b32AND = \(a: B32, b: B32) B32 {
    (#zip a b AND)
}

/// b32OR ORs two B32s bitwise
.b32OR = \(a: B32, b: B32) B32 {
    (#zip a b OR)
}
