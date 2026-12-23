build = (#import "build")

/// Package is one pinned Alpine package fetched as an APK tree.
.Package = (#Struct {
	.name = String
	.url  = String
	.hash = B256
})

/// packages is the pinned Alpine package closure for podman, with the
/// minirootfs supplying the base packages. Split into #concat groups because
/// list literals are capped at 32 elements.
packages = (#concat
[
	(Package {.name = "aardvark-dns" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/community/x86_64/aardvark-dns-1.16.0-r0.apk" .hash = (B256 @edc4be51bb8b73ca09361eee9de2ad8d3efed32ac2d2e18f5959451decc9ba37)}),
	(Package {.name = "alpine-baselayout" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/alpine-baselayout-3.7.2-r0.apk" .hash = (B256 @6e55ad7baa87468244e7919c7556e96abc5da05576cabd8b879a019c6d43e1b6)}),
	(Package {.name = "alpine-baselayout-data" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/alpine-baselayout-data-3.7.2-r0.apk" .hash = (B256 @e6bdc54b720b4053a60aad2610fdc7b7bcc61b4ba818b650fad4f216dcf98c81)}),
	(Package {.name = "alpine-keys" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/alpine-keys-2.6-r0.apk" .hash = (B256 @a6d92d54856452e1d442e1d20820215c4829e6049c1944a5e65d8dacc55a07ed)}),
	(Package {.name = "brotli-libs" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/brotli-libs-1.2.1-r0.apk" .hash = (B256 @cf3dc08928958bb42fe71c07a179ca33adb9e2c341daa29d88777061956d84f5)}),
	(Package {.name = "catatonit" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/community/x86_64/catatonit-0.2.1-r0.apk" .hash = (B256 @5dd74b8206298c98bd49e55cee82a39abcca5da4b742845afbcf129fcb89936b)}),
	(Package {.name = "conmon" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/community/x86_64/conmon-2.1.13-r0.apk" .hash = (B256 @6ad915f2d85aa7a5a33f8a005dbb507487204097d3257d3a7ac7da95d3e8a5c6)}),
	(Package {.name = "containers-common" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/community/x86_64/containers-common-0.64.2-r0.apk" .hash = (B256 @19301f0fe9e15fe484aa182bf741334bd6033be0c53d238b038f13b690ffca8a)}),
	(Package {.name = "crun" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/community/x86_64/crun-1.28-r0.apk" .hash = (B256 @9cdcc540248575aa65c48979a5ecf659ea545a1e105a10b9bc56ed7918dff1a9)}),
	(Package {.name = "gdbm" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/gdbm-1.26-r0.apk" .hash = (B256 @1a99c3ca2fbd96030a93325d50d04390e353f12584999276bdd3abcc6ab997da)}),
	(Package {.name = "glib" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/glib-2.86.5-r0.apk" .hash = (B256 @9e9fa35d0e7f7e543155720e22e54c60e726722d02e00181e698ce8f8d803b3b)}),
	(Package {.name = "gmp" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/gmp-6.3.0-r4.apk" .hash = (B256 @5aa4a73a11126f2bc757ef1fee1eddb70105bd38f2659ae93aae1fafa02a0359)}),
	(Package {.name = "gnupg-dirmngr" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/gnupg-dirmngr-2.4.9-r0.apk" .hash = (B256 @beed96f0d38952999dc9b0a5b4c8b2f2318c97e5d6116b172c1ad88420bce09e)}),
	(Package {.name = "gnupg-gpgconf" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/gnupg-gpgconf-2.4.9-r0.apk" .hash = (B256 @6beb01d1fbbe8f88c9cb8674c99e8db38de03360ca79d27367cea7422fb8ad76)}),
]
(#concat
[
	(Package {.name = "gnupg-keyboxd" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/gnupg-keyboxd-2.4.9-r0.apk" .hash = (B256 @e9e863a69e07b1ceb01aea8c62fe221091f10926a700bd4ed31d2bc36c359eb4)}),
	(Package {.name = "gnutls" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/gnutls-3.8.14-r0.apk" .hash = (B256 @909460fc85358ec5f7666fda66bd0873d0541272351c84137f1fe620302cb3d1)}),
	(Package {.name = "gpg" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/gpg-2.4.9-r0.apk" .hash = (B256 @932611033d47eae328990b8caa7d348c67dbb6dda8e46aba28e5228de4699673)}),
	(Package {.name = "gpg-agent" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/gpg-agent-2.4.9-r0.apk" .hash = (B256 @0cf024bc07230d6e80f3bec3521a6b080e41bf19751eee28c3a2d340593425b4)}),
	(Package {.name = "gpgme" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/community/x86_64/gpgme-1.24.2-r3.apk" .hash = (B256 @65ab0e5ed6a0b3b21cbbc60edc9c67b21faf29cd3b1c1d16bb26205efbf084ce)}),
	(Package {.name = "gpgsm" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/gpgsm-2.4.9-r0.apk" .hash = (B256 @1032759a744d198f45d52cea42ec40f18aec8b6e7ac8fad6405983bfc519771c)}),
	(Package {.name = "json-c" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/json-c-0.18-r1.apk" .hash = (B256 @b82b644f1a77d9d2699a8e17eccf779184e8db9075dd09f59a060731306c9a81)}),
	(Package {.name = "libassuan" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libassuan-3.0.2-r0.apk" .hash = (B256 @3eb011283c2254bad4dea00eae80a22d5eb90b6f655513a9c66f918c438895b3)}),
	(Package {.name = "libblkid" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libblkid-2.41.6-r1.apk" .hash = (B256 @e8c829016f4b82f34500b05023060d5f1eb8f06e5affadb0a4427cc26dbb58df)}),
	(Package {.name = "libbsd" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libbsd-0.12.2-r0.apk" .hash = (B256 @1252092dea853063252bbdaf9fa604819055b004ba3114b88b842fbfe44659e9)}),
	(Package {.name = "libbz2" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libbz2-1.0.8-r6.apk" .hash = (B256 @9995840a76ac97ec006259391b7a81b73b73c5cf2f462bf12bb2250afbf665b9)}),
	(Package {.name = "libcap2" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libcap2-2.78-r0.apk" .hash = (B256 @d81631e1a710f3851246516e37aeeaa875b3c921a130c1210e3643a7e24e3b2d)}),
	(Package {.name = "libeconf" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libeconf-0.8.3-r0.apk" .hash = (B256 @9a6c216b9c2bf4077bfc1ffe6986e3e69df301594b23764ed55f8003b89d2784)}),
	(Package {.name = "libffi" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libffi-3.8.3-r0.apk" .hash = (B256 @c988223d8d3c998f9e2e802f589dc4ee88f1f3288c4681780bfd4ae9175fe1c1)}),
	(Package {.name = "libgcc" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libgcc-15.2.0-r2.apk" .hash = (B256 @4279d14cbf43311312d3a7d43619f4c15ede2e46d5608ba421ed157ded57c700)}),
]
(#concat
[
	(Package {.name = "libgcrypt" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libgcrypt-1.11.2-r0.apk" .hash = (B256 @2fefae36bdc39a3c03c9a2fc137933785d9b24eb714aa58507acc6f0fa7856d5)}),
	(Package {.name = "libgpg-error" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libgpg-error-1.55-r0.apk" .hash = (B256 @3495a2bb074eced300fd722945009504aacc8167c3064685d4643c0ce817cee0)}),
	(Package {.name = "libidn2" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libidn2-2.3.8-r0.apk" .hash = (B256 @526275e11e449b99e5264e0ba32625fa12a78c426de61378f8b5cc0af5fc7014)}),
	(Package {.name = "libintl" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libintl-0.24.1-r1.apk" .hash = (B256 @03ca057fee8d344f55ff739b9f12beef8986f84a6dae36c08d7789c4f3a3b3e2)}),
	(Package {.name = "libksba" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libksba-1.6.7-r0.apk" .hash = (B256 @d2b77c37df4fee19df47ccf3c5e76d59c81607e1ebb65ffa2344feddae6f74e5)}),
	(Package {.name = "libldap" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libldap-2.6.13-r0.apk" .hash = (B256 @fbada5b9a78fc54b7b82c353cdbf897d67e45eb706239517616d75120663075d)}),
	(Package {.name = "libmd" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libmd-1.1.0-r0.apk" .hash = (B256 @704446100fb39f2699d848d97f09463dd6fdd35f3a1acb038483712e1e37f766)}),
	(Package {.name = "libmount" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libmount-2.41.6-r1.apk" .hash = (B256 @0f498b874fd1ce3a0a54c39829a4f33081358a7e6fed4c3710ebbcc4da0a5d62)}),
	(Package {.name = "libncursesw" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libncursesw-6.5_p20251123-r0.apk" .hash = (B256 @233f20a6d64d87afbc4b03ad3e7508f5d56af747508c395ba7a6c5f1033b15f0)}),
	(Package {.name = "libsasl" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libsasl-2.1.28-r9.apk" .hash = (B256 @5e24e660e819b49cffd176980da76410bf8f94349b9e942e482dd2b7b9c9312f)}),
	(Package {.name = "libseccomp" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libseccomp-2.6.2-r0.apk" .hash = (B256 @9bc39b2fb02edb40e39c6663270dd26eb787bbcaa1ebd9da0e840d01073e8f0a)}),
	(Package {.name = "libtasn1" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libtasn1-4.21.0-r0.apk" .hash = (B256 @701cfbeed52e513c22bb4533273b5d736410b945a3f7f1b2afc41b30162205cf)}),
	(Package {.name = "libunistring" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/libunistring-1.4.1-r0.apk" .hash = (B256 @eca5eb66c8ac64cca7160fb766b15e885f75d18c15d0919d0adee987a53b9473)}),
	(Package {.name = "linux-pam" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/linux-pam-1.7.1-r2.apk" .hash = (B256 @71b7526ccc7f3c1c128414b36a29cf5212a41c7f71c0b0b8c5977a5f99f4de41)}),
	(Package {.name = "ncurses-terminfo-base" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/ncurses-terminfo-base-6.5_p20251123-r0.apk" .hash = (B256 @9392f4d87fd9446c7c35dd1a29abe8e3566174e03bd75c848028e46829403f1f)}),
]
[
	(Package {.name = "netavark" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/community/x86_64/netavark-1.16.1-r0.apk" .hash = (B256 @795013f97262bd63cfabd898068b894582417180db9499966defe3e555c86d09)}),
	(Package {.name = "nettle" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/nettle-3.10.2-r0.apk" .hash = (B256 @3fb159ab1ad9688f76519b913e93de8c73a00784a9a21d7c75e633c6854f67bd)}),
	(Package {.name = "npth" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/npth-1.8-r0.apk" .hash = (B256 @fc6670339a985b1e60eb5919457fefa4b1da1838a7a3ca6ff18950e57de0dd02)}),
	(Package {.name = "p11-kit" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/p11-kit-0.26.2-r0.apk" .hash = (B256 @d757635fc2aab4a29abf16e770f1165b70abf65cca9a1175f67957917100712b)}),
	(Package {.name = "passt" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/community/x86_64/passt-2025.09.19-r1.apk" .hash = (B256 @b98c6ddd5284d4afe71370949d12e4323cde53f59d2904c112ae4aa446c2d231)}),
	(Package {.name = "pcre2" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/pcre2-10.49-r0.apk" .hash = (B256 @d8057917531ed5eead1d4ccc8dd3ef630e4d90c0587e9b9feafe56c4f954265f)}),
	(Package {.name = "pinentry" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/pinentry-1.3.2-r0.apk" .hash = (B256 @4306613e9a2f1636c3ffd51caa027e0bebf71224043a26335a27dd364217b7ae)}),
	(Package {.name = "podman" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/community/x86_64/podman-5.7.0-r6.apk" .hash = (B256 @d160171587cb323ca3cd4926f77943d49ad7dd02f43c3a0425c7e147f839774c)}),
	(Package {.name = "scanelf" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/scanelf-1.3.8-r2.apk" .hash = (B256 @6708eb12027a430614c523e6dcdca6eebcbff5b225242738a33a3a04df7f66b7)}),
	(Package {.name = "shadow-libs" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/community/x86_64/shadow-libs-4.18.0-r0.apk" .hash = (B256 @9b68e4614017cfb78c50bcf841fc663486dac875516fea0a72afeb29d87d851f)}),
	(Package {.name = "shadow-subids" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/community/x86_64/shadow-subids-4.18.0-r0.apk" .hash = (B256 @dba2556ce07825e4da14383e40968f4569b89b69c558f2589e005761a46d121e)}),
	(Package {.name = "skalibs-libs" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/skalibs-libs-2.14.4.0-r0.apk" .hash = (B256 @1f502dd6a2a69609fbecde4bbf1684cfc8aac0130275a9746fcd907f209ec4d7)}),
	(Package {.name = "sqlite-libs" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/sqlite-libs-3.54.1-r1.apk" .hash = (B256 @803006cf2eb4bd494858afa517a04aeffa5a15073b77dfae4d7880a27350ecc9)}),
	(Package {.name = "utmps-libs" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/utmps-libs-0.1.3.1-r0.apk" .hash = (B256 @8fd3aaf2c4cafd744c844eeabaea52d6dbd2b801d568eaadf4392611f48aa65e)}),
	(Package {.name = "zstd-libs" .url = "https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/zstd-libs-1.6.0-r1.apk" .hash = (B256 @6b4ba996d4d41a361bd7d1fd2cd0fedd2436d3cec5fc944d7b489ad7f5621960)}),
])))
