a = ["a", "b", "c"]
b = {"a", "b", "c"}

\Unit {
    (#check (#TypeOf a) (#List String))
    (#check (a 0) "a")
    (#check (a 1) "b")
    (#check (a 2) "c")

    (#check (#TypeOf b) (#Product String String String))
    (#check (b 0) "a")
    (#check (b 1) "b")
    (#check (b 2) "c")

    {}
}
