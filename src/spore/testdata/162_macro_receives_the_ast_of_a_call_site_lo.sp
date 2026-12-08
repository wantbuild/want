.Id = (#macro \(x: #AST) #AST { x })
.f = \() B32 {
  a = (B32 9)
  (Id a)
}

