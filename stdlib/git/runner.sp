b      = (#import "build")
linux  = (#import "os/linux")
alpine = (#import "os/linux/dist/alpine")
str    = (#import "core:strings")

/// runner.sp runs outgoing git in a VM: it boots an Alpine guest with the
/// pinned static git (git.sp's `tool`) and performs the requested operation
/// against the repository, with the credentials shared into the guest as a
/// read-only secrets mount and network only when the caller grants it.
///
/// The whole point is that no task-controlled value ever reaches a host git
/// process. The old upload.git_set_ref host op passed task.url/task.ref/
/// task.commit_msg straight to the host git binary, where a value beginning
/// with '-' could select a helper flag (--upload-pack=, --receive-pack=) and
/// run a host command. Here every git command runs inside the guest, with `--`
/// before task-controlled positionals, and the host only serves the VM's
/// devices.

/// PushRefTask is one ff-only push. It is the VM replacement for the retired
/// upload.git_set_ref op, with the same fields plus an explicit network
/// capability and an explicit return of the new commit id.
.PushRefTask = (#Struct {
	.url          = String
	.ref          = String
	.commit_msg   = String
	// commit_tree is the tree the new commit records, mounted read-only at
	// /tree and copied into the worktree.
	.commit_tree  = b.FS
	.author_name  = String
	.author_email = String
	// committer_name/committer_email fall back to the author's when empty,
	// matching git's one-identity default.
	.committer_name  = String
	.committer_email = String
	// creds is the secrets map mounted read-only at /secrets; the guest copies
	// it into $HOME/.ssh with private modes.
	.creds = (#Port Unit Unit)
	// net is the internet capability the guest's network interface is backed
	// by. None (netNone) runs with no network device, which a file:// remote
	// does not need.
	.net = (#Sum Unit (#Port Unit Unit))
})

/// netSome grants the push internet access through `p`.
.netSome = \(p: (#Port Unit Unit)) (#Sum Unit (#Port Unit Unit)) {
	((#Sum Unit (#Port Unit Unit)) 1: p)
}

/// netNone runs the push with no network device (a file:// or otherwise local
/// remote).
.netNone = \() (#Sum Unit (#Port Unit Unit)) {
	((#Sum Unit (#Port Unit Unit)) 0: {})
}

/// pushBudget is the ceiling one push runs under. Git over the network is
/// I/O-bound, so one core and 2 GiB are enough; the enclosing target's timeout
/// still bounds the step.
pushBudget = (b.Cost {
	.memory  = 2147483648
	.cpu     = 1000000
	.timeout = 0
})

/// pushScript runs inside the guest. It reads every task-controlled value from
/// the environment (so the generated script never interpolates one), stages the
/// credentials, and runs each git command with `--` before the repository URL
/// and refspec. The object tree arrives read-only at /tree and is copied into a
/// writable /repo; the new commit id is written to /out/commit.
pushScript = (String `set -e
export HOME=/root
export PATH=/git:/usr/bin:/bin
export GIT_EXEC_PATH=/git
export GIT_TEMPLATE_DIR=/tmp
export GIT_CONFIG_NOSYSTEM=1
export GIT_TERMINAL_PROMPT=0
export LC_ALL=C

mkdir -p "$HOME/.ssh"
cp -R /secrets/. "$HOME/.ssh/" 2>/dev/null || true
chmod 700 "$HOME/.ssh" 2>/dev/null || true
find "$HOME/.ssh" -type f -exec chmod 700 {} \; 2>/dev/null || true
# The image's SSH client is dropbear, which defaults to ~/.ssh/id_dropbear;
# point that at whichever key the credential set provides so both dropbear and
# an OpenSSH ssh (shipped in the credential set) find the key.
if [ ! -e "$HOME/.ssh/id_dropbear" ]; then
  for k in id_ed25519 id_ecdsa id_rsa id_dsa; do
    if [ -e "$HOME/.ssh/$k" ]; then ln -s "$k" "$HOME/.ssh/id_dropbear"; break; fi
  done
fi
export PATH="$HOME/.ssh:$PATH"

url="$GIT_URL"
ref="$GIT_REF"

# Defense in depth: a task-controlled value must not look like an option.
case "$url" in -*) echo "refusing option-shaped url" >&2; exit 2;; esac
case "$ref" in -*) echo "refusing option-shaped ref" >&2; exit 2;; esac

mkdir -p /repo
cp -a /tree/. /repo/ 2>/dev/null || true
cd /repo
git init -q -b upload

if git ls-remote --exit-code -- "$url" "$ref" >/dev/null 2>&1; then
  git fetch --depth=1 --no-tags --update-head-ok -- "$url" "$ref:refs/heads/upload"
fi

git add -A
printf '%s' "$GIT_COMMIT_MSG" > /msg
git commit -q --file=/msg
git push -- "$url" "HEAD:$ref"
git rev-parse HEAD > /out/commit
printf 'ok\n' > /out/status
sync
poweroff -f
`)

/// orElse returns `a` unless it is empty, in which case `fallback`.
orElse = \(a: String, fallback: String) String {
	(#match (str.len a) {
		0 => fallback,
		_ => a,
	})
}

/// pushFailed faults with `av`. It is only reached through an APPLY on a taken
/// #match arm, so an unselected arm cannot panic.
pushFailed = \(av: AnyValue) Unit {
	(#panic av)
}

/// checkExit faults unless `code` is zero.
checkExit = \(code: B8) Unit {
	(#match code {
		0 => {},
		_ => (#apply pushFailed (#anyValue (String "git.pushRef: git exited with a non-zero status"))),
	})
}

/// netDevice builds the guest's network list from the optional internet port:
/// one eth0 backed by `net`, or an empty list for a local remote.
netDevice = \(net: (#Sum Unit (#Port Unit Unit))) (#List linux.NetworkConfig) {
	(#match (#which net) {
		1 => [(linux.net "eth0" (linux.internet (net 1)))],
		_ => [],
	})
}

/// pushRefWith is pushRef under an explicit ceiling.
.pushRefWith = \(jc: b.JobCtx, budget: b.Cost, task: PushRefTask) b.FS {
	// The root carries the Alpine userland, the pinned static git, and the
	// pinned dropbear SSH client; git (not built with libssh2) shells out to
	// the `ssh` name, which resolves to dropbear's client.
	rootfs = (b.merge jc [(alpine.rootfs jc) (ssh jc)])
	gitfs  = (tool jc)

	res = (linux.amd64 jc budget {
		.init   = (linux.initPath "/bin/sh")
		.args   = ["sh", "-c", pushScript]
		.env    = ((#List String) [
			"GIT_CONFIG_NOSYSTEM=1",
			"GIT_TERMINAL_PROMPT=0",
			"LC_ALL=C",
			(#concat "GIT_URL=" task.url),
			(#concat "GIT_REF=" task.ref),
			(#concat "GIT_COMMIT_MSG=" task.commit_msg),
			(#concat "GIT_AUTHOR_NAME=" task.author_name),
			(#concat "GIT_AUTHOR_EMAIL=" task.author_email),
			(#concat "GIT_COMMITTER_NAME=" (orElse task.committer_name task.author_name)),
			(#concat "GIT_COMMITTER_EMAIL=" (orElse task.committer_email task.author_email)),
		])
		.wd     = "/"
		.mounts = [
			// A small tmpfs upper takes the rootfs writes (HOME, /msg); the
			// repository itself lives on a separate drive.
			(linux.mount "/" (linux.overlay (linux.snapshot rootfs) (linux.tmpfs 67108864))),
			(linux.mount "/tree" (linux.snapshot task.commit_tree)),
			(linux.mount "/git" (linux.snapshot gitfs)),
			(linux.mount "/secrets" (linux.portSrc task.creds)),
			(linux.mount "/repo" (linux.drive 1073741824)),
			(linux.mount "/out" (linux.output)),
			(linux.mount "/tmp" (linux.tmpfs 67108864)),
			(linux.mount "/proc" (linux.procfs)),
			(linux.mount "/dev" (linux.emptyDir)),
			(linux.mount "/dev/null" (linux.devNull)),
		]
		.network = (netDevice task.net)
		.stdin   = (linux.stdinNull)
		.stderr  = (linux.outputLog)
		.stdout  = (linux.outputLog)
	})
	// A failed git command must fault here, not return an output tree whose
	// status file a caller might ignore.
	_ = (checkExit (res 0))

	((res 1) 1)
}

/// pushRef pushes a new ff-only commit on top of task.ref at task.url and
/// returns the captured /out tree, which holds the new commit id (`commit`)
/// and a status marker (`status`). It faults if any git command exits non-zero,
/// so a caller never mistakes a rejected push for success.
///
/// The credentials travel as a read-only secrets mount; the internet
/// capability is explicit. A remote that moved past the fetched tip rejects the
/// push (no --force), so this is the same ff-only guarantee the retired
/// upload.git_set_ref op had.
.pushRef = \(jc: b.JobCtx, task: PushRefTask) b.FS {
	(pushRefWith jc pushBudget task)
}
