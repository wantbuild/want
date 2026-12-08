// The declared parameters type the table's input and the return annotation
// types its output; tuple keys match the input product {a, b}.
.xor = \(a: #Bit, b: #Bit) #Bit {
  {0, 0} => 0,
  {1, 0} => 1,
  {0, 1} => 1,
  {1, 1} => 0,
}

\Unit {
    (#check (xor 1 0) 1)
    (#check (xor 1 1) 0)
}
