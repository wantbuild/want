b = (#import "build")

/// Arch is a pinned AppImage runtime: the type 2 runtime release asset for one
/// instruction set architecture. It is the ELF header of every AppImage
/// `package` builds and selects the architecture the output targets; the four
/// assets of the AppImage/type2-runtime 20251108 release are pinned below. A
/// caller can construct an Arch to use a different runtime (say, a locally
/// mirrored one), as long as it is a type 2 runtime whose ELF size is its byte
/// length.
.Arch = (#Struct {
    .name = String
    .url  = String
    .hash = B256
})

/// The pinned AppImage/type2-runtime 20251108 assets. Every asset's ELF size
/// is its file length (verified for all four architectures), which is exactly
/// where the runtime looks for the appended squashfs image and where
/// `package` writes it. Moving a pin is an edit here: update the tag in the
/// URL and the hash together.
.x86_64 = (Arch {
    .name = "x86_64"
    .url  = "https://github.com/AppImage/type2-runtime/releases/download/20251108/runtime-x86_64"
    .hash = @2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d
})

.aarch64 = (Arch {
    .name = "aarch64"
    .url  = "https://github.com/AppImage/type2-runtime/releases/download/20251108/runtime-aarch64"
    .hash = @00cbdfcf917cc6c0ff6d3347d59e0ca1f7f45a6df1a428a0d6d8a78664d87444
})

.i686 = (Arch {
    .name = "i686"
    .url  = "https://github.com/AppImage/type2-runtime/releases/download/20251108/runtime-i686"
    .hash = @e72ea0b140a0a16e680713238a6f30aad278b62c4ca17919c554864124515498
})

.armhf = (Arch {
    .name = "armhf"
    .url  = "https://github.com/AppImage/type2-runtime/releases/download/20251108/runtime-armhf"
    .hash = @e9060d37577b8a29914ec12d8740add24e19ff29012fb1fa0f60daf62db0688d
})

/// runtime downloads `arch`'s pinned runtime, returning it as a flat
/// single-file FS. It is the ELF header of every AppImage `package` builds:
/// the AppImage file is these bytes followed immediately by a squashfs image,
/// and the runtime locates that image at its own ELF size. The type 2 runtime
/// is static-pie, so the finished AppImage runs on any userland of its
/// architecture, without FUSE (its extract-and-run path reads the squashfs
/// directly), and it understands the zstd squashfs that the pinned mksquashfs
/// writes.
.runtime = \(jc: b.JobCtx, arch: Arch) b.FS {
    (b.downloadFile jc {
        .urls        = ((#List String) [arch.url])
        .hash        = arch.hash
        .algo        = "sha256"
        .compression = b.CompressionFormat.none
    })
}
