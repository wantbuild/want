.s = ["a\nb", `c\nd`, "\x41"]

\Unit {
    (#check (s 0) "a\nb")
    (#check (s 1) `c\nd`)
    (#check (s 2) "A")
}
