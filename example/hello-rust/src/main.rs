// The example binary: the pinned rust toolchain builds it in a hermetic
// container from vendored crates and links it statically against musl.
fn main() {
    let mut buf = itoa::Buffer::new();
    println!("hello from rust {}", buf.format(2026u32));
}
