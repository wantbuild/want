#!/usr/bin/env bash
# sp_build_test.sh exercises the `want sp run` codepath against test spore
# modules and asserts that the returned AnyValue is pretty-printed to stdout,
# for both the ok and err (Failure) results.
set -euo pipefail

repo_root="${0%/*}"
repo_root="$(cd "$repo_root" && pwd)"

binary="$repo_root/zig-out/bin/want"
if [[ ! -x "$binary" ]]; then
    echo "want binary not found; run 'zig build' first" >&2
    exit 1
fi

# Run inside a scratch dir so the worktree snapshot stays small (the module is
# resolved relative to it) -- the wantfs index must not be polluted by the whole
# repo.
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' exit

cp "$repo_root/test/sp/answer.sp" "$tmp_dir/answer.sp"
cp "$repo_root/test/sp/greet.sp" "$tmp_dir/greet.sp"
cp "$repo_root/test/sp/fail.sp" "$tmp_dir/fail.sp"
cd "$tmp_dir"

# run_ok runs `want sp run` and asserts stdout exactly equals `expected`.
run_ok() {
    local module="$1"
    local expected="$2"
    local got
    got="$("$binary" sp run "$module" 2>/dev/null)"
    if [[ $? -ne 0 ]]; then
        echo "want sp run $module failed" >&2
        exit 1
    fi
    if [[ "$got" != "$expected" ]]; then
        echo "unexpected stdout for $module: got '$got', want '$expected'" >&2
        exit 1
    fi
}

# run_err runs `want sp run`, ignores exit status, and asserts stdout contains
# the expected error code string (the Failure's `code` field).
run_err() {
    local module="$1"
    local expect_code="$2"
    local got
    got="$("$binary" sp run "$module" 2>/dev/null || true)"
    if [[ "$got" != *"error:"* ]]; then
        echo "expected an error result from $module, got stdout: '$got'" >&2
        exit 1
    fi
    if [[ "$got" != *"\"$expect_code\""* ]]; then
        echo "error result from $module missing code \"$expect_code\": got '$got'" >&2
        exit 1
    fi
}

# `want sp run <module>` prints the module's entrypoint AnyValue to stdout.
run_ok answer.sp '42'
run_ok greet.sp '"hello world"'

# A module whose entrypoint can't be compiled returns an err Failure (a product
# of strings); its `code` string must be printed.
run_err fail.sp 'UnsupportedBody'

echo "ok: want sp run prints result AnyValues (ok and err)"
