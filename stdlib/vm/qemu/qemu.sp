b = (#import "build")

/// qemu.sp gives the QEMU VMM a pinned distribution, mirroring lang/zig and
/// lang/go: a Ctx names the platform and version, and dist fetches and
/// re-roots the pinned release. QEMU has no official binary distribution, so
/// the pinned release is the source tarball (see dist.sp); building and
/// running it are later work.

/// Ctx defines a QEMU environment: the job port any build spawns through, the
/// resource ceiling it runs under, and the platform and version of the
/// distribution to fetch. Callers set it up once with new and hand it to
/// dist; a later build step will read the same context.
.Ctx = (#Struct {
	.jc       = b.JobCtx
	.budget   = b.Cost
	.platform = Platform
	.version  = Version
})

/// new creates a new Ctx. `platform` and `version` select the distribution to
/// fetch (see dist); `jc` and `budget` are the job resources a build runs
/// under.
.new = \(jc: b.JobCtx, budget: b.Cost, platform: Platform, version: Version) Ctx {
	(Ctx {
		.jc       = jc
		.budget   = budget
		.platform = platform
		.version  = version
	})
}
