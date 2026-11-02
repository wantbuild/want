/// versions.sp pins the QEMU releases this module tracks: the version tag and
/// the sha256 of the official source tarball qemu.org serves. QEMU publishes
/// only a detached GPG signature next to each tarball, not a checksum, so the
/// hash is one this module computed from the fetched bytes; downloadTree
/// verifies every byte against it, and a mismatch faults with the actual
/// checksum, which should be pasted back here.
///
/// Moving a pin is an edit to this file: define a new Version below and point
/// LATEST at it, or pass the Version to new directly to force a release this
/// module does not track.

/// v11_1_2 pins QEMU 11.1.2, the latest release at the time of writing.
.v11_1_2 = (Version {
	.tag  = "11.1.2"
	.hash = @731b5681e4bb18be313231579b8efd0296c5b015fa36dc533874b639ba838016
})
