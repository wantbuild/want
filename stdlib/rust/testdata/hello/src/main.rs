// Exercises the stdlib/rust smoke target: the pinned toolchain builds it
// against vendored crates, so the itoa dependency and the paste proc macro
// both exercise the hermetic static musl link.

paste::paste! {
    fn [<triple_ answer>]() -> u32 {
        42
    }
}

fn main() {
    let mut buf = itoa::Buffer::new();
    println!("hello {} {}", buf.format(triple_answer()), 2026);
}
