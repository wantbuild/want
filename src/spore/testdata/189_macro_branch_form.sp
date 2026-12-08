// 5 is a Number (case 7) and foo is a Symbol (case 3), so Kind returns 1 for
// the numeral and 0 otherwise.
.Kind = (#macro \(x: #AST) #AST {
  (#match (#which x) {
    7 => '(B32 1),
    _ => '(B32 0),
  })
})
.a = (Kind 5)
.b = (Kind foo)

\Unit {
    (#check a 1)
    (#check b 0)
}
