build = (#import "build")
linux = (#import "linux")

/// package.sp builds pacman packages from wantfs trees: the caller supplies
/// the package metadata and a payload rooted at the filesystem root, and gets
/// back the finished .pkg.tar.zst, ready for `pacman -U` or a repository.
///
/// Nothing is compiled here.  The payload is already-built artifacts in the
/// build system's native format (a build.FS tree); this file only wraps them
/// in the archive pacman consumes, generating .PKGINFO and .MTREE exactly the
/// way makepkg does and then packing the tree with bsdtar's zstd writer on the
/// pinned Arch rootfs (see arch.sp).

/// Spec is the package metadata required to build a package.  `version` is
/// the full pkgver including the pkgrel and, optionally, an epoch, e.g.
/// "1.2.3-1" or "2:1.2.3-1".  `builddate` is a decimal Unix timestamp; it
/// fixes every packaged file's mtime, so equal inputs produce equal
/// packages.  `files` is the payload tree rooted at `/`, built by the caller
/// with build.place or picked from a build output.
.Spec = (#Struct {
    .name      = String
    .version   = String
    .arch      = String
    .desc      = String
    .builddate = String
    .files     = build.FS
})

/// Meta is a fully-specified package: every .PKGINFO field the packager can
/// emit.  Build one with `meta` and the `with*` functions, which fill the
/// fields Spec leaves out.
.Meta = (#Struct {
    .name       = String
    .base       = String
    .version    = String
    .arch       = String
    .desc       = String
    .url        = String
    .builddate  = String
    .packager   = String
    .license    = (#List String)
    .replaces   = (#List String)
    .groups     = (#List String)
    .conflicts  = (#List String)
    .provides   = (#List String)
    .backup     = (#List String)
    .depends    = (#List String)
    .optdepends = (#List String)
    .install    = String
    .files      = build.FS
})

/// meta turns a Spec into a Meta, filling the optional fields with their
/// defaults: pkgbase is the package name, the lists and the install scriptlet
/// are empty, and the packager is "Unknown Packager" (makepkg's default).
.meta = \(s: Spec) Meta {
    {.name = s.name .base = s.name .version = s.version .arch = s.arch .desc = s.desc .url = "" .builddate = s.builddate .packager = "Unknown Packager" .license = [] .replaces = [] .groups = [] .conflicts = [] .provides = [] .backup = [] .depends = [] .optdepends = [] .install = "" .files = s.files}
}

.withUrl = \(m: Meta, url: String) Meta {
    {.name = m.name .base = m.base .version = m.version .arch = m.arch .desc = m.desc .url = url .builddate = m.builddate .packager = m.packager .license = m.license .replaces = m.replaces .groups = m.groups .conflicts = m.conflicts .provides = m.provides .backup = m.backup .depends = m.depends .optdepends = m.optdepends .install = m.install .files = m.files}
}

.withPackager = \(m: Meta, packager: String) Meta {
    {.name = m.name .base = m.base .version = m.version .arch = m.arch .desc = m.desc .url = m.url .builddate = m.builddate .packager = packager .license = m.license .replaces = m.replaces .groups = m.groups .conflicts = m.conflicts .provides = m.provides .backup = m.backup .depends = m.depends .optdepends = m.optdepends .install = m.install .files = m.files}
}

.withLicense = \(m: Meta, license: (#List String)) Meta {
    {.name = m.name .base = m.base .version = m.version .arch = m.arch .desc = m.desc .url = m.url .builddate = m.builddate .packager = m.packager .license = license .replaces = m.replaces .groups = m.groups .conflicts = m.conflicts .provides = m.provides .backup = m.backup .depends = m.depends .optdepends = m.optdepends .install = m.install .files = m.files}
}

.withDepends = \(m: Meta, depends: (#List String)) Meta {
    {.name = m.name .base = m.base .version = m.version .arch = m.arch .desc = m.desc .url = m.url .builddate = m.builddate .packager = m.packager .license = m.license .replaces = m.replaces .groups = m.groups .conflicts = m.conflicts .provides = m.provides .backup = m.backup .depends = depends .optdepends = m.optdepends .install = m.install .files = m.files}
}

.withOptdepends = \(m: Meta, optdepends: (#List String)) Meta {
    {.name = m.name .base = m.base .version = m.version .arch = m.arch .desc = m.desc .url = m.url .builddate = m.builddate .packager = m.packager .license = m.license .replaces = m.replaces .groups = m.groups .conflicts = m.conflicts .provides = m.provides .backup = m.backup .depends = m.depends .optdepends = optdepends .install = m.install .files = m.files}
}

.withProvides = \(m: Meta, provides: (#List String)) Meta {
    {.name = m.name .base = m.base .version = m.version .arch = m.arch .desc = m.desc .url = m.url .builddate = m.builddate .packager = m.packager .license = m.license .replaces = m.replaces .groups = m.groups .conflicts = m.conflicts .provides = provides .backup = m.backup .depends = m.depends .optdepends = m.optdepends .install = m.install .files = m.files}
}

.withConflicts = \(m: Meta, conflicts: (#List String)) Meta {
    {.name = m.name .base = m.base .version = m.version .arch = m.arch .desc = m.desc .url = m.url .builddate = m.builddate .packager = m.packager .license = m.license .replaces = m.replaces .groups = m.groups .conflicts = conflicts .provides = m.provides .backup = m.backup .depends = m.depends .optdepends = m.optdepends .install = m.install .files = m.files}
}

.withReplaces = \(m: Meta, replaces: (#List String)) Meta {
    {.name = m.name .base = m.base .version = m.version .arch = m.arch .desc = m.desc .url = m.url .builddate = m.builddate .packager = m.packager .license = m.license .replaces = replaces .groups = m.groups .conflicts = m.conflicts .provides = m.provides .backup = m.backup .depends = m.depends .optdepends = m.optdepends .install = m.install .files = m.files}
}

.withGroups = \(m: Meta, groups: (#List String)) Meta {
    {.name = m.name .base = m.base .version = m.version .arch = m.arch .desc = m.desc .url = m.url .builddate = m.builddate .packager = m.packager .license = m.license .replaces = m.replaces .groups = groups .conflicts = m.conflicts .provides = m.provides .backup = m.backup .depends = m.depends .optdepends = m.optdepends .install = m.install .files = m.files}
}

.withBackup = \(m: Meta, backup: (#List String)) Meta {
    {.name = m.name .base = m.base .version = m.version .arch = m.arch .desc = m.desc .url = m.url .builddate = m.builddate .packager = m.packager .license = m.license .replaces = m.replaces .groups = m.groups .conflicts = m.conflicts .provides = m.provides .backup = backup .depends = m.depends .optdepends = m.optdepends .install = m.install .files = m.files}
}

.withInstall = \(m: Meta, install: String) Meta {
    {.name = m.name .base = m.base .version = m.version .arch = m.arch .desc = m.desc .url = m.url .builddate = m.builddate .packager = m.packager .license = m.license .replaces = m.replaces .groups = m.groups .conflicts = m.conflicts .provides = m.provides .backup = m.backup .depends = m.depends .optdepends = m.optdepends .install = install .files = m.files}
}

/// nl is a newline. Spore string literals have no escape sequences, so the
/// only way to write one is a multi-line literal.
nl = (String "
")

/// kv renders one "key = value" line.
kv = \(key: String, val: String) String {
    (#flatten (#list [key, " = ", val, nl]))
}

/// valLines renders one "key = value" line per element of `vals`.
valLines = \(key: String, vals: (#List String)) String {
    (#flatten (#map vals \(v: String) String {(kv key v)}))
}

/// relations renders the repeatable .PKGINFO keys, in makepkg's field order.
relations = \(m: Meta) String {
    (#flatten (#list [
        (valLines "license" m.license),
        (valLines "replaces" m.replaces),
        (valLines "group" m.groups),
        (valLines "conflict" m.conflicts),
        (valLines "provides" m.provides),
        (valLines "backup" m.backup),
        (valLines "depend" m.depends),
        (valLines "optdepend" m.optdepends),
    ]))
}

/// pkginfo renders the package's .PKGINFO: the fields pacman reads, in the
/// keys and layout makepkg writes.  The installed size is the one field only
/// the packager container can compute, so the script appends it.
.pkginfo = \(m: Meta) String {
    (#flatten (#list [
        (#concat "# Generated by want" nl),
        (kv "pkgname" m.name),
        (kv "pkgbase" m.base),
        (kv "xdata" "pkgtype=pkg"),
        (kv "pkgver" m.version),
        (kv "pkgdesc" m.desc),
        (kv "url" m.url),
        (kv "builddate" m.builddate),
        (kv "packager" m.packager),
        (kv "arch" m.arch),
        (relations m),
    ]))
}

/// filename is the name of the package file the packager produces:
/// name-version-arch.pkg.tar.zst, the same shape makepkg uses.
.filename = \(m: Meta) String {
    (#flatten (#list [m.name, "-", m.version, "-", m.arch, ".pkg.tar.zst"]))
}

/// script assembles the package inside the container.  IFS= (empty) disables
/// field splitting and set -f disables globbing, so the unquoted $WANT_*
/// expansions are written verbatim; double quotes cannot appear in a spore
/// string literal, hence the unquoted expansions.  The steps mirror
/// makepkg's create_package: stage the payload, compute the installed size,
/// write .PKGINFO and .INSTALL, fix every mtime to the build date, generate
/// the gzipped .MTREE with bsdtar, then pack everything with bsdtar and its
/// zstd writer.
script = (String "set -euo pipefail
umask 022
IFS=
set -f
mkdir -p /work/tmp /work/stage
cp -a /in/. /work/stage/
cd /work/stage
size=$(find . -type f -printf '%s\n' | awk '{s+=$1} END {print s+0}')
printf '%s' $WANT_PKG_INFO > .PKGINFO
printf 'size = %s\n' $size >> .PKGINFO
if [ x$WANT_PKG_INSTALL != x ]; then printf '%s' $WANT_PKG_INSTALL > .INSTALL; fi
find . -exec touch -h -d @$WANT_PKG_BUILDDATE {} +
find . -mindepth 1 -printf '%P\0' | LC_ALL=C sort -z | LANG=C bsdtar -cnf - --format=mtree --options='!all,use-set,type,uid,gid,mode,time,size,sha256,link' --null --files-from - --exclude .MTREE | gzip -c -f -n > .MTREE
touch -d @$WANT_PKG_BUILDDATE .MTREE
find . -mindepth 1 -printf '%P\0' | LC_ALL=C sort -z | LANG=C bsdtar --no-fflags --no-read-sparse -cn --zstd -f /out/$WANT_PKG_FILE --null --files-from -
")

/// envFor is the packager container's environment: the metadata as WANT_PKG_*
/// variables, so the script never re-encodes it.
envFor = \(m: Meta, file: String) (#List String) {
    [
        "PATH=/usr/bin:/bin",
        "HOME=/work",
        "TMPDIR=/work/tmp",
        "LANG=C",
        (#flatten (#list ["WANT_PKG_INFO=", (pkginfo m)])),
        (#flatten (#list ["WANT_PKG_INSTALL=", m.install])),
        (#flatten (#list ["WANT_PKG_BUILDDATE=", m.builddate])),
        (#flatten (#list ["WANT_PKG_FILE=", file])),
    ]
}

/// packageFailed faults with `av`.  It is only reached through an APPLY on a
/// taken #match arm, so an unselected arm cannot panic.
packageFailed = \(av: AnyValue) Unit {
    (#panic av)
}

/// checkExit faults unless `code` is zero, turning a failed packager (or any
/// other container run over the rootfs) into a failed task instead of a
/// silently accepted partial output.
.checkExit = \(code: B8) Unit {
    (#match (#eq code (B8 0)) {
        0 => (#apply packageFailed (#anyValue (String "arch: package exited with a non-zero status"))),
        1 => {},
    })
}

/// package builds the package described by `m` and returns the tree captured
/// from the packager's output mount: one file, `filename m`.  Pick it with
/// build.fileAt for the package as a flat single-file tree.  The payload is
/// mounted read-only at /in; staging and the archive live on a scratch drive,
/// so the output tree holds only the package.
.package = \(jc: build.JobCtx, m: Meta) build.FS {
    file = (filename m)
    res  = (linux.run jc {
        .init    = (linux.initPath "/usr/bin/bash")
        .args    = ["bash", "-c", script]
        .env     = (envFor m file)
        .wd      = "/"
        .mounts  = [
            // The image root is writable: the cached snapshot is the
            // read-only lower and a small tmpfs upper takes its writes.
            (linux.mount "/" (linux.overlay (linux.snapshot (rootfs jc)) (linux.tmpfs 16777216))),
            (linux.mount "/in" (linux.snapshot m.files)),
            (linux.mount "/work" (linux.drive 8589934592)),
            (linux.mount "/out" (linux.output)),
            (linux.mount "/proc" (linux.procfs)),
            (linux.mount "/dev" (linux.emptyDir)),
            (linux.mount "/dev/null" (linux.devNull)),
        ]
        .network = []
        .stdin   = (linux.stdinNull)
        .stderr  = (linux.outputLog)
        .stdout  = (linux.outputLog)
    })

    (checkExit (res 0))

    ((res 1) 1)
}
