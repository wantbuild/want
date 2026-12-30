// #modify works on fields whose value is a List (including a List of cells),
// flushing the runtime list to its canonical cell before SET_FIELD packs it.
.S = (#Struct {
	.name = String
	.args = (#List String)
})

base = (S {
	.name = "cmd"
	.args = ["a", "b"]
})

updated = (#modify base {
	.args = ["c", "d"]
})

\Unit {
	(#check (#eq updated.name "cmd"))
	(#check (#eq (#listslot updated.args 0) "c"))
	(#check (#eq (#listslot updated.args 1) "d"))
	(#check (#eq (#listslot base.args 0) "a"))
	(#check (#eq (#listslot base.args 1) "b"))
}
