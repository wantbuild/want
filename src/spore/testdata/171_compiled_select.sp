.select = \(which: B1, ifzero: B32, ifone: B32) B32 {(#unite (#cond which ifzero) (#condNot which ifone))}

\Unit {
    (#check (select 1 286331153 572662306) 286331153)
    (#check (select 0 286331153 572662306) 572662306)
}
