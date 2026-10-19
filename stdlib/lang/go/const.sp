/// GOOS constants name every operating system Go can target. Only linux is
/// wired up by this module today (the pinned distribution and containers run
/// there); the rest are here to spell a Platform field or a withTarget target
/// explicitly, and so the vocabulary is complete.
/// target explicitly and so the vocabulary can be completed later.
.GOOS_Aix       = "aix"
.GOOS_Android   = "android"
.GOOS_Darwin    = "darwin"
.GOOS_Dragonfly = "dragonfly"
.GOOS_Freebsd   = "freebsd"
.GOOS_Illumos   = "illumos"
.GOOS_Ios       = "ios"
.GOOS_Js        = "js"
.GOOS_Linux     = "linux"
.GOOS_Netbsd    = "netbsd"
.GOOS_Openbsd   = "openbsd"
.GOOS_Plan9     = "plan9"
.GOOS_Solaris   = "solaris"
.GOOS_Wasip1    = "wasip1"
.GOOS_Windows   = "windows"

/// GOARCH constants name every architecture Go can target.
.GOARCH_386      = "386"
.GOARCH_Amd64    = "amd64"
.GOARCH_Arm      = "arm"
.GOARCH_Arm64    = "arm64"
.GOARCH_Loong64  = "loong64"
.GOARCH_Mips     = "mips"
.GOARCH_Mips64   = "mips64"
.GOARCH_Mips64le = "mips64le"
.GOARCH_Mipsle   = "mipsle"
.GOARCH_Ppc64    = "ppc64"
.GOARCH_Ppc64le  = "ppc64le"
.GOARCH_Riscv64  = "riscv64"
.GOARCH_S390x    = "s390x"
.GOARCH_Wasm     = "wasm"
