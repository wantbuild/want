.Mount = (#Struct {.dst = String .src = B8})
.mkMount = \(d : String) Mount { {.dst = d .src = 1} }
.f = \() (#Product (#List Mount)) {((#Product (#List Mount)) {[(mkMount "/a"), (mkMount "/b")],})}
