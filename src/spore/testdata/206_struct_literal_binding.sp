// Bug 2: a standalone struct-literal binding in a body must parse as a
// value. There is no expected type to select the `.S` layout, so the literal
// lowers as an anonymous Struct whose fields are its `.field = value`
// exports; `.x` still reads by name.
.S = (#Struct {.x = String})

.f = \() Unit {
    s = {.x = "a"}
    (#check (#eq s.x "a"))
}

(f)
