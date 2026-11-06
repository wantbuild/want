/// versions.sp pins the Zig toolchain vmzig builds with. It is a copy of
/// stdlib/lang/zig/versions.sp so vmzig can carry its own Zig dist without
/// importing the lang/zig package (which imports linux). Moving a pin is an
/// edit to this file.
.v0_16_0 = (Version {
	.tag  = "0.16.0"
	.hash = @70e49664a74374b48b51e6f3fdfbf437f6395d42509050588bd49abe52ba3d00
})
.v0_17_0 = (Version {
	.tag  = "0.17.0"
	.hash = @1cbe9df9f27e6b78d14ccbca43b6703a404ef79ef1c463de901d7f088d4e2026
})

/// LATEST is the toolchain vmzig builds with by default.
.LATEST = v0_17_0
