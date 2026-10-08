b = (#import "build")

/// Version is a tagged release of the protoc compiler and the sha256 of its
/// linux-x86_64 distribution zip. The hash pins one (platform, version) pair,
/// and dist verifies every fetched byte against it; pinning a different
/// platform means pinning that platform's zip hash. Moving the pin is an
/// edit to this file: update tag and hash together with a matching Platform.
.Version = (#Struct {
    .tag  = String
    .hash = B256
})

/// LATEST is the latest protoc release tracked by this module.
.LATEST = v36_2

/// v36_2 pins protoc 36.2. The hash is for the linux-x86_64 zip, the platform
/// linux_amd64 names.
.v36_2 = (Version {
    .tag  = "36.2"
    .hash = @121f6c7afe1d4d0e3ea6aab9432038599250134cbf4474cb1167d2c7decd4278
})

/// Platform is an operating system and instruction set architecture pair. It
/// selects the protoc distribution a Ctx fetches (see dist).
.Platform = (#Struct {
    .os   = String
    .arch = String
})

/// linux_amd64 is the platform the LATEST pin targets: the linux-x86_64
/// protoc release runs in the build containers on amd64 hosts.
.linux_amd64 = (Platform {
    .os   = "linux"
    .arch = "amd64"
})

/// osName maps a Platform's os to the release asset's spelling (windows is
/// "win" there).
osName = \(os: String) String {
    (#match (#eq os "windows") {
        0 => os,
        1 => "win",
    })
}

/// archName maps a Platform's arch to the release asset's spelling. The
/// release assets use the historical GOARCH names (x86_64, aarch_64, ...),
/// not the Go spellings.
archName = \(arch: String) String {
    (#match (#eq arch "amd64") {
        0 => (#match (#eq arch "arm64") {
            0 => (#match (#eq arch "386") {
                0 => (#match (#eq arch "ppc64le") {
                    0 => arch,
                    1 => "ppcle_64",
                }),
                1 => "x86_32",
            }),
            1 => "aarch_64",
        }),
        1 => "x86_64",
    })
}

/// assetPlatform spells a Platform the way the release assets do, e.g.
/// "linux-x86_64".
assetPlatform = \(platform: Platform) String {
    (#flatten (#list [(osName platform.os), "-", (archName platform.arch)]))
}

/// assetName is the distribution archive's file name for `platform` and
/// `ver`, e.g. "protoc-36.2-linux-x86_64.zip".
assetName = \(platform: Platform, ver: Version) String {
    (#flatten (#list ["protoc-", ver.tag, "-", (assetPlatform platform), ".zip"]))
}

/// url is the pinned release zip's download URL. The protoc releases live in
/// the protocolbuffers/protobuf GitHub repository.
url = \(platform: Platform, ver: Version) String {
    (#flatten (#list [
        "https://github.com/protocolbuffers/protobuf/releases/download/v",
        ver.tag,
        "/",
        (assetName platform ver),
    ]))
}

/// dist downloads the protoc distribution pinned by `ctx` (ctx.platform and
/// ctx.version) through the download executor and expands the zip into a
/// wantfs tree. The tree holds the statically linked bin/protoc plus include/
/// (the well-known types); mount it at /protoc. The zip stores protoc's
/// executable bit, but download.tree's zip expander does not carry it into
/// wantfs, so run protoc through linux.initMemfd (see protobuf.protoc), never
/// through a path init.
.dist = \(ctx: Ctx) b.FS {
    (b.downloadTree ctx.jc {
        .urls        = [(url ctx.platform ctx.version)]
        .hash        = ctx.version.hash
        .algo        = "sha256"
        .format      = b.ArchiveFormat.zip
        .compression = b.CompressionFormat.none
    })
}
