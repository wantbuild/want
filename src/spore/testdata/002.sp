
// lookup table literal.
bit_identity = {
    0 => 0,
    1 => 1,
}

B32 = (#Array #Bit 32)

// procedure
accessList = \(list: (#List String), idx: B32) String {
    (list idx) // access the list
}

bitToString = {
    0 => "0"
    1 => "1"
}

twoTimes = \(x: B32) B32 (#add x x)

\Unit {
    (#check (#TypeOf bit_identity) (#Proc Bit Bit))
    (#check
        (#TypeOf accessList)
        (#Proc (#Product (#List String) B32) String)
    )
    (#check (#TypeOf bitToString) (#Proc #Bit String))
    (#check (bitToString 0) "0")
    (#check (bitToString 1) "1")

    (#check (twoTimes 6) 12)

    {}
}
