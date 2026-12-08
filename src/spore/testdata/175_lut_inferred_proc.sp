// With no expected type, a table's natural type is Proc[Product[Bit,Bit], Bit].
.and = {
  {0, 0} => 0,
  {1, 0} => 0,
  {0, 1} => 0,
  {1, 1} => 1,
}

\Unit {
    (#check (and 1 1) 1)
    (#check (and 1 0) 0)
}
