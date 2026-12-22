/// versions.sp pins everything the crosvm artifact is built from: the crosvm
/// revision, the revision of the minijail submodule its tree records (cargo
/// patches the minijail crate in from that path, so the submodule's sources
/// are part of the build), the name, version, and sha256 of every .apk the
/// dev environment installs, and the checksums of the two audited trees the
/// build consumes.
///
/// Moving a pin is an edit to this file. When a fetched tree changes, the
/// build faults with the actual checksum, which should be pasted back here.

/// crosvm is the crosvm revision to build.
.crosvm = "711f39ba855728ee93382ebda6cff6602bd9423f"

/// crosvm_cid is `crosvm` as a download.git_commit_tree commit: a sha1 object
/// id in the leading 20 bytes of a B256, zero-padded.
crosvm_cid = (B256 @711f39ba855728ee93382ebda6cff6602bd9423f000000000000000000000000)

/// crosvm_url is the repository the crosvm tree is fetched from.
crosvm_url = "https://github.com/google/crosvm"

/// minijail is the third_party/minijail revision crosvm's tree records.
.minijail = "7845d89927a82dbdcdee6276837cd0978f69ba19"

/// minijail_cid is `minijail` as a download.git_commit_tree commit.
minijail_cid = (B256 @7845d89927a82dbdcdee6276837cd0978f69ba19000000000000000000000000)

/// minijail_url is the repository the minijail tree is fetched from.
minijail_url = "https://chromium.googlesource.com/chromiumos/platform/minijail"

/// alpine_branch is the Alpine release branch the pinned .apk files were
/// published in: their download URLs are built from it (see devenv.sp). It
/// tracks the minirootfs release pinned in stdlib/os/linux/dist/alpine (v3.23);
/// move them together.
.alpine_branch = "v3.23"

/// devenvHash pins the dev-environment tree: the Alpine minirootfs plus the
/// packages `pins` names, installed offline. The install runs once and is
/// audited. The tree is a function of the minirootfs and the pinned .apk
/// files alone, so unlike an index-driven `apk add` it does not move when
/// Alpine publishes a package update.
.devenvHash = (B256 @e15833e027a1e3d1e151a9727d667b7850be22f02ddca22d494b944fac97da26)

/// vendorHash pins the vendored crate tree `cargo vendor` produces for the
/// pinned crosvm revision and toolchain.
.vendorHash = (B256 @1ba0d6a62b788d9afacfb971ba6da74efb27c771430cee5e399015792eda0e91)

/// ApkPin pins one .apk file: the package name, its Alpine
/// version-revision, and the sha256 of the .apk as served.
.ApkPin = (#Struct {
	.name    = String
	.version = String
	.hash    = B256
})

/// pins is the dev environment's package closure, frozen: the packages the
/// crosvm build needs (build-base, linux-headers, libcap-dev, libcap-static,
/// clang21-dev, python3, pkgconf) and everything apk installs with them, each
/// pinned by name, version-revision, and the sha256 of the .apk as served.
///
/// The closure was resolved once against the v3.23 main index and never gets
/// re-resolved: the install reads exactly these files. An index-driven
/// install would follow the branch's package updates, so the captured tree
/// (and devenvHash) would change whenever Alpine published anything; this
/// list only moves when a pin here is edited. All of the closure is in main,
/// so a pin's URL follows from its name and version (see devenv.sp).
.pins = (#concat
	((#List ApkPin) [
	(ApkPin {
		.name    = "binutils"
		.version = "2.45.1-r0"
		.hash    = (B256 @aa14316996719d126cd1c3edee159a7f477c788ed0c1e6228ddb4df9cdc391dc)
	}),
	(ApkPin {
		.name    = "build-base"
		.version = "0.5-r3"
		.hash    = (B256 @d8516466765870157591696f144cb32785b575d8b851254100a93cf8dd913d10)
	}),
	(ApkPin {
		.name    = "clang21"
		.version = "21.1.2-r2"
		.hash    = (B256 @facf1d8c08c7b3af6b150664769e1fd7addf3929cfd023f5c2bd1219555e630e)
	}),
	(ApkPin {
		.name    = "clang21-dev"
		.version = "21.1.2-r2"
		.hash    = (B256 @aa80fd8a9b3bec1c679e105f05539e771ecc9ada9dbcc8a9847345d9425ef025)
	}),
	(ApkPin {
		.name    = "clang21-extra-tools"
		.version = "21.1.2-r2"
		.hash    = (B256 @bb1652bf40a39c52d655d20a01b1ea444a465c422a596bde04206e28d0b4b8cb)
	}),
	(ApkPin {
		.name    = "clang21-headers"
		.version = "21.1.2-r2"
		.hash    = (B256 @2176973a4efb7a250e60f59e2be0ab867a4ec9ba97d594f7e59b617d7db7f902)
	}),
	(ApkPin {
		.name    = "clang21-libclang"
		.version = "21.1.2-r2"
		.hash    = (B256 @10652c76b6dc2e1c5e857cd5a6bddc65af0e67ea163890dd61fb1980ed9dbee8)
	}),
	(ApkPin {
		.name    = "clang21-libs"
		.version = "21.1.2-r2"
		.hash    = (B256 @ac8adc660c57477719226d87e1825a771930ad94c1dcbc583a229f4092f854c1)
	}),
	(ApkPin {
		.name    = "file"
		.version = "5.46-r2"
		.hash    = (B256 @634b19688837316f83b440c0f3ba6f35c90c308cdb9163fb8acd7e8b41b154d1)
	}),
	(ApkPin {
		.name    = "fortify-headers"
		.version = "1.1-r5"
		.hash    = (B256 @2163524765f6c7536ec0bab40d74e8521e6effc4aa2a9fbe16b2cf1c130d7393)
	}),
	(ApkPin {
		.name    = "g++"
		.version = "15.2.0-r2"
		.hash    = (B256 @2519885a63d85f3b6c8771464ec0bf6d44def11b93b5ad987ffc4a1e14cd51df)
	}),
	(ApkPin {
		.name    = "gcc"
		.version = "15.2.0-r2"
		.hash    = (B256 @039886b6ad6e36a040a18db0ffa898f8ad1d0fc69eadd49d3c77270eafdc5e7e)
	}),
	(ApkPin {
		.name    = "gdbm"
		.version = "1.26-r0"
		.hash    = (B256 @1a99c3ca2fbd96030a93325d50d04390e353f12584999276bdd3abcc6ab997da)
	}),
	(ApkPin {
		.name    = "gmp"
		.version = "6.3.0-r4"
		.hash    = (B256 @5aa4a73a11126f2bc757ef1fee1eddb70105bd38f2659ae93aae1fafa02a0359)
	}),
	(ApkPin {
		.name    = "isl25"
		.version = "0.25-r2"
		.hash    = (B256 @118c2ab166bfe7ccdf01308a85ae959b27bcc165bb9bd7f86bd162428a0acb6a)
	}),
	(ApkPin {
		.name    = "jansson"
		.version = "2.14.1-r0"
		.hash    = (B256 @6dc100ea8b420ed1adabe13553325620afd9fbcae9b62de5b63c9bae0b7c2e91)
	}),
	(ApkPin {
		.name    = "libatomic"
		.version = "15.2.0-r2"
		.hash    = (B256 @81fe3f7d9935ba883bc84f4622b2738a4e9a646d0ae7c1f944fd4b799bc768f2)
	}),
	(ApkPin {
		.name    = "libbz2"
		.version = "1.0.8-r6"
		.hash    = (B256 @9995840a76ac97ec006259391b7a81b73b73c5cf2f462bf12bb2250afbf665b9)
	}),
	(ApkPin {
		.name    = "libcap-dev"
		.version = "2.78-r0"
		.hash    = (B256 @622723f95ecc80a8a5f62c82a5f85b06fb46a69b76774e6784687b9f982e710c)
	}),
	(ApkPin {
		.name    = "libcap-static"
		.version = "2.78-r0"
		.hash    = (B256 @cf52fe7b008f462b490b8a20f6105e624354aa2c73f645040ac265980faa2245)
	}),
	(ApkPin {
		.name    = "libcap2"
		.version = "2.78-r0"
		.hash    = (B256 @d81631e1a710f3851246516e37aeeaa875b3c921a130c1210e3643a7e24e3b2d)
	}),
	(ApkPin {
		.name    = "libcrypto3"
		.version = "3.5.9-r0"
		.hash    = (B256 @9c82c86f051f3372445ecdbae5068ccc39dbc423ba8f779eaa84549fef1cfc77)
	}),
	(ApkPin {
		.name    = "libexpat"
		.version = "2.10.0-r0"
		.hash    = (B256 @3a9ab8d1b66d1b76c6b41d24501ab61057efa3993f7b85cf3ff043b749e06e6e)
	}),
	(ApkPin {
		.name    = "libffi"
		.version = "3.5.2-r0"
		.hash    = (B256 @0b3473a1468bed5fbb913a1ffa121e253080b21b013fe47e0300bd7e85224e76)
	}),
	(ApkPin {
		.name    = "libgcc"
		.version = "15.2.0-r2"
		.hash    = (B256 @4279d14cbf43311312d3a7d43619f4c15ede2e46d5608ba421ed157ded57c700)
	}),
	(ApkPin {
		.name    = "libgomp"
		.version = "15.2.0-r2"
		.hash    = (B256 @7eda0581da0d10365e9ebd62f9b4e3a973cd2b791d6a174d2f7a1150c2753d64)
	}),
])
	((#List ApkPin) [
	(ApkPin {
		.name    = "libmagic"
		.version = "5.46-r2"
		.hash    = (B256 @b23d3cffbba8b1d0c1aeb36d4b44bd549f69bd0ef4fd37422c7dc165954902e0)
	}),
	(ApkPin {
		.name    = "libncursesw"
		.version = "6.5_p20251123-r0"
		.hash    = (B256 @233f20a6d64d87afbc4b03ad3e7508f5d56af747508c395ba7a6c5f1033b15f0)
	}),
	(ApkPin {
		.name    = "libpanelw"
		.version = "6.5_p20251123-r0"
		.hash    = (B256 @43b7346857c51ef2426fc4953177d4fa0ef4703d412215744fcd4bc96e6facfd)
	}),
	(ApkPin {
		.name    = "libssl3"
		.version = "3.5.9-r0"
		.hash    = (B256 @b5ad11f5955b3b7ddfd8c32e8c1fdd79878d208bb4dfa9bbd8f35ddc59187242)
	}),
	(ApkPin {
		.name    = "libstdc++"
		.version = "15.2.0-r2"
		.hash    = (B256 @d4be2967a06d78b499f5e136323f4ebe51ad367b381933b3369539499c4f5752)
	}),
	(ApkPin {
		.name    = "libstdc++-dev"
		.version = "15.2.0-r2"
		.hash    = (B256 @dee79044d2efdc6229896971fc86fd481c554eb0c3cd3ad337bf3d6356c08b49)
	}),
	(ApkPin {
		.name    = "libxml2"
		.version = "2.13.9-r1"
		.hash    = (B256 @1af363248efb54914993bbd516c89878c2b5b0c53be0c78bb43d5a3e9a8ceda6)
	}),
	(ApkPin {
		.name    = "linux-headers"
		.version = "6.16.12-r0"
		.hash    = (B256 @fc83eea0ee6c438b6ca5fd5ee67a64728a6f23580584b19c522fcbff550af80b)
	}),
	(ApkPin {
		.name    = "llvm21-libs"
		.version = "21.1.2-r1"
		.hash    = (B256 @a77fe85f4deb73621739a04918badeeee85b1b6e4963186a9bdacde4a46e7db8)
	}),
	(ApkPin {
		.name    = "llvm21-linker-tools"
		.version = "21.1.2-r1"
		.hash    = (B256 @3de17ea63c1014fa6329d89363e54a54624d40f9fa49d0cc32902276cb19c892)
	}),
	(ApkPin {
		.name    = "make"
		.version = "4.4.1-r3"
		.hash    = (B256 @db47019dc9ebbfec1c0224efb8c30b3e26f22728b6f433b492af57da622787d5)
	}),
	(ApkPin {
		.name    = "mpc1"
		.version = "1.3.1-r1"
		.hash    = (B256 @114dcb18a4e5c7739fdab19414e156295c2783d56cdd226bcee4b5afc6a88c76)
	}),
	(ApkPin {
		.name    = "mpdecimal"
		.version = "4.0.1-r0"
		.hash    = (B256 @51554fc6064cc7e595c9f331e6ea4ca87b62aad0d08b9bb9b441655a994a92e1)
	}),
	(ApkPin {
		.name    = "mpfr4"
		.version = "4.2.2-r0"
		.hash    = (B256 @4361c9084ae95e3987cee87fed35bbaca10c75907eb1900365707196d250bdc8)
	}),
	(ApkPin {
		.name    = "musl"
		.version = "1.2.5-r24"
		.hash    = (B256 @d49d703392f1a6d2fe822db1b57e61735063077e1ad846d5f40d79fe507ec727)
	}),
	(ApkPin {
		.name    = "musl-dev"
		.version = "1.2.5-r24"
		.hash    = (B256 @9a45a27051991319c020abd2e4f300f01b85febd745634d9e71cdbf133363448)
	}),
	(ApkPin {
		.name    = "ncurses-terminfo-base"
		.version = "6.5_p20251123-r0"
		.hash    = (B256 @9392f4d87fd9446c7c35dd1a29abe8e3566174e03bd75c848028e46829403f1f)
	}),
	(ApkPin {
		.name    = "patch"
		.version = "2.8-r0"
		.hash    = (B256 @e7104a7dd5c4a8a0e4a1df2ff8ff0fd9a1587d8de791dffc18d8dae1c0e7ec3f)
	}),
	(ApkPin {
		.name    = "pkgconf"
		.version = "2.5.1-r0"
		.hash    = (B256 @01244a680c1db46539f7e6160ba56476a18f53aefb86cc18354c8d283b6dda71)
	}),
	(ApkPin {
		.name    = "python3"
		.version = "3.12.16-r0"
		.hash    = (B256 @0f107d0a2179138115b2c41537f381f642c1181d1f004d9e90898adcfb475d57)
	}),
	(ApkPin {
		.name    = "readline"
		.version = "8.3.1-r0"
		.hash    = (B256 @6d29b98eafff4aebaed4e61fca8329fbf7b26489a29fefc1d4462610d687303b)
	}),
	(ApkPin {
		.name    = "sqlite-libs"
		.version = "3.53.4-r0"
		.hash    = (B256 @414be12c879052f4614a42a10fc12af67a88ba49e8e1e33f78cd9ddbbdb13fee)
	}),
	(ApkPin {
		.name    = "xz-libs"
		.version = "5.8.4-r0"
		.hash    = (B256 @3c8cc415e88c2a097543d9ee828081ec1905e7d0f57a319c8896269b0e00a672)
	}),
	(ApkPin {
		.name    = "zlib"
		.version = "1.3.2-r1"
		.hash    = (B256 @ee62e1864c235901e2aa4d1868c7ae8f7cc5d0740a98c48a2525332eb4bfda73)
	}),
	(ApkPin {
		.name    = "zstd-libs"
		.version = "1.5.7-r2"
		.hash    = (B256 @d5fcc58f7f071a5658d97b09838668e4443203217631992915b8e60656904104)
	}),
]))
