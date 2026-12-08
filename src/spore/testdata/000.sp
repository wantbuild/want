a = "hello world"
b = a
c = b
d = c

\Unit {
    // 1 arg form of check
    (#check (#eq a "hello world"))
    // 2 arg form of check
    (#check a "hello world")

    // variables resolve
    (#check a a)
    (#check a d)
}
