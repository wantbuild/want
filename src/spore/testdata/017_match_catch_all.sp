// `_` matches any input that an earlier key did not.
.f = \(x: B8) B8 { (#match x { 0 => 10, _ => 20 }) }

\Unit {
    (#check (f 0) 10)
    (#check (f 3) 20)
}
