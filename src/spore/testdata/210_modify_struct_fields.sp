// #modify overrides selected fields of a #Struct value and leaves the rest
// untouched.
.MyStruct = (#Struct {
	.field1 = String
	.field2 = String
})

value = (MyStruct {
	.field1 = "abc"
	.field2 = "123"
})

value2 = (#modify value {
	.field2 = "456"
})

value3 = (#modify value {
	suffix = "xyz"
	.field1 = suffix
	.field2 = "789"
})

\Unit {
	(#check (#eq value2.field1 "abc"))
	(#check (#eq value2.field2 "456"))
	(#check (#eq value.field1 "abc"))
	(#check (#eq value.field2 "123"))
	(#check (#eq value3.field1 "xyz"))
	(#check (#eq value3.field2 "789"))
}
