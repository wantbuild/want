// A function-replacement macro expands in expression position.
.Id = (#fnr (v) v)
.f = \() B8 {(Id 42)}

(#check (f) 42)
