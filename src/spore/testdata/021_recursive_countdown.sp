// countdown decrements by recursing via the `self` op until the base arm.
.countdown = \(n: B8) B8 {
    (#match n {
        0 => 250,
        1 => (#apply self (B8 0)),
        2 => (#apply self (B8 1)),
        3 => (#apply self (B8 2)),
    })
}

\Unit {
    (#check (countdown 0) 250)
    (#check (countdown 1) 250)
    (#check (countdown 2) 250)
    (#check (countdown 3) 250)
}
