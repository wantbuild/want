b      = (#import "build")
go     = (#import "go")
linux  = (#import "linux")
debian = (#import "linux/dist/debian")

/// go.sp adds Go code generation to the protobuf package. GoCtx pairs a
/// protobuf.Ctx (the pinned protoc) with a go.Ctx: the pinned Go toolchain
/// builds protoc plugins from source with `go install`, and the plugin
/// executables then ride into protoc's container as protobuf.Plugins. The
/// generated Go sources come out of generateGo/generateGoWith; compiling them
/// is the go library's job (fetch the runtime module cache with go.pkg, then
/// go.build).
///
/// Codegen backends live in sibling files: go_grpc.sp pins protoc-gen-go-grpc
/// and go_twirp.sp pins protoc-gen-twirp, each exposing a GoBackend for
/// generateGoWith. A plugin the library does not pin plugs in the same way
/// through pluginOf (or through protobuf.cmd directly, for non-Go plugins).
///
/// Moving a plugin pin is an edit to the file that owns it: update the
/// GoPlugin's version and hash together (a failed build reports the actual
/// fingerprint).

/// GoPlugin pins one Go protoc plugin: the binary `go install` produces, the
/// main package to install it from, the module version to install, and the
/// sha256 fingerprint of the installed executable under the context's pinned
/// Go toolchain. Because download.checked audits the installed tree, the
/// fingerprint also depends on the Go toolchain pin and its fixed
/// GOMODCACHE path; moving either faults with the new checksum to paste here.
.GoPlugin = (#Struct {
    .name    = String
    .pkg     = String
    .version = String
    .hash    = B256
})

/// ProtocGenGo pins google.golang.org/protobuf's protoc-gen-go, the Go
/// message generator every generate call runs.
.ProtocGenGo = (GoPlugin {
    .name    = "protoc-gen-go"
    .pkg     = "google.golang.org/protobuf/cmd/protoc-gen-go"
    .version = "v1.36.12"
    .hash    = @0ac571b25724650b04bbabc6f246b481bfa43653319f801fa638dbf398f5d01e
})

/// GoCtx is a Go protobuf environment: a protobuf.Ctx (protoc pin, job port,
/// limits, env) and the go.Ctx whose pinned toolchain builds the protoc
/// plugins. Which plugins a task runs is not part of the environment; pins
/// live with their generators and generateGoWith selects them per call. Only
/// the go context's platform, version, and env participate in plugin
/// installs; its module cache is unused here (the plugin build fetches its
/// own dependencies). The toolchain must target the platform its plugins run
/// on (the container platform), so a retargeting env (GOOS/GOARCH via
/// go.withTarget) is not allowed: it would build the wrong binaries, which
/// the pinned fingerprint rejects.
.GoCtx = (#Struct {
    .pb = Ctx
    .go = go.Ctx
})

/// newGo combines a protobuf.Ctx and a go.Ctx.
.newGo = \(pb: Ctx, gctx: go.Ctx) GoCtx {
    (GoCtx {
        .pb = pb
        .go = gctx
    })
}

/// withCtx returns the context with its protobuf.Ctx rebound to `pb`.
.withCtx = \(ctx: GoCtx, pb: Ctx) GoCtx {
    (GoCtx {
        .pb = pb
        .go = ctx.go
    })
}

/// withGo returns the context with its Go toolchain context rebound to `gctx`.
.withGo = \(ctx: GoCtx, gctx: go.Ctx) GoCtx {
    (GoCtx {
        .pb = ctx.pb
        .go = gctx
    })
}

/// InstallPin is the download.checked input behind installPlugin: every input
/// that affects the installed binary — the plugin pin, the Go toolchain's
/// platform and version, and its environment — so a different toolchain or
/// env keys a different task. The callback must be a plain Proc with no
/// captures, so these ride in the pin and fetchPlugin rebuilds its Ctx from
/// the callback's job port.
InstallPin = (#Struct {
    .plugin   = GoPlugin
    .platform = go.Platform
    .version  = go.Version
    .env      = (#List String)
})

/// pkgAt spells a plugin's `go install` argument: the main package path and
/// its module version.
pkgAt = \(p: GoPlugin) String {
    (#flatten (#list [p.pkg, "@", p.version]))
}

/// installScript runs the plugin install. A Debian userland supplies `sh`;
/// the pinned Go distribution lives at /usr/local/go. GOBIN=/out captures the
/// installed binary from the output mount. The container's /etc comes from
/// the writable rootfs overlay, so writing resolv.conf gives it a resolver
/// (the network proxy forwards the UDP query to the real resolver). The
/// single quotes inside are literal shell quoting (the spore string is
/// delimited by double quotes).
installScript = \(p: GoPlugin) String {
    (#flatten (#list [
        "echo 'nameserver 1.1.1.1' > /etc/resolv.conf; exec /usr/local/go/bin/go install ",
        (pkgAt p),
    ]))
}

/// fetchPlugin is the download.checked callback behind installPlugin: it
/// takes the callback context (jobs + internet) and the opaque pin (an
/// InstallPin), rebuilds the go Ctx from the callback's job port and the
/// pin's platform/version, and runs `go install pkg@version` in a
/// network-enabled Debian container with the pinned Go distribution at
/// /usr/local/go and the pinned CA roots at /etc/ssl/certs so the module
/// fetch can verify TLS. The installed binary is captured from the /out mount
/// (GOBIN) and returned. It is a capture-free Proc so the download executor
/// can apply it directly.
fetchPlugin = \(dc: b.DownloadCtx, pin: AnyValue) b.FS {
    p     = (#unwrapAnyValue InstallPin pin)
    jc    = dc.jobs
    gctx  = (go.new jc (b.limits jc) p.platform p.version)
    deb   = (debian.rootfs jc)
    roots = (debian.caRoots jc)
    tool  = (go.dist gctx)
    res   = (linux.run jc {
        .init    = (linux.initPath "/bin/sh")
        .args    = ["/bin/sh", "-c", (installScript p.plugin)]
        .env     = (#concat p.env ((#List String) [
            "PATH=/usr/local/go/bin:/usr/bin:/bin",
            "GOROOT=/usr/local/go",
            "GOPATH=/state/gopath",
            "GOMODCACHE=/state/gomodcache",
            "GOCACHE=/state/gocache",
            "GOBIN=/out",
            "GOTOOLCHAIN=local",
            "CGO_ENABLED=0",
            "HOME=/tmp",
            "TMPDIR=/tmp",
        ]))
        .wd      = "/tmp"
        .mounts  = [
            // The root is writable: the snapshot is the read-only lower and a
            // small tmpfs upper takes the container's rootfs writes.
            (linux.mount "/" (linux.overlay (linux.snapshot deb) (linux.tmpfs 10000000))),
            (linux.mount "/etc/ssl/certs" (linux.snapshot roots)),
            (linux.mount "/usr/local/go" (linux.snapshot tool)),
            (linux.mount "/out" (linux.output)),
            // The install caches stay per-run (a drive): the returned binary
            // is content-pinned by download.checked, so a warm cache can only
            // reject a tree it would otherwise reproduce.
            (linux.mount "/state" (linux.drive 8589934592)),
            (linux.mount "/tmp" (linux.drive 8589934592)),
            (linux.mount "/proc" (linux.procfs)),
            (linux.mount "/dev" (linux.emptyDir)),
            (linux.mount "/dev/null" (linux.devNull)),
        ]
        .network = [
            (linux.net "eth0" (linux.internet dc.internet)),
        ]
        .stdin   = (linux.stdinNull)
        .stderr  = (linux.outputLog)
        .stdout  = (linux.outputLog)
    })

    ((res 1) 1)
}

/// installPlugin builds one pinned plugin with `go install pkg@version` under
/// the context's Go toolchain in a network-enabled container and returns the
/// GOBIN tree: the installed executable at its name. The result is audited by
/// download.checked against p.hash; on a checksum mismatch the build faults
/// with the actual fingerprint, which should be pasted back into the pin.
.installPlugin = \(ctx: GoCtx, p: GoPlugin) b.FS {
    pin = (InstallPin {
        .plugin   = p
        .platform = ctx.go.platform
        .version  = ctx.go.version
        .env      = ctx.go.env
    })

    (b.downloadChecked ctx.pb.jc {
        .fs    = fetchPlugin
        .input = (#anyValue pin)
        .hash  = p.hash
    })
}

/// pluginOf installs the pinned plugin `p` under the context's Go toolchain
/// and returns it as a protobuf.Plugin ready for cmd. It is the generic
/// primitive behind the per-backend helpers (goPlugin, grpcPlugin,
/// twirpPlugin) and the way to run a plugin the library does not pin.
.pluginOf = \(ctx: GoCtx, p: GoPlugin) Plugin {
    (plugin p.name (b.fileAt ctx.pb.jc (installPlugin ctx p) p.name))
}

/// goPlugin installs the context's pinned protoc-gen-go (the message
/// generator every generate call runs) and returns it as a protobuf.Plugin.
.goPlugin = \(ctx: GoCtx) Plugin {
    (pluginOf ctx ProtocGenGo)
}

/// GoBackend is one Go codegen backend: a protoc plugin executable plus the
/// output arguments that direct its generated files into the captured /out
/// mount. generateGoWith always runs protoc-gen-go (the messages) and every
/// backend in its list in one protoc run, so combinations are values, not
/// functions: [gRPC] and [gRPC, Twirp] are the same call.
.GoBackend = (#Struct {
    .plugin = Plugin
    .args   = (#List String)
})

/// goArgs are the fixed protoc-gen-go output arguments: generate into the
/// captured output mount, with each proto's .pb.go at its own source-relative
/// path.
goArgs = ((#List String) [
    "--go_out=/out",
    "--go_opt=paths=source_relative",
])

/// generateGoWith generates Go messages plus one output per backend for
/// `protos` (paths relative to the root of src), all in one protoc run, and
/// returns the generated tree. protoc-gen-go always runs, producing each
/// proto's .pb.go at its own source-relative path; each backend contributes
/// its plugin (mounted at /plugins/<name> and passed as
/// --plugin=<name>=/plugins/<name> by cmd) and its output arguments. A failed
/// protoc run faults the build instead of returning a partial tree.
.generateGoWith = \(ctx: GoCtx, src: b.FS, backends: (#List GoBackend), protos: (#List String)) b.FS {
    plugins = (#concat ((#List Plugin) [(goPlugin ctx)])
        (#map backends \(backend: GoBackend) Plugin {backend.plugin}))
    extra   = (#flatten (#map backends \(backend: GoBackend) (#List String) {backend.args}))
    res     = (cmd ctx.pb src plugins (#concat goArgs (#concat extra protos)))
    _ = (checkExit (res 0))

    ((res 1) 1)
}

/// generateGo generates the Go messages for `protos` (paths relative to the
/// root of src) and returns the generated tree: every proto produces a .pb.go
/// at the same path. Protos must declare option go_package, or the caller
/// must pass a module mapping; use generateGoWith for service backends and
/// protobuf.cmd for options beyond the defaults. A failed protoc run faults
/// the build instead of returning a partial tree.
.generateGo = \(ctx: GoCtx, src: b.FS, protos: (#List String)) b.FS {
    (generateGoWith ctx src [] protos)
}
