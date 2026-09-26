#!/usr/bin/env bash
set -euo pipefail

# Build only the CLI: the bootstrap needs `want`, not the raylib-linked UI, so
# `zig build cli` avoids compiling and linking `want-ui` on every invocation.
zig build cli
exec ./zig-out/bin/want "$@"
