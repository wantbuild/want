build = (#import "build")
dnu   = (#import "os/dnu")
vm    = (#import "vm")
str   = (#import "core:strings")

/// WASI is the runtime surface a wasm program sees. `fs` is mounted read-only
/// as the guest filesystem; writes by the program land in Output.fs.
/// `args` and `env` ("KEY=VALUE" entries) are exposed through WASI, and
/// `stdin` is the program's standard input.
.WASI = (#Struct {
	.fs    = build.FS
	.args  = (#List String)
	.env   = (#List String)
	.stdin = String
})

/// wasi constructs an empty WASI environment over `jc`'s empty directory.
.wasi = \(jc: build.JobCtx) WASI {
	{.fs = (build.emptyDir jc) .args = [] .env = [] .stdin = ""}
}

/// Output is the result of a wasm run: the writable filesystem upper holding
/// the files the program wrote (including /stdout and /stderr), and the exit
/// code the wasm program returned.
.Output = (#Struct {
	.fs        = build.FS
	.exit_code = B64
})

appendNul = \(s: String, item: String) String {
	(str.appendByte (#concat s item) (Byte 0))
}

joinNulFrom = \(items: (#List String), i: B32, acc: String) String {
	(#match (#listlen items) {
		i => acc,
		_ => (#apply self ((#Product (#List String) B32 String) {items, (#add i 1), (appendNul acc (items i))})),
	})
}

/// joinNul encodes a list as NUL-terminated entries.
joinNul = \(items: (#List String)) String {
	(joinNulFrom items 0 "")
}

/// noHttp is the None case of dnu.Sandbox's `.http` optional.
noHttp = \() (#Sum Unit (#Port Unit Unit)) {
	((#Sum Unit (#Port Unit Unit)) 0: {})
}

/// spawn boots the embedded shim under the usermode VM executor with the wasm
/// module and WASI filesystem/arguments/environment/stdin mounted. It returns
/// the unsandboxed VM outcome; `run` wraps this into Output.
spawn = \(jc: build.JobCtx, budget: build.Cost, wasm: build.FS, wasi: WASI) vm.AMD64UResult {
	// The shim ELF is built from the stdlib/lang/wasm Zig package and injected
	// into the embedded want stdlib by the root build.
	prog = (build.file jc (#embedFile "want:lang/wasm/shim") 0o100755)
	module_mount = (build.fsAssemble jc [(build.ent "module.wasm" wasm)])
	args_file = (build.file jc (joinNul wasi.args) 0o100644)
	env_file = (build.file jc (joinNul wasi.env) 0o100644)
	stdin_file = (build.file jc wasi.stdin 0o100644)
	control = (build.fsAssemble jc [
		(build.ent "args" args_file)
		(build.ent "env" env_file)
		(build.ent "stdin" stdin_file)
	])
	lower = (build.merge jc [wasi.fs control module_mount])
	sb = (dnu.Sandbox {
		.program = prog
		.lower   = (vm.some lower)
		.http    = (noHttp)
	})

	(dnu.runAmd64 jc budget sb)
}

/// run executes the wasm program `wasm` (a flat single-file FS holding the
/// module bytes) in a dnu/usermode VM with the given WASI environment. The
/// result carries the captured output filesystem and the program's exit code.
.run = \(jc: build.JobCtx, budget: build.Cost, wasm: build.FS, wasi: WASI) Output {
	res = (spawn jc budget wasm wasi)

	{.fs = (dnu.outputTree res) .exit_code = (((res 0) 2) 0)}
}
