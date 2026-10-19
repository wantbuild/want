// Exercises build-script compilation and execution: cargo links this as a
// host executable and runs it before compiling the crate, so the smoke target
// covers the static musl link for build scripts as well as for binaries.
fn main() {
    println!("cargo:rerun-if-changed=build.rs");
}
