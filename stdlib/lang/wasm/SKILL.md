---
name: want-wasm
description: Run a WebAssembly/WASI module and capture its files and streams as Want outputs.
---

# Run a WASI program

[Want CLI](./../../../SKILL.md) · [VM requirements](./../../vm/SKILL.md)

## Capture a module's stdout

For a WASI module named `program.wasm`, save as `stdout.txt.want`:

```spore
build = (#import "want:build")
paths = (#import "want:build/paths")
wasm = (#import "want:lang/wasm")

.input = [(paths.unit "program.wasm")]
.do = \(ctx: build.Ctx) build.FS {
	module = (build.fileAt ctx.jobs ctx.input "program.wasm")
	out = (wasm.run ctx.jobs (build.budget ctx.jobs) module (wasm.wasi ctx.jobs))
	_ = (#check out.exit_code (B64 0))
	(build.fileAt ctx.jobs out.fs "stdout")
}
```

```sh
want cat stdout.txt
```

The module argument is a flat single-file filesystem, not a tree containing
one. The returned `Output` holds `.fs` (written files, including `stdout` and
`stderr`) and a 64-bit `.exit_code`; always check it. Execution uses Want's
WASI shim in a usermode VM. See the [self-contained example](./test.want).

## Supply inputs, arguments, and environment

Replace the empty `wasm.wasi` environment with this `wasm.WASI` value, where
`inputs` is your declared input tree:

```spore
(wasm.WASI {
	.fs = inputs
	.args = ["program", "input.txt"]
	.env = ["MODE=check"]
	.stdin = "hello\n"
})
```

The input filesystem is read-only; writes appear in the result's upper tree.
Return `out.fs` from `.do` to retain every output rather than just stdout.
