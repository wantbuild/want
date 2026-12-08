// A Product field typed (List String) compiles [..] into a List; a B8 field
// accepts a small integer.
.f = \() (#Product (#List String) B8) {((#Product (#List String) B8) {["hi", "yo"], 42})}
