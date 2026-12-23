// zig.sp sets up a linuxemu guest VM for the Zig compiler smoke tests. The
// tests depend on the pinned Debian rootfs and Zig distribution, but they own
// the guest mount table, environment, and command line instead of going
// through the lang/zig build command environment.
build    = (#import "build")
debian   = (#import "os/linux/dist/debian")
zig      = (#import "lang/zig")
linuxemu = (#import "os/dnu/linuxemu")
vm       = (#import "vm")

/// downloadBudget bounds fetching and unpacking the Debian rootfs and the Zig
/// distribution; both are I/O-bound and shared with other test targets, so
/// leave room for the VM's host overhead.
downloadBudget = (build.Cost {
	.memory  = 2147483648
	.cpu     = 1000000
	.timeout = 0
})

/// testBudget bounds the small embedded toolchain run: a few cores and 2 GiB
/// are enough for the fixture and leave room for other targets in a full
/// build.
testBudget = (build.Cost {
	.memory  = 2147483648
	.cpu     = 4000000
	.timeout = 600
})

/// dist returns the pinned Zig distribution tree. It builds the minimal context
/// zig.dist requires (version, platform, and job port) without using the
/// lang/zig command environment.
dist = \(jc: build.JobCtx) build.FS {
	zctx = (zig.Ctx {
		.jc       = jc
		.budget   = downloadBudget
		.platform = zig.x86_64_linux
		.version  = zig.LATEST
		.pkgfs    = (build.emptyDir jc)
		.env      = []
		.mounts   = []
	})

	(zig.dist zctx)
}

/// checkedOutput consumes the completed linuxemu result once: it faults on a
/// non-zero exit code and returns the captured /out filesystem. Taking the
/// outcome as a parameter keeps the VM single-use even though both the exit
/// code and output are read.
checkedOutput = \(r: vm.AMD64UResult) build.FS {
	code = (linuxemu.linuxExitCode r)
	out  = (linuxemu.linuxOutput r)
	_ = (#match code {
		0 => {},
		_ => (#panic (#anyValue (String "zig: exited with a non-zero status"))),
	})

	out
}

/// run boots linuxemu under vm.amd64_u with the source tree mounted at /src and
/// the distribution at /zig, runs `/zig/zig` with `args`, and returns the
/// captured /out tree.
.run = \(jc: build.JobCtx, src: build.FS, args: (#List String)) build.FS {
	deb     = (debian.rootfsWith jc downloadBudget)
	tool    = (dist jc)
	pkgs    = (build.emptyDir jc)
	sandbox = (linuxemu.LinuxSandbox {
		.program = (linuxemu.program jc)
		.guest   = "/zig/zig"
		.args    = args
		.env     = ((#List String) [
			"PATH=/usr/bin:/bin",
			"HOME=/tmp",
			"TMPDIR=/tmp",
			"XDG_CACHE_HOME=/tmp/cache",
			"ZIG_GLOBAL_CACHE_DIR=/cache/global",
			"ZIG_LOCAL_PKG_DIR=/src/zig-pkg",
		])
		.mounts  = [
			(linuxemu.LinuxMount {
				.path = "/"
				.src  = (linuxemu.LinuxFS {.snapshot = deb})
			}),
			(linuxemu.LinuxMount {
				.path = "/zig"
				.src  = (linuxemu.LinuxFS {.snapshot = tool})
			}),
			(linuxemu.LinuxMount {
				.path = "/src"
				.src  = (linuxemu.LinuxFS {.snapshot = src})
			}),
			(linuxemu.LinuxMount {
				.path = "/src/zig-pkg"
				.src  = (linuxemu.LinuxFS {.snapshot = pkgs})
			}),
			(linuxemu.LinuxMount {
				.path = "/out"
				.src  = (linuxemu.LinuxFS {.scratch = (B64 1073741824)})
			}),
			(linuxemu.LinuxMount {
				.path = "/cache"
				.src  = (linuxemu.LinuxFS {.cache = (build.cache jc "zig")})
			}),
		]
		.collect = ["/out"]
		.console = "/out/.linuxemu-console.log"
		.wd      = "/src"
	})

	(checkedOutput (linuxemu.linuxAmd64 jc testBudget sandbox))
}
