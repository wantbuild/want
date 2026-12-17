---
name: want-protobuf
description: Generate protobuf messages, Go service stubs, and descriptor sets with Want.
---

# Generate protobuf code

[Want CLI](./../../../SKILL.md) · [Go builds](./../../lang/go/SKILL.md)

## Generate Go messages from a proto

For `api/hello.proto` at the module root, save as `protobuf.wants`:

```spore
build = (#import "want:build")
paths = (#import "want:build/paths")
go = (#import "want:lang/go")
protobuf = (#import "want:codec/protobuf")

.targets = [{
	.input = [(paths.prefix "api/")]
	.output = [(paths.suffix ".pb.go")]
	.do = \(ctx: build.Ctx) build.FS {
		budget = (build.budget ctx.jobs)
		pb = (protobuf.new ctx.jobs budget protobuf.linux_amd64 protobuf.LATEST)
		gtx = (go.new ctx.jobs budget go.linux_amd64 go.LATEST)
		gctx = (protobuf.newGo pb gtx)
		(protobuf.generateGo gctx ctx.input ["api/hello.proto"])
	}
}]
```

The proto needs a `go_package` option. Include imported `.proto` files in the
inputs. Outputs keep source-relative paths. Before materializing, add
`*.pb.go` to `.wantignore`:

```sh
want generate 'api/*'
```

For a planning file in a subdirectory, re-root `ctx.input` to that directory
before calling protoc: `.wants` results are relative to the file's parent.
See the [complete example](./../../../example/protobuf-go/protobuf.wants).

## Add service generators

Replace the `generateGo` call with:

```spore
(protobuf.generateGoWith gctx ctx.input [
	(protobuf.grpcBackend gctx),
	(protobuf.twirpBackend gctx),
] ["api/hello.proto"])
```

Declare and ignore `.twirp.go` outputs too. `generateGoGrpc` and
`generateGoTwirp` are single-backend shorthands. Plugins are pinned and built
with the Go context; use `installPlugin`/`pluginOf` for additional Go plugins.

## Produce descriptors or another language

With `pb` configured as above:

```spore
(protobuf.descriptorSet pb ctx.input ["api/hello.proto"])
```

For built-in generators use `protobuf.run pb src args`; for arbitrary plugins
use `protobuf.cmd pb src plugins args`. Both return a command result: call
`protobuf.checkExit (res 0)` before returning `((res 1) 1)`. Use `withEnv` to
configure protoc, `withCtx`/`withGo` to change a Go generator context, and
[dist.sp](./dist.sp) for explicit protoc versions.
