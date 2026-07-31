#!/usr/bin/env bash
set -euo pipefail

zig build
exec ./zig-out/bin/want "$@"
