#!/usr/bin/env bash
set -euo pipefail

# Build only the CLI: the bootstrap needs `want`, not the raylib-linked UI, so
# `zig build cli` avoids compiling and linking `want-ui` on every invocation.
# Debug mode: stack traces, safety checks, and the leak-reporting allocator are
# worth far more than build speed while the build system is being brought up.
zig build cli -Doptimize=Debug
exec ./zig-out/bin/want "$@"
