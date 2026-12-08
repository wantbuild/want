.select = \(which: B1, ifzero: B32, ifone: B32) B32 {(#match which { 0 => ifzero, 1 => ifone })}

\Unit {
    (#check (select 1 286331153 572662306) 572662306)
    (#check (select 0 286331153 572662306) 286331153)
}
