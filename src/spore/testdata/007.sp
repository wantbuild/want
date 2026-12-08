// id is a plain proc (a bare lambda closing over nothing); applying it
// returns its input unchanged.
.id = \(x: B32) B32 {x}

(#check (id 3405691582) 3405691582)
