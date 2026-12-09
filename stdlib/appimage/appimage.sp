// This package builds AppImage files from an AppDir. An AppImage is a type 2
// runtime (a static-pie ELF) followed immediately by a squashfs image; the
// runtime finds the image at its own ELF size, so package writes the squashfs
// at exactly the runtime file's byte length and then copies the runtime over
// the head. The runtime, mksquashfs, and the squashfs command line are all
// pinned here, so the output is deterministic: same AppDir in, same AppImage
// bytes out.
b      = (#import "build")
linux  = (#import "linux")
debian = (#import "linux/dist/debian")

/// appimagetoolURL is the pinned AppImage/appimagetool release asset. Its
/// AppDir bundles a statically linked mksquashfs (4.6.1, zstd-only) and
/// desktop-file-validate; this package uses the former as its only build
/// tool. The x86_64 asset is pinned because the container host and the pinned
/// Debian rootfs are both amd64; a squashfs image does not depend on the host
/// architecture, so the AppImage built from it can still target any `Arch`.
/// Moving the pin is an edit here: update the URL and hash together.
appimagetoolURL = (String "https://github.com/AppImage/appimagetool/releases/download/1.9.1/appimagetool-x86_64.AppImage")

/// appimagetoolHash is the sha256 of appimagetoolURL.
appimagetoolHash = (B256 @ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0)

/// extractionScript runs inside the extraction container; it reads no
/// environment. The downloaded AppImage is copied to the writable /tmp drive
/// because a snapshot mount is read-only and the downloaded file has no
/// execute bit, then the type 2 runtime self-extracts it into the /out output
/// mount. --appimage-extract needs no FUSE: the runtime reads the squashfs
/// itself and reads /proc/self/exe to find its own ELF size, so /proc must be
/// mounted.
extractionScript = (String `set -e
cp /src/appimagetool.AppImage /tmp/appimagetool.AppImage
chmod 755 /tmp/appimagetool.AppImage
cd /out
/tmp/appimagetool.AppImage --appimage-extract > /dev/null
`)

/// mksquashfs returns the static mksquashfs bundled in the pinned appimagetool
/// AppImage as a flat single-file FS (the shape an assembled tree mount wants; see
/// pluginMount in codec/protobuf/protobuf.sp for the same pattern). It is
/// extracted once in a throwaway Debian container and the result is cached by
/// content, so every later package call reuses it. The executable bit survives
/// the extraction and the output capture, so the file is directly executable
/// when mounted.
.mksquashfs = \(jc: b.JobCtx) b.FS {
	(mksquashfsWith jc (b.budget jc))
}

/// mksquashfsWith is mksquashfs under an explicit ceiling for its extraction
/// container, so a smoke that budget itself does not hand it the whole
/// machine.
.mksquashfsWith = \(jc: b.JobCtx, budget: b.Cost) b.FS {
	deb  = (debian.rootfsWith jc budget)
	tool = (b.downloadFile jc {
		.urls        = ((#List String) [appimagetoolURL])
		.hash        = appimagetoolHash
		.algo        = b.HashAlgo.SHA256
		.compression = b.CompressionFormat.NONE
	})
	src  = (b.fsAssemble jc ((#List b.AssembleEnt) [
		(b.ent "appimagetool.AppImage" tool),
	]))
	res  = (linux.amd64_cspawn jc budget {
		.init    = (linux.initPath "/bin/sh")
		.args    = ["/bin/sh", "-c", extractionScript]
		.env     = ["PATH=/usr/bin:/bin", "HOME=/tmp", "TMPDIR=/tmp"]
		.wd      = "/"
		.mounts  = [
			(linux.mount "/" (linux.overlay (linux.snapshot deb) (linux.tmpfs 10000000))),
			(linux.mount "/src" (linux.snapshot src)),
			(linux.mount "/out" (linux.output)),
			(linux.mount "/tmp" (linux.drive 268435456)),
			(linux.mount "/proc" (linux.procfs)),
			(linux.mount "/dev" (linux.emptyDir)),
			(linux.mount "/dev/null" (linux.devNull)),
		]
		.network = []
		.stdin   = (linux.stdinNull)
		.stderr  = (linux.outputLog)
		.stdout  = (linux.outputLog)
	})
	_ = (checkExit (res 0))

	(b.fileAt jc ((res 1) 1) "squashfs-root/usr/bin/mksquashfs")
}

/// PackageSpec is a complete AppDir to turn into an AppImage. `file` is the
/// output file's name (and so the final path segment of `package`'s result);
/// it must be a simple shell-safe name, because the packaging script
/// interpolates it into the container's environment. The AppDir must already
/// contain an executable `AppRun` (the runtime execs it after mounting) plus
/// whatever payload, .desktop entry, and icons the application needs;
/// appDir builds the conventional layout, and make wraps both steps.
.PackageSpec = (#Struct {
	.appdir = b.FS
	.file   = String
	.arch   = Arch
})

/// packageScript runs inside the packaging container; it reads $FILE from the
/// environment and needs no other input. It writes the squashfs at
/// offset = runtime length (mksquashfs -offset leaves that head empty), copies
/// the runtime over the head, and marks the result executable. -all-time and
/// -mkfs-time pin every stored timestamp, and -root-owned pins ownership, so
/// the output does not depend on when or by whom the build ran.
packageScript = (String `set -e
test -e /appdir/AppRun
R=$(stat -c%s /tools/runtime)
/tools/mksquashfs /appdir /out/$FILE -offset $R -comp zstd -root-owned -noappend -mkfs-time 0 -all-time 0 > /dev/null
dd if=/tools/runtime of=/out/$FILE conv=notrunc status=none
chmod 755 /out/$FILE
`)

/// package turns spec.appdir into an AppImage for spec.arch and returns it as
/// a flat single-file FS, so the result can be a unit target's whole output
/// or be assembled into a container mount. One container runs the whole assembly
/// against a read-only AppDir snapshot; the pinned runtime and mksquashfs are
/// assembled into a /tools tree (a flat file cannot be mounted at a path
/// directly). The task faults if AppRun is missing or the container fails.
.package = \(jc: b.JobCtx, spec: PackageSpec) b.FS {
	(packageWith jc (b.budget jc) spec)
}

/// packageWith is package under an explicit ceiling for its assembly
/// container, so a smoke that budget itself does not hand it the whole
/// machine.
.packageWith = \(jc: b.JobCtx, budget: b.Cost, spec: PackageSpec) b.FS {
	deb   = (debian.rootfsWith jc budget)
	rt    = (runtime jc spec.arch)
	mks   = (mksquashfsWith jc budget)
	tools = (b.fsAssemble jc ((#List b.AssembleEnt) [
		(b.ent "runtime" rt),
		(b.ent "mksquashfs" mks),
	]))
	res   = (linux.amd64_cspawn jc budget {
		.init    = (linux.initPath "/bin/sh")
		.args    = ["/bin/sh", "-c", packageScript]
		.env     = ["PATH=/usr/bin:/bin", "HOME=/tmp", (#concat "FILE=" spec.file)]
		.wd      = "/"
		.mounts  = [
			(linux.mount "/" (linux.overlay (linux.snapshot deb) (linux.tmpfs 10000000))),
			(linux.mount "/appdir" (linux.snapshot spec.appdir)),
			(linux.mount "/tools" (linux.snapshot tools)),
			(linux.mount "/out" (linux.output)),
			(linux.mount "/tmp" (linux.tmpfs 268435456)),
			(linux.mount "/proc" (linux.procfs)),
			(linux.mount "/dev" (linux.emptyDir)),
			(linux.mount "/dev/null" (linux.devNull)),
		]
		.network = []
		.stdin   = (linux.stdinNull)
		.stderr  = (linux.outputLog)
		.stdout  = (linux.outputLog)
	})
	_ = (checkExit (res 0))

	(b.fileAt jc ((res 1) 1) spec.file)
}

/// DesktopEntry is the information a generated .desktop file carries. `exec`
/// is the Exec= command line (normally the AppDir program's name), and `icon`
/// is the Icon= name; the freedesktop convention is the icon file's base name
/// without its extension, so an icon shipped at the AppDir root as
/// hello.png is named "hello" here.
.DesktopEntry = (#Struct {
	.name       = String
	.exec       = String
	.icon       = String
	.categories = String
	.comment    = String
})

/// desktopEntry renders e as a .desktop file's bytes, for use as an
/// AppDirSpec.desktop. The backtick strings are raw, so the newlines that
/// separate the keys are literal.
.desktopEntry = \(e: DesktopEntry) String {
	(#flatten (#list [
		`[Desktop Entry]
Type=Application
Name=`,
		e.name,
		`
Exec=`,
		e.exec,
		`
Icon=`,
		e.icon,
		`
Categories=`,
		e.categories,
		`
Comment=`,
		e.comment,
		`
`,
	]))
}

/// fileMode is 0o100644: a regular file, readable and writable by its owner.
fileMode = (B32 0o100644)

/// symlinkMode is 0o120000: a symlink. wantfs stores a link as a file whose
/// contents are its target, so build.file with this mode materializes a
/// symlink.
symlinkMode = (B32 0o120000)

/// AppDirSpec describes the conventional single-executable AppDir: the binary
/// is the AppRun the runtime execs and is also installed as usr/bin/<name>
/// (where multi-call or re-execing programs expect to find themselves), the
/// .desktop file is installed at the root and under usr/share/applications,
/// and the icon is installed at the root. .DirIcon is generated as a symlink
/// to the icon.
.AppDirSpec = (#Struct {
	.binary   = b.FS
	.name     = String
	.desktop  = String
	.icon     = b.FS
	.iconName = String
})

/// appDir builds the AppDir described by spec through the want.assemblefs operator.
/// Every entry is a single-file FS (the binary, the generated .desktop bytes,
/// the icon), so assembly is O(1) per entry: no payload tree is copied.
.appDir = \(jc: b.JobCtx, spec: AppDirSpec) b.FS {
	desktop     = (b.file jc spec.desktop fileMode)
	diricon     = (b.file jc spec.iconName symlinkMode)
	desktopPath = (#flatten (#list [spec.name, ".desktop"]))
	binaryPath  = (#flatten (#list ["usr/bin/", spec.name]))

	(b.fsAssemble jc ((#List b.AssembleEnt) [
		(b.ent ".DirIcon" diricon),
		(b.ent "AppRun" spec.binary),
		(b.ent desktopPath desktop),
		(b.ent spec.iconName spec.icon),
		(b.ent binaryPath spec.binary),
		(b.ent (#flatten (#list ["usr/share/applications/", spec.name, ".desktop"])) desktop),
	]))
}

/// MakeSpec is the one-call input: the conventional AppDir's pieces plus the
/// output file name and the runtime architecture.
.MakeSpec = (#Struct {
	.appdir = AppDirSpec
	.file   = String
	.arch   = Arch
})

/// make builds the AppDir described by spec.appdir with appDir and packages it
/// with package, returning the AppImage as a flat single-file FS.
.make = \(jc: b.JobCtx, spec: MakeSpec) b.FS {
	(makeWith jc (b.budget jc) spec)
}

/// makeWith is make under an explicit ceiling for its packaging container, so
/// a smoke that budget itself does not hand it the whole machine.
.makeWith = \(jc: b.JobCtx, budget: b.Cost, spec: MakeSpec) b.FS {
	dir = (appDir jc spec.appdir)

	(packageWith jc budget {
		.appdir = dir
		.file   = spec.file
		.arch   = spec.arch
	})
}

/// appimageFailed faults with `av`. It is only reached through an APPLY on a
/// taken #match arm, so an unselected arm cannot panic.
appimageFailed = \(av: AnyValue) Unit {
	(#panic av)
}

/// checkExit faults unless `code` is zero. It turns a failed container (for
/// example a missing AppRun or a failed mksquashfs) into a failed task instead
/// of a silently accepted output tree.
.checkExit = \(code: B8) Unit {
	(#match (#eq code (B8 0)) {
		0 => (#apply appimageFailed (#anyValue (String "appimage: exited with a non-zero status"))),
		1 => {},
	})
}
