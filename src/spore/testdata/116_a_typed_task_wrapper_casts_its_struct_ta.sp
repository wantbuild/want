.FileTask = (#Struct {.urls  = (#List String) .hash  = B256 .algo  = String})
.mkTask = \(op : String, input : AnyValue) (#Struct {.op_name  = String .input  = AnyValue}) { {.op_name  = op .input  = input} }
.f = \(task : FileTask) AnyValue {(#anyValue (#cast (#Product String AnyValue) (mkTask "download.file" (#anyValue (#cast (#Product (#List String) B256 String) task)))))}
