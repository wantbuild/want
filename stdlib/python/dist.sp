b = (#import "build")

/// UvVersion is a tagged release of uv and the sha256 of its
/// x86_64-unknown-linux-gnu distribution tarball. uv ships fully static
/// binaries, so the tarball is the whole toolchain: no userland, compiler, or
/// runtime libraries are needed. The hash pins one (platform, version) pair,
/// and uvDist verifies every fetched byte against it; pinning a different
/// platform means pinning that platform's tarball hash. Moving the pin is an
/// edit to this file: update tag and hash together with a matching Platform.
///
/// uv publishes a .sha256 sidecar next to every release asset, so the hash is
/// upstream's, not one this module computed.
.UvVersion = (#Struct {
    .tag  = String
    .hash = B256
})

/// PythonVersion is a tagged CPython release built by
/// astral-sh/python-build-standalone and the sha256 of its portable
/// x86_64-unknown-linux-gnu install_only tarball. The archive is a relocatable
/// CPython: bin/python3 plus the bundled lib/, include/, and stdlib, linked
/// against the container's glibc (no compiler or system Python required). The
/// `release` field is the python-build-standalone release tag the build came
/// from; `tag` alone does not name an asset, because the same CPython version
/// is rebuilt on many release dates. The hash pins one
/// (platform, tag, release) triple; pinning a different platform or release
/// means pinning that asset's hash.
.PythonVersion = (#Struct {
    .tag     = String
    .release = String
    .hash    = B256
})

/// UV_LATEST is the latest uv release tracked by this module.
.UV_LATEST = v0_12_21

/// v0_12_21 pins uv 0.12.21. The hash is for the linux-gnu tarball, the
/// platform x86_64_linux names.
.v0_12_21 = (UvVersion {
    .tag  = "0.12.21"
    .hash = @23f02075b652bb1df64178cfae41b5caf160822e720e2663568f3f5d63bc52c0
})

/// PYTHON_LATEST is the latest CPython release tracked by this module.
.PYTHON_LATEST = v3_14_7

/// v3_14_7 pins CPython 3.14.7 from python-build-standalone release 20260929.
/// The hash is for the linux-gnu install_only tarball, the platform
/// x86_64_linux names.
.v3_14_7 = (PythonVersion {
    .tag     = "3.14.7"
    .release = "20260929"
    .hash    = @0056208b5fdfcec939bc5b3908f5e7c89d11c6e2f1fdf02c9cc6aa98d10c5d05
})

/// PYTHON_3_13 is the previous CPython release line, for projects whose
/// requires-python or dependency wheels have not moved to 3.14 yet.
.PYTHON_3_13 = v3_13_15

/// v3_13_15 pins CPython 3.13.15 from python-build-standalone release 20260929
/// (the linux-gnu install_only tarball, as above).
.v3_13_15 = (PythonVersion {
    .tag     = "3.13.15"
    .release = "20260929"
    .hash    = @d6b4e09474dfc219befabeae16264466f09615a991dcd080ae698833bdb3ed44
})

/// Platform is an instruction set architecture and operating system pair. It
/// selects the uv and CPython distributions a Ctx fetches (see uvDist and
/// pythonDist). The toolchain containers are Debian, so the libc half of the
/// release triple is always gnu.
.Platform = (#Struct {
    .arch = String
    .os   = String
})

/// x86_64_linux is the platform the pinned distributions target.
.x86_64_linux = (Platform {
    .arch = "x86_64"
    .os   = "linux"
})

/// linuxTriple spells a Platform the way both projects name their linux-gnu
/// release assets, e.g. "x86_64-unknown-linux-gnu".
linuxTriple = \(platform: Platform) String {
    (#flatten (#list [platform.arch, "-unknown-", platform.os, "-gnu"]))
}

/// uvTopDir is the directory a uv tarball unpacks into, e.g.
/// "uv-x86_64-unknown-linux-gnu".
uvTopDir = \(platform: Platform) String {
    (#flatten (#list ["uv-", (linuxTriple platform)]))
}

/// uvTarballName is uv's distribution archive's file name for `platform`,
/// e.g. "uv-x86_64-unknown-linux-gnu.tar.gz".
uvTarballName = \(platform: Platform) String {
    (#flatten (#list [(uvTopDir platform), ".tar.gz"]))
}

/// uvUrl is the pinned uv release tarball's download URL.
uvUrl = \(platform: Platform, ver: UvVersion) String {
    (#flatten (#list [
        "https://github.com/astral-sh/uv/releases/download/",
        ver.tag,
        "/",
        (uvTarballName platform),
    ]))
}

/// pythonTopDir is the directory a python-build-standalone install_only
/// tarball unpacks into; every release uses the same name.
pythonTopDir = (String "python")

/// pythonTarballName is the CPython archive's file name for `platform` and
/// `ver`, e.g.
/// "cpython-3.14.7+20260929-x86_64-unknown-linux-gnu-install_only.tar.gz".
pythonTarballName = \(platform: Platform, ver: PythonVersion) String {
    (#flatten (#list [
        "cpython-",
        ver.tag,
        "+",
        ver.release,
        "-",
        (linuxTriple platform),
        "-install_only.tar.gz",
    ]))
}

/// pythonUrl is the pinned python-build-standalone release tarball's download
/// URL.
pythonUrl = \(platform: Platform, ver: PythonVersion) String {
    (#flatten (#list [
        "https://github.com/astral-sh/python-build-standalone/releases/download/",
        ver.release,
        "/",
        (pythonTarballName platform ver),
    ]))
}

/// uvDist downloads the uv distribution pinned by `ctx` (ctx.platform and
/// ctx.uv) through the download executor, expands the gzip-compressed tar into
/// a wantfs tree, then re-roots it so its top-level directory (e.g.
/// "uv-x86_64-unknown-linux-gnu") becomes the container root. The result is
/// the static `uv` and `uvx` binaries; mount it at /uv.
.uvDist = \(ctx: Ctx) b.FS {
    archive = (b.downloadTree ctx.jc {
        .urls        = [(uvUrl ctx.platform ctx.uv)]
        .hash        = ctx.uv.hash
        .algo        = "sha256"
        .format      = b.ArchiveFormat.tar
        .compression = b.CompressionFormat.gzip
    })

    (b.pickRoot ctx.jc archive (uvTopDir ctx.platform))
}

/// pythonDist downloads the CPython distribution pinned by `ctx` (ctx.platform
/// and ctx.python) through the download executor, expands the gzip-compressed
/// tar into a wantfs tree, then re-roots it so its top-level directory
/// ("python") becomes the container root. The result is a self-contained
/// interpreter with bin/python3, lib/python3.x, and include/; mount it at
/// /python. It is relocatable as long as it is always mounted at the same
/// path, because a venv records the interpreter path it was created with.
.pythonDist = \(ctx: Ctx) b.FS {
    archive = (b.downloadTree ctx.jc {
        .urls        = [(pythonUrl ctx.platform ctx.python)]
        .hash        = ctx.python.hash
        .algo        = "sha256"
        .format      = b.ArchiveFormat.tar
        .compression = b.CompressionFormat.gzip
    })

    (b.pickRoot ctx.jc archive pythonTopDir)
}
