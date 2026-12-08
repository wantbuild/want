// A struct literal evaluated at compile time folds into the package namespace.
.Platform = (#Struct {.arch = String .n = B32})
.X86 = (Platform {.arch = "x86_64" .n = 7})
.f = \() B32 { X86.n }

(#check (f) 7)
