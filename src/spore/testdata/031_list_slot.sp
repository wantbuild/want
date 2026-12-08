// (l i) accesses the i-th Byte of a List[Byte].
.k = \(l: (#List Byte), i: B32) Byte {(l i)}

(#check (k ((#List Byte) [10, 20, 30]) 1) 20)
