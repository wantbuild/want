// linuxemu is the Spore binding for the Linux guest runner: it builds the
// linuxemu sandbox config, mounts, and vm.<arch>_u task, and runs it.
build = (#import "build")
vm    = (#import "vm")
linux = (#import "os/linux")
str   = (#import "core:strings")

/// program returns the embedded amd64 linuxemu ELF as a flat single-file FS,
/// the `program` a LinuxSandbox boots.
.program = \(jc: build.JobCtx) build.FS {
	elf = (#embedFile "want:os/dnu/linuxemu/linuxemu-amd64")

	(build.file jc elf 0o100755)
}

// -- Linux guest runner (linuxemu + vm.amd64_u) ---------------------------

// linuxemu's config v2 magic ("SBNX"), version, and mount-region layout. Each
// mount service region is a 4 MiB guest mapping at a 1 MiB + i*4 MiB offset
// into the scenario window; linuxemu's ConfigMount carries a fixed 128-byte
// NUL-padded guest mount path followed by queue_off and queue_len.
.linuxMagic      = (B32 1481523795)
.linuxVersion    = (B32 2)
.linuxFsLen      = (B32 2107024)
.linuxFsOffsets  = ((#List B32) [1048576, 5242880, 9437184, 13631488, 17825792, 22020096, 26214400, 30408704, 34603008, 38797312, 42991616, 47185920, 51380224, 55574528, 59768832, 63963136])
.linuxFsPrefixes = ((#List vm.MemPrefix) [
	(vm.MemPrefix {
		.log_size = 22
		.addr     = 402669568
	}),
	(vm.MemPrefix {
		.log_size = 22
		.addr     = 402735104
	}),
	(vm.MemPrefix {
		.log_size = 22
		.addr     = 402800640
	}),
	(vm.MemPrefix {
		.log_size = 22
		.addr     = 402866176
	}),
	(vm.MemPrefix {
		.log_size = 22
		.addr     = 402931712
	}),
	(vm.MemPrefix {
		.log_size = 22
		.addr     = 402997248
	}),
	(vm.MemPrefix {
		.log_size = 22
		.addr     = 403062784
	}),
	(vm.MemPrefix {
		.log_size = 22
		.addr     = 403128320
	}),
	(vm.MemPrefix {
		.log_size = 22
		.addr     = 403193856
	}),
	(vm.MemPrefix {
		.log_size = 22
		.addr     = 403259392
	}),
	(vm.MemPrefix {
		.log_size = 22
		.addr     = 403324928
	}),
	(vm.MemPrefix {
		.log_size = 22
		.addr     = 403390464
	}),
	(vm.MemPrefix {
		.log_size = 22
		.addr     = 403456000
	}),
	(vm.MemPrefix {
		.log_size = 22
		.addr     = 403521536
	}),
	(vm.MemPrefix {
		.log_size = 22
		.addr     = 403587072
	}),
	(vm.MemPrefix {
		.log_size = 22
		.addr     = 403652608
	}),
])

/// LinuxFS is one filesystem source linuxemu serves: a read-only snapshot
/// (with an automatic writable upper the host keeps for the run) or a fresh
/// scratch filesystem.
.LinuxFS = (#TaggedUnion {
	.snapshot = build.FS
	.scratch  = B64
	.cache    = (#Port Unit Unit)
})

/// LinuxMount pins a LinuxFS at a guest path.
.LinuxMount = (#Struct {
	.path = String
	.src  = LinuxFS
})

/// LinuxSandbox is one Linux program run under linuxemu + vm.amd64_u: the
/// emulator ELF (`program`), the guest ELF path (`guest`), its argv/env, the
/// mount table, the guest paths whose filesystems to collect, and where the
/// emulator appends the guest's console output.
.LinuxSandbox = (#Struct {
	.program = build.FS
	.guest   = String
	.args    = (#List String)
	.env     = (#List String)
	.mounts  = (#List LinuxMount)
	.collect = (#List String)
	.console = String
	.wd      = String
})

/// LinuxImage is the loadable Linux image: the emulator ELF, the task mounts,
/// and the indices (into those mounts) whose filesystems to collect.
.LinuxImage = (#Struct {
	.program = build.FS
	.mounts  = (#List vm.Mount)
	.collect = (#List B32)
})

nulAppend = \(s: String, x: String) String {
	(str.appendByte (#concat s x) (Byte 0))
}

nulListFrom = \(xs: (#List String), i: B32, n: B32, acc: String) String {
	(#match i {
		n => acc,
		_ => (#apply self ((#Product (#List String) B32 B32 String) {xs, (#add i 1), n, (nulAppend acc (xs i))})),
	})
}

nulList = \(xs: (#List String)) String {
	(nulListFrom xs 0 (#listlen xs) "")
}

padToLen = \(s: String, n: B32) String {
	(#match (str.len s) {
		n => s,
		_ => (#apply self ((#Product String B32) {(str.appendByte s (Byte 0)), n})),
	})
}

padMountPath = \(s: String) String {
	(padToLen s (B32 128))
}

mkMountRec = \(m: LinuxMount, i: B32) String {
	path = (padMountPath m.path)
	off  = (#listslot linuxFsOffsets i)

	(str.appendB32 (str.appendB32 path off) linuxFsLen)
}

mkMountsFrom = \(mounts: (#List LinuxMount), i: B32, n: B32, acc: String) String {
	(#match i {
		n => acc,
		_ => (#apply self ((#Product (#List LinuxMount) B32 B32 String) {mounts, (#add i 1), n, (#concat acc (mkMountRec (mounts i) i))})),
	})
}

mkLinuxConfig = \(guest: String, args: (#List String), env: (#List String), console: String, wd: String, mounts: (#List LinuxMount)) String {
	guest_s     = guest
	argv_s      = (nulList args)
	env_s       = (nulList env)
	console_s   = console
	wd_s        = wd
	records     = (mkMountsFrom mounts 0 (#listlen mounts) "")
	guest_len   = (str.len guest_s)
	argv_len    = (str.len argv_s)
	env_len     = (str.len env_s)
	console_len = (str.len console_s)
	wd_len      = (str.len wd_s)
	guest_off   = (B32 56)
	argv_off    = (#add guest_off guest_len)
	env_off     = (#add argv_off argv_len)
	console_off = (#add env_off env_len)
	wd_off      = (#add console_off console_len)
	mounts_off  = (#add wd_off wd_len)
	h0          = (str.appendB32 (str.appendB32 (str.appendB32 (str.appendB32 "" linuxMagic) linuxVersion) guest_off) guest_len)
	h1          = (str.appendB32 (str.appendB32 (str.appendB32 (str.appendB32 h0 argv_off) argv_len) env_off) env_len)
	h2          = (str.appendB32 (str.appendB32 (str.appendB32 (str.appendB32 h1 mounts_off) (#listlen mounts)) console_off) console_len)
	h3          = (str.appendB32 (str.appendB32 h2 wd_off) wd_len)

	(#concat h3 (#concat guest_s (#concat argv_s (#concat env_s (#concat console_s (#concat wd_s records))))))
}

linuxFsMount = \(dst: vm.MemPrefix, src: LinuxFS) vm.Mount {
	(#match (#which src) {
		0 => (vm.Mount {
			.dst = dst
			.src = (vm.MountBackend {.virtiofs = (vm.snapshotFS (src 0))})
		}),
		1 => (vm.Mount {
			.dst = dst
			.src = (vm.MountBackend {.virtiofs = (vm.scratchFS (src 1))})
		}),
		_ => (vm.Mount {
			.dst = dst
			.src = (vm.MountBackend {.virtiofs = (vm.cacheFS (src 2) (B64 0))})
		}),
	})
}

linuxFsMountAt = \(mounts: (#List LinuxMount), i: B32) vm.Mount {
	m   = (mounts i)
	dst = (#listslot linuxFsPrefixes i)

	(linuxFsMount dst m.src)
}

linuxFsMountsFrom = \(mounts: (#List LinuxMount), i: B32, n: B32, acc: (#List vm.Mount)) (#List vm.Mount) {
	(#match i {
		n => acc,
		_ => (#apply self ((#Product (#List LinuxMount) B32 B32 (#List vm.Mount)) {mounts, (#add i 1), n, (#concat acc [(linuxFsMountAt mounts i)])})),
	})
}

mountPathAt = \(mounts: (#List LinuxMount), i: B32) String {
	m = (mounts i)

	m.path
}

findMountIndex = \(mounts: (#List LinuxMount), path: String, i: B32, n: B32) B32 {
	(#match i {
		n => (#panic (#anyValue (String "dnu/linux: collected path is not a mount"))),
		_ => (#match (#eq (mountPathAt mounts i) path) {
			1 => i,
			0 => (#apply self ((#Product (#List LinuxMount) String B32 B32) {mounts, path, (#add i 1), n})),
		}),
	})
}

collectIndicesFrom = \(paths: (#List String), mounts: (#List LinuxMount), i: B32, n: B32, acc: (#List B32)) (#List B32) {
	(#match i {
		n => acc,
		_ => (#apply self ((#Product (#List String) (#List LinuxMount) B32 B32 (#List B32)) {paths, mounts, (#add i 1), n, (#concat acc [(#add (findMountIndex mounts (paths i) 0 (#listlen mounts)) 1)])})),
	})
}

linuxImage = \(sb: LinuxSandbox) LinuxImage {
	cfg       = (mkLinuxConfig sb.guest sb.args sb.env sb.console sb.wd sb.mounts)
	cfg_mount = (vm.Mount {
		.dst = vm.scenarioPrefix
		.src = (vm.MountBackend {.bytes_ro = cfg})
	})
	fs_mounts = (linuxFsMountsFrom sb.mounts 0 (#listlen sb.mounts) [])
	collect   = (collectIndicesFrom sb.collect sb.mounts 0 (#listlen sb.collect) [])
	mounts    = (#concat [cfg_mount] fs_mounts)

	{.program = sb.program .mounts = mounts .collect = collect}
}

linuxTaskParts = \(jc: build.JobCtx, budget: build.Cost, img: LinuxImage) (#Product B64 (#List vm.Mount) (#List B32)) {
	loaded        = (vm.loadELF jc budget (vm.LoadElfTask {.elf = img.program}))
	stack_mount   = (vm.Mount {
		.dst = vm.stackPrefix
		.src = (vm.MountBackend {.undef = {}})
	})
	loaded_mounts = ((#base loaded) 1)
	shift         = (#add (#listlen loaded_mounts) 1)
	collect       = (#map img.collect \(i: B32) B32 {(#add shift i)})

	{((#base loaded) 0), (#concat loaded_mounts (#concat [stack_mount] img.mounts)), collect}
}

/// linuxAmd64 runs a Linux sandbox under linuxemu with the vm.amd64_u
/// executor and returns the usermode outcome.
.linuxAmd64 = \(jc: build.JobCtx, budget: build.Cost, sb: LinuxSandbox) vm.AMD64UResult {
	img   = (linuxImage sb)
	parts = (linuxTaskParts jc budget img)
	task  = (vm.AMD64UTask {
		.thread     = (vm.amd64Thread (parts 0) vm.stackTop)
		.mounts     = (parts 1)
		.check      = {.none = {}}
		.collect_fs = (parts 2)
	})

	(vm.amd64_u jc budget task)
}

/// linuxOutput returns the first collected filesystem of a Linux run.
.linuxOutput = \(r: vm.AMD64UResult) build.FS {
	fs_list = (r 1)
	first   = (#listslot fs_list 0)

	(first 1)
}

/// linuxExitCode returns the guest's exit status (the low byte of rax at
/// halt).
.linuxExitCode = \(r: vm.AMD64UResult) B8 {
	thread = (r 0)
	regs   = thread.regs
	rax    = (regs 0)
	bytes  = (#cast (#Array Byte 8) rax)

	(bytes 0)
}

/// linuxSpawnResult turns a completed linuxAmd64 outcome into the generic
/// linux spawn result. Taking the outcome as a parameter evaluates the sandbox
/// once even though both the exit code and the output tree are read.
.linuxSpawnResult = \(r: vm.AMD64UResult) linux.CSpawnResult {
	code = (linuxExitCode r)
	out  = (linuxOutput r)

	(linux.CSpawnResult {
		.exit_code = code
		.output    = {.root = out}
	})
}
