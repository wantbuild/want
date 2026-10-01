b = (#import "build")

/// go_twirp.sp adds Twirp code generation to the protobuf package:
/// protoc-gen-twirp turns each service in the compiled protos into a
/// <name>.twirp.go file with Protobuf and JSON clients, a server handler, and
/// the package's support code. Twirp's official generator is a Go plugin (go
/// install, see GoPlugin), pinned here; twirpBackend wires it for
/// generateGoWith, and generateGoTwirp is the common-case shorthand.

/// ProtocGenTwirp pins twitchtv/twirp's protoc-gen-twirp, the Twirp service
/// generator. twirp predates Go modules (+incompatible), so `go install`
/// resolves its dependencies when it runs; the pinned fingerprint is what
/// makes the result reproducible (a dependency bump faults with the new
/// checksum to paste).
.ProtocGenTwirp = (GoPlugin {
    .name    = "protoc-gen-twirp"
    .pkg     = "github.com/twitchtv/twirp/protoc-gen-twirp"
    .version = "v8.1.3"
    .hash    = @07b2a61c5fa876ac2c295442b5c07103abd59e570b6324fd29096941c0dadfe4
})

/// twirpArgs are the fixed protoc-gen-twirp output arguments: generate into
/// the captured output mount, with each proto's .twirp.go at its own
/// source-relative path.
twirpArgs = ((#List String) [
    "--twirp_out=/out",
    "--twirp_opt=paths=source_relative",
])

/// twirpPlugin installs the pinned protoc-gen-twirp and returns it as a
/// protobuf.Plugin ready for cmd.
.twirpPlugin = \(ctx: GoCtx) Plugin {
    (pluginOf ctx ProtocGenTwirp)
}

/// twirpBackend is the Twirp codegen backend: protoc-gen-twirp plus its
/// output arguments, ready for generateGoWith.
.twirpBackend = \(ctx: GoCtx) GoBackend {
    (GoBackend {
        .plugin = (twirpPlugin ctx)
        .args   = twirpArgs
    })
}

/// generateGoTwirp generates Go messages and Twirp service code for `protos`
/// in one protoc run and returns the generated tree: every proto produces its
/// .pb.go and, when it declares services, its .twirp.go. Generate the Twirp
/// code yourself by passing twirpBackend to generateGoWith.
.generateGoTwirp = \(ctx: GoCtx, src: b.FS, protos: (#List String)) b.FS {
    (generateGoWith ctx src [(twirpBackend ctx)] protos)
}
