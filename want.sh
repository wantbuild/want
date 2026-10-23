#!/usr/bin/env bash
set -euo pipefail

# Build only the CLI: the bootstrap needs `want`, not the raylib-linked UI, so
# `zig build cli` avoids compiling and linking `want-ui` on every invocation.
# ReleaseSafe: safety checks and stack traces are kept, but the Debug
# build's leak-reporting allocator captures a DWARF stack trace on every
# allocation (amplified by zio's io_uring submissions), which dominated the
# build's spore/mvm work. ReleaseSafe drops that tax while keeping bounds and
# overflow checks; use `-Doptimize=Debug` explicitly when chasing a leak.
zig build cli -Doptimize=ReleaseSafe
exec ./zig-out/bin/want "$@"
