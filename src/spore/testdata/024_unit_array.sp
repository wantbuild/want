// A B8 value crafted into a single-cell Array[B8, 1].
.B8 = (#Array #Bit 8)
.g = \(x: B8) (#Array B8 1) ((#Array B8 1) x)

\Unit {
    (#check (#TypeOf (g 7)) (#Array B8 1))
    (#check ((g 7) 0) 7)
}
