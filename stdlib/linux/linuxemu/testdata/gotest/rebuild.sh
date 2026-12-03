#!/usr/bin/env sh
# Rebuild the checked-in Go guest for linux/riscv64.
#
# The Zig build embeds `go_guest.elf` (see `src/dnu/build.zig`) instead of
# running `go`, so a hermetic build (like the `want` container) needs no Go
# toolchain. Run this after editing main.go and commit the new binary.
set -eu
cd "$(dirname "$0")"
GOOS=linux GOARCH=riscv64 go build -trimpath -ldflags="-s -w" -o go_guest.elf .
