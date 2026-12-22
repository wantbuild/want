---
name: want-distributions
description: Use pinned Debian or Arch root filesystems and package built artifacts for pacman with Want.
---

# Use distribution roots and packages

[Want CLI](./../../../../SKILL.md) · [Linux commands](./../SKILL.md)

## Select a root filesystem

In a planning file:

```spore
debian = (#import "want:os/linux/dist/debian")
arch = (#import "want:os/linux/dist/arch")
```

Use one of these as a command's root snapshot:

```spore
(debian.rootfs ctx.jobs)
(arch.rootfs ctx.jobs)
```

Both fetch and unpack pinned images. `rootfsWith jc budget` bounds unpacking;
`fileAt jc path` extracts a single file. Debian provides a small general Linux
userland; Arch supplies bash, pacman, and bsdtar. Package installation is not
implicitly network-enabled. For custom checked TLS downloads, mount
`debian.caRoots jc` at `/etc/ssl/certs`.

## Package an already-built program for pacman

With `build = (#import "want:build")`, `arch` imported, and `exe` a flat
single-file executable inside `.do`:

```spore
payload = (build.fsAssemble ctx.jobs [(build.ent "usr/bin/my-app" exe)])
meta = (arch.meta {
	.name = "my-app"
	.version = "1.0.0-1"
	.arch = "x86_64"
	.desc = "My application"
	.builddate = "1700000000"
	.files = payload
})
meta = (arch.withLicense meta ["MIT"])
package = (arch.package ctx.jobs meta)
(build.fileAt ctx.jobs package (arch.filename meta))
```

Use a fixed build date and include the package release in `.version` for
repeatability. The payload is rooted at the installed filesystem root; it
must already contain the compiled files and correct modes. Add metadata with
`withDepends`, `withUrl`, `withPackager`, and other `with*` helpers.
`arch.pkginfo meta` renders metadata; `arch.filename meta` gives the archive
name. `package` checks its command's exit status; use `arch.checkExit` for
custom commands over the Arch root.

If the unit file is `my-app.pkg.tar.zst.want`, export without installing:

```sh
want export /tmp/my-app.pkg.tar.zst:my-app.pkg.tar.zst
```
