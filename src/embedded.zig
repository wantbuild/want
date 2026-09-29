//! embedded exposes the generated payload binaries (src/embedded/, written by
//! the `embedded_bins` step) as module constants. It is rooted at
//! src/embedded.zig so modules rooted in subdirectories (`sys`, `exec`) can
//! @embedFile them without reaching outside their module paths.
pub const want_shim = @embedFile("embedded/want-shim");
pub const want_payload_test = @embedFile("embedded/want-payload-test");
pub const want_wasm_payload_test = @embedFile("embedded/want-wasm-payload-test.wasm");
