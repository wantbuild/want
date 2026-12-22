---
name: want-git
description: Fetch pinned Git commit trees and use Git tools or revision metadata in Want builds.
---

# Use Git inputs

[Want CLI](./../../SKILL.md) · [Build recipes](./../build/SKILL.md)

## Fetch exactly one commit

In a planning file, import `build` and `git`:

```spore
build = (#import "want:build")
git = (#import "want:git")
```

Inside `.do`, with `commit` a pinned `B256` object ID:

```spore
src = (git.dlCommitTree ctx.jobs {
	.url = "https://github.com/madler/zlib.git"
	.commit = commit
})
(build.fileAt ctx.jobs src "README")
```

For a SHA1 commit, append 24 hexadecimal zeroes to the 40-character commit ID
(20 digest bytes + 12 zero bytes); SHA256 IDs use all 32 bytes. The fetch is
shallow and returns the commit's files, not a `.git` directory. Gitlink entries
are skipped: fetch submodule repositories separately if needed. See the
[complete pinned example](./../../example/git-commit/build.want).

To expose a fetched Spore dependency under a namespace, wrap the fetch in a
`WANT` dependency procedure. Import `want:git` as `git`, and define `repoURL`
and `commit` for that dependency:

```spore
.deps = [
	{"want", \(_: Ctx) FS LATEST},
	{"vendor", \(ctx: Ctx) FS {
		(git.dlCommitTree ctx.jobs {.url = repoURL .commit = commit})
	}},
]
```

Planning files can then import its packages as `vendor:package/path`.

## Put Git in a command environment

Inside `.do`, using the [Linux helpers](./../os/linux/SKILL.md):

```spore
tool = (git.tool ctx.jobs)
(linux.mount "/git" (linux.snapshot tool))
```

This is one entry in a command's `.mounts` list. Set `PATH=/git:/usr/bin:/bin`
and `GIT_TEMPLATE_DIR=/tmp` (an existing directory). The binary is pinned;
mounting it does not grant networking. Use checked downloads for remote inputs.

## Read the revision being built

`want build-git HEAD` supplies a `git` entry in `ctx.metadata`; workspace
builds leave that namespace empty. With `ns = (#import "core:ns")`:

```spore
info = (#unwrap build.GitInfo ((ns.get ctx.metadata "git") 1))
(build.file ctx.jobs info.initial_ref 0o100644)
```

Use this only in a `build-git`-specific target, or handle the missing entry
before unwrapping. `GitInfo` also carries `commit_id`, `refs`, and `tags`.
