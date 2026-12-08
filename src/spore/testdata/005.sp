// The package entry is the unassigned expression; calling a proc here runs it.
.f = \() B8 {7}

(#check (f) 7)
