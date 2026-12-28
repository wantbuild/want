---
name: want-vm
description: Boot a guest with explicit devices and capture its filesystem or disk outputs in Want.
---

# Boot a guest and capture outputs

[Want CLI](./../../SKILL.md) · [Linux command wrapper](./../os/linux/SKILL.md) · [WASI](./../lang/wasm/SKILL.md)

## Check host requirements

Machine-mode VM jobs use QEMU on Linux. Put the appropriate
`qemu-system-*` executable on PATH, or set `WANT_QEMU` to its directory.
Guests matching the host architecture use KVM and need access to `/dev/kvm`;
other architectures use QEMU emulation. Virtio-fs is served by Want itself;
you do not need an external virtiofsd. The separate [crosvm package](./crosvm/SKILL.md)
is a tool you can build, not the current VM executor.

```sh
WANT_QEMU=/opt/qemu/bin want build guest
want logs --logname vmm
```

## Share input files and retain guest output

Import `want:build` as `build` and `want:vm` as `vm`. Inside `.do`, with a
kernel file, an initramfs file, and an input tree named `kernel`, `initrd`, and
`src`:

```spore
res = (vm.amd64 ctx.jobs (build.budget ctx.jobs) {
	.kernel = kernel
	.kargs = []
	.initrd = (vm.some initrd)
	.devices = (vm.fsDevice [
		(vm.mount "/in" (vm.snapshot src)),
		(vm.mount "/out" (vm.output (vm.none) (B64 67108864))),
	])
	.qemu_stdout = {.log = "vmm"}
	.qemu_stderr = {.log = "vmm"}
	.outputs = [(vm.Output {.index = 1})]
})
_ = (#check res.exit_code (B8 0))
(vm.outputTree res 0)
```

The guest init must mount the virtio-fs tag `root` (for example at `/mnt`),
read `/mnt/in`, write `/mnt/out`, sync, and shut down. Output index `1` selects
the second **device**; `outputTree res 0` reads the first **captured result**.
The VMM's exit code is not your application's status: have the guest record
and validate its own status when needed. See the
[complete filesystem-sharing example](./virtiofs_smoke.want).

`linux.kernel` supplies a pinned amd64 kernel; `linux.minimalInitrd` combines
an overlay containing `/init` with busybox. `build.cpio`/`build.uncpio` pack and
unpack uncompressed newc initramfs files.

## Choose devices and write behavior

Use `snapshot` for read-only files, `overlayFS` for a writable upper layer
over a read-only lower layer (both layers are recursive `FS` specs), `drive`
for discarded scratch, and `cacheFS` only for safely reusable data.
Writable devices are captured only when selected in `.outputs`. A block
`Device` can be a pinned raw/qcow2 image, scratch disk, or copy-on-write disk;
its captured result is a flat disk image rather than `outputTree`.

`vm.arm64` and `vm.riscv64` accept the same task shape with matching guest
kernels. `netDevice` attaches a network backend; internet access requires an
explicit capability. Prefer the [Linux](./../os/linux/SKILL.md) or
[Podman](./../os/linux/podman/SKILL.md) wrappers for ordinary commands and services.
