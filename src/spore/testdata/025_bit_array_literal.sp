// An array literal of bits crafts into #Array[#Bit, 8].
.h = \() (#Array #Bit 8) [1, 0, 1, 0, 1, 0, 1, 0]

(#check (h) ((#Array #Bit 8) 85))
