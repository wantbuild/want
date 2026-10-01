b = (#import "build")

/// go_grpc.sp adds Go gRPC code generation to the protobuf package:
/// protoc-gen-go-grpc turns each service in the compiled protos into a
/// _grpc.pb.go stub file next to its messages. The generator is a Go plugin
/// (go install, see GoPlugin), pinned here; grpcBackend wires it for
/// generateGoWith, and generateGoGrpc is the common-case shorthand.

/// ProtocGenGoGrpc pins google.golang.org/grpc's protoc-gen-go-grpc, the Go
/// gRPC service stub generator.
.ProtocGenGoGrpc = (GoPlugin {
    .name    = "protoc-gen-go-grpc"
    .pkg     = "google.golang.org/grpc/cmd/protoc-gen-go-grpc"
    .version = "v1.6.2"
    .hash    = @af112b0372664088244b9366498409a3ecbbee6f9e4bf42925da22f38ae1daad
})

/// grpcArgs are the fixed protoc-gen-go-grpc output arguments: generate into
/// the captured output mount, with each proto's _grpc.pb.go at its own
/// source-relative path.
grpcArgs = ((#List String) [
    "--go-grpc_out=/out",
    "--go-grpc_opt=paths=source_relative",
])

/// grpcPlugin installs the pinned protoc-gen-go-grpc and returns it as a
/// protobuf.Plugin ready for cmd.
.grpcPlugin = \(ctx: GoCtx) Plugin {
    (pluginOf ctx ProtocGenGoGrpc)
}

/// grpcBackend is the gRPC codegen backend: protoc-gen-go-grpc plus its
/// output arguments, ready for generateGoWith.
.grpcBackend = \(ctx: GoCtx) GoBackend {
    (GoBackend {
        .plugin = (grpcPlugin ctx)
        .args   = grpcArgs
    })
}

/// generateGoGrpc generates Go messages and gRPC service stubs for `protos`
/// in one protoc run and returns the generated tree: every proto produces its
/// .pb.go and, when it declares services, its _grpc.pb.go. Generate the gRPC
/// stubs yourself by passing grpcBackend to generateGoWith.
.generateGoGrpc = \(ctx: GoCtx, src: b.FS, protos: (#List String)) b.FS {
    (generateGoWith ctx src [(grpcBackend ctx)] protos)
}
