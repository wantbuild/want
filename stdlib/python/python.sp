b      = (#import "build")
linux  = (#import "linux")
debian = (#import "linux/dist/debian")

/// Ctx defines a Python environment: the job port commands spawn through, the
/// resource ceiling they run under, the platform and versions of the uv and
/// CPython toolchains to use, the project environment builds read packages
/// from, and a command-wide environment. Callers set it up once with new and
/// hand it to every python command; withVenv and withEnv return a copy with
/// those slots rebound.
///
/// Two toolchains are pinned, because they do different jobs: uv resolves and
/// installs packages, CPython runs code. The interpreter is always CPython
/// from python-build-standalone; uv never downloads or manages an interpreter
/// of its own here (UV_PYTHON_DOWNLOADS=never), so a build either uses
/// ctx.python or fails.
.Ctx = (#Struct {
    .jc       = b.JobCtx
    .limits   = b.Limits
    .platform = Platform
    .uv       = UvVersion
    .python   = PythonVersion
    .venv     = b.FS
    .env      = (#List String)
})

/// new creates a new Ctx. `platform` selects both toolchain distributions (see
/// dist); `uv` and `python` pin their versions. `jc` and `limits` are the job
/// resources commands run under. The project environment starts empty, so a
/// project with no dependencies runs against the bare interpreter; point it at
/// a fetched environment with withVenv. `env` starts empty; fill it with
/// withEnv.
.new = \(jc: b.JobCtx, limits: b.Limits, platform: Platform, uv: UvVersion, python: PythonVersion) Ctx {
    (Ctx {
        .jc       = jc
        .limits   = limits
        .platform = platform
        .uv       = uv
        .python   = python
        .venv     = (b.emptyDir jc)
        .env      = []
    })
}

/// withVenv returns the context with its project environment rebound to
/// `venv`: the tree pkg returned. Commands mount it at /venv over a discarded
/// writable upper; python3 on PATH resolves through /venv/bin when it exists,
/// so the interpreter sees the environment's site-packages. A venv records the
/// interpreter path it was created with, so pkg and every command must agree
/// on /python and /venv; they do, because this module always mounts them
/// there.
.withVenv = \(ctx: Ctx, venv: b.FS) Ctx {
    (Ctx {
        .jc       = ctx.jc
        .limits   = ctx.limits
        .platform = ctx.platform
        .uv       = ctx.uv
        .python   = ctx.python
        .venv     = venv
        .env      = ctx.env
    })
}

/// withEnv returns the context with its command-wide environment rebound to
/// `env`. Commands prepend the entries to their fixed environment, and the
/// first entry for a variable wins, so an entry here overrides the fixed
/// value: pass e.g. ["UV_NO_DEV=1"] to make pkg skip dev dependencies, or
/// ["UV_COMPILE_BYTECODE=1"] to compile bytecode while fetching.
.withEnv = \(ctx: Ctx, env: (#List String)) Ctx {
    (Ctx {
        .jc       = ctx.jc
        .limits   = ctx.limits
        .platform = ctx.platform
        .uv       = ctx.uv
        .python   = ctx.python
        .venv     = ctx.venv
        .env      = env
    })
}

/// Pin is the download.checked input behind pkg: the project tree (the
/// pyproject.toml/uv.lock pair driving the sync, plus every local directory a
/// workspace member or a [tool.uv.sources] entry names), the environment the
/// fetch runs with (so UV_NO_DEV, UV_INDEX_URL, and friends participate in the
/// task key), the platform, and the uv and CPython versions to fetch with. The
/// callback must be a plain Proc with no captures, so these ride in the pin and
/// fetchVenv rebuilds its Ctx from the callback's job port.
.Pin = (#Struct {
    .src      = b.FS
    .env      = (#List String)
    .platform = Platform
    .uv       = UvVersion
    .python   = PythonVersion
})

/// fetchScript runs the dependency sync. A Debian userland supplies `sh` and
/// /etc; the pinned uv distribution lives at /uv and the pinned CPython at
/// /python. The container's /etc comes from the writable rootfs overlay, so
/// writing resolv.conf there gives it a resolver (the network proxy forwards
/// the UDP query to the real resolver). --frozen refuses to update uv.lock, so
/// the environment is exactly the lock's solution. UV_PROJECT_ENVIRONMENT puts
/// the venv on the output mount instead of inside the read-only source tree.
/// The single quotes inside are literal shell quoting (the spore string is
/// delimited by double quotes).
fetchScript = (String "echo 'nameserver 1.1.1.1' > /etc/resolv.conf; exec /uv/uv sync --frozen")

/// fetchEnv is the fixed environment pkg's fetch runs with. PATH prefers the
/// venv being built, then the pinned interpreter, then uv. UV_PYTHON names the
/// interpreter uv must use, and UV_PYTHON_DOWNLOADS=never forbids it from
/// fetching a managed interpreter of its own; UV_CACHE_DIR lives on a
/// per-run drive (see fetchVenv), and UV_LINK_MODE=copy avoids hardlinks
/// across mounts. HOME/TMPDIR live on scratch.
fetchEnv = ((#List String) [
    "PATH=/venv/bin:/python/bin:/uv:/usr/bin:/bin",
    "UV_PROJECT_ENVIRONMENT=/venv",
    "UV_PYTHON=/python/bin/python3",
    "UV_PYTHON_DOWNLOADS=never",
    "UV_CACHE_DIR=/cache/uv",
    "UV_LINK_MODE=copy",
    "UV_NO_PROGRESS=1",
    "HOME=/tmp",
    "TMPDIR=/tmp",
])

/// fetchVenv is the download.checked callback behind pkg: it takes the
/// callback context (jobs + internet) and the opaque pin (a Pin), rebuilds the
/// python Ctx from the callback's job port and the pin's platform/versions,
/// and runs `uv sync --frozen` in a network-enabled Debian container with the
/// pinned uv distribution at /uv and the pinned CPython at /python. The pinned
/// CA roots are mounted at /etc/ssl/certs so a TLS client that reads system
/// certificates has a trust store. The project tree is mounted read-only: a
/// frozen sync never writes it (editing the lock is the caller's job). The venv
/// is written to /venv and captured back as the returned tree. The uv cache
/// stays per-run (a drive), like zig's fetch caches: the returned tree is
/// content-pinned by download.checked, so a warm cache could only reject a
/// tree it would otherwise reproduce. It is a capture-free Proc so the download
/// executor can apply it directly.
fetchVenv = \(dc: b.DownloadCtx, pin: AnyValue) b.FS {
    p      = (#unwrapAnyValue Pin pin)
    jc     = dc.jobs
    ctx    = (new jc (b.limits jc) p.platform p.uv p.python)
    deb    = (debian.rootfs jc)
    roots  = (debian.caRoots jc)
    uvTool = (uvDist ctx)
    pyTool = (pythonDist ctx)
    res    = (linux.run jc {
        .init    = (linux.initPath "/bin/sh")
        .args    = ["/bin/sh", "-c", fetchScript]
        .env     = (#concat p.env fetchEnv)
        .wd      = "/src"
        .mounts  = [
            // The root is writable: the snapshot is the read-only lower and a
            // small tmpfs upper takes the container's rootfs writes.
            (linux.mount "/" (linux.overlay (linux.snapshot deb) (linux.tmpfs 10000000))),
            (linux.mount "/etc/ssl/certs" (linux.snapshot roots)),
            (linux.mount "/uv" (linux.snapshot uvTool)),
            (linux.mount "/python" (linux.snapshot pyTool)),
            (linux.mount "/src" (linux.snapshot p.src)),
            (linux.mount "/venv" (linux.output)),
            (linux.mount "/cache" (linux.drive 8589934592)),
            (linux.mount "/tmp" (linux.drive 8589934592)),
            (linux.mount "/proc" (linux.procfs)),
            (linux.mount "/dev" (linux.emptyDir)),
            (linux.mount "/dev/null" (linux.devNull)),
        ]
        .network = [
            (linux.net "eth0" (linux.internet dc.internet)),
        ]
        .stdin   = (linux.stdinNull)
        .stderr  = (linux.outputLog)
        .stdout  = (linux.outputLog)
    })

    ((res 1) 1)
}

/// pkg fetches the project environment for the project tree `src`: it runs
/// `uv sync --frozen` in a network-enabled container with the pinned uv and
/// CPython toolchains and returns the resulting venv as a b.FS. `src` must
/// contain pyproject.toml and uv.lock; the lock is the pinned solution (like
/// go.sum), and its hashes are verified by uv while installs download. The
/// task carries the whole project tree rather than just the manifests, because
/// a workspace or a [tool.uv.sources] entry may name any local directory in
/// it, and it carries ctx.env, so the fetch runs under the same overrides the
/// caller set on the context. The result is audited by download.checked against
/// `hash`: on a checksum mismatch the build faults with the actual checksum,
/// which should be pasted back into the caller's pin. Mount the returned tree
/// on the context with withVenv before running commands. If the project is a
/// package (it declares a build system), --frozen also installs it editable;
/// for a virtual project (a plain application or script tree) only the
/// dependencies are installed.
.pkg = \(ctx: Ctx, src: b.FS, hash: B256) b.FS {
    pin = (Pin {
        .src      = src
        .env      = ctx.env
        .platform = ctx.platform
        .uv       = ctx.uv
        .python   = ctx.python
    })

    (b.downloadChecked ctx.jc {
        .fs    = fetchVenv
        .input = (#anyValue pin)
        .hash  = hash
    })
}

/// cmdEnv is the fixed environment every command container starts with.
/// PATH prefers the venv (when ctx.venv is populated), then the pinned
/// interpreter, then uv, then the Debian userland. VIRTUAL_ENV and
/// UV_PROJECT_ENVIRONMENT point uv at the same /venv the commands use.
/// UV_PYTHON is deliberately absent: uv ranks it above VIRTUAL_ENV when it
/// picks the environment for `uv pip`, which would silently target
/// /python/bin/python3 and list the interpreter's own packages instead of the
/// venv's. UV_PYTHON_DOWNLOADS keeps uv from fetching a managed interpreter.
/// UV_CACHE_DIR lives on a named cache volume (see spawn). HOME/TMPDIR live on
/// scratch.
cmdEnv = ((#List String) [
    "PATH=/venv/bin:/python/bin:/uv:/usr/bin:/bin",
    "VIRTUAL_ENV=/venv",
    "UV_PROJECT_ENVIRONMENT=/venv",
    "UV_PYTHON_DOWNLOADS=never",
    "UV_CACHE_DIR=/cache/uv",
    "UV_LINK_MODE=copy",
    "UV_NO_PROGRESS=1",
    "HOME=/tmp",
    "TMPDIR=/tmp",
])

/// spawn is the shared container builder behind cmd, python, uv, and sh: a
/// Debian userland at / (so dynamic extensions and subprocesses have libc and
/// /bin/sh), the pinned uv distribution at /uv, the pinned CPython at /python,
/// cwd at /src, ctx.venv at /venv, scratch at /tmp, and a writable output
/// capture at /out. The source at /src is an overlay: the cached snapshot is
/// the read-only lower layer and a 1 GB drive is the writable upper, so
/// generated files (__pycache__, .pytest_cache, build outputs) land on the
/// drive and are discarded without touching the snapshot. The uv cache is a
/// named cache volume: it is content-addressed, so reusing it across runs only
/// skips re-downloading what the same lock already pinned. The container has
/// no network, so a command can only use the environment pkg fetched or the
/// source tree; only loopback comes up, for test suites that bind local
/// sockets. ctx.env is prepended to the fixed environment and the first entry
/// for a variable wins, so callers can override the fixed values. stdout/stderr
/// stream to the job log.
spawn = \(ctx: Ctx, cwd: b.FS, init_path: String, args: (#List String)) linux.CSpawnResult {
    deb    = (debian.rootfs ctx.jc)
    uvTool = (uvDist ctx)
    pyTool = (pythonDist ctx)

    (linux.run ctx.jc {
        .init    = (linux.initPath init_path)
        .args    = args
        .env     = (#concat ctx.env cmdEnv)
        .wd      = "/src"
        .mounts  = [
            // The root is writable: the snapshot is the read-only lower and a
            // small tmpfs upper takes the container's rootfs writes.
            (linux.mount "/" (linux.overlay (linux.snapshot deb) (linux.tmpfs 10000000))),
            (linux.mount "/uv" (linux.snapshot uvTool)),
            (linux.mount "/python" (linux.snapshot pyTool)),
            // The source is writable via a drive upper, so bytecode caches and
            // test scratch are discarded instead of modifying the snapshot.
            (linux.mount "/src" (linux.overlay (linux.snapshot cwd) (linux.drive 1073741824))),
            // The environment is writable the same way: tools that take the
            // venv's lock or write bytecode caches see a writable upper, and
            // nothing outlives the command.
            (linux.mount "/venv" (linux.overlay (linux.snapshot ctx.venv) (linux.drive 1073741824))),
            (linux.mount "/out" (linux.output)),
            // The uv cache is a named cache volume shared across runs. It is
            // content-addressed, so reuse only skips work.
            (linux.mount "/cache/uv" (linux.cache "python-uv")),
            (linux.mount "/tmp" (linux.drive 8589934592)),
            (linux.mount "/proc" (linux.procfs)),
            (linux.mount "/sys" (linux.sysfs)),
            (linux.mount "/sys/fs/cgroup" (linux.cgroup2fs)),
            (linux.mount "/dev" (linux.devnodes)),
            (linux.mount "/dev/pts" (linux.devpts)),
            (linux.mount "/dev/shm" (linux.tmpfs 268435456)),
            (linux.mount "/run" (linux.emptyDir)),
        ]
        .network = [
            (linux.net "lo" (linux.loopback)),
        ]
        .stdin   = (linux.stdinNull)
        .stderr  = (linux.outputLog)
        .stdout  = (linux.outputLog)
    })
}

/// cmd runs an arbitrary command over the source tree `cwd` in the spawn
/// container and returns the CSpawnResult: the exit code plus the tree
/// captured from the /out output mount. `cwd` is mounted at /src and is the
/// command's working directory. `argv` is the full argv, resolved on PATH
/// through the Debian `env` (so "python3" finds /venv/bin/python3 when the
/// context has an environment, "uv" finds /uv/uv, and a console script
/// installed in the venv finds /venv/bin/<name>); each element is passed
/// verbatim, with no shell quoting. Examples: ["python3", "-m", "pytest", "-q"]
/// or ["uv", "run", "--no-sync", "python", "build.py"]. The container has no
/// network; uv commands that would resolve or install must therefore take
/// their no-network flags, for example `uv run --no-sync`.
.cmd = \(ctx: Ctx, cwd: b.FS, argv: (#List String)) linux.CSpawnResult {
    (spawn ctx cwd "/usr/bin/env" (#concat ((#List String) ["env"]) argv))
}

/// python runs the pinned CPython interpreter over `cwd` with `args`: it is
/// cmd with "python3" prepended. When the context has a project environment
/// (see withVenv), PATH resolves "python3" to the venv's interpreter, so
/// imports see the fetched packages; otherwise it is the bare interpreter. Use
/// ["-m", "pytest", ...] or ["-m", "unittest", ...] for test frameworks
/// installed in the environment, or ["-c", script] for one-liners.
.python = \(ctx: Ctx, cwd: b.FS, args: (#List String)) linux.CSpawnResult {
    (cmd ctx cwd (#concat ((#List String) ["python3"]) args))
}

/// uv runs the pinned uv binary over `cwd` with `args`: it is cmd with "uv"
/// prepended. The container has no network, so use the offline forms:
/// `uv pip list` inspects the environment, `uv run --no-sync` runs in it
/// without re-syncing, and `uv pip install` only works for wheels the
/// environment already has.
.uv = \(ctx: Ctx, cwd: b.FS, args: (#List String)) linux.CSpawnResult {
    (cmd ctx cwd (#concat ((#List String) ["uv"]) args))
}

/// sh runs the shell `script` over the source tree `cwd` through spawn (the
/// Debian shell as init). It is the escape hatch for pipelines and redirects,
/// which a bare argv cannot express: `python3 hello.py > /out/hello.txt &&
/// uv --version >> /out/hello.txt`. The script is a single shell command
/// string; callers that need to pass data rather than code should use cmd,
/// python, or uv.
.sh = \(ctx: Ctx, cwd: b.FS, script: String) linux.CSpawnResult {
    (spawn ctx cwd "/bin/sh" ((#List String) ["sh", "-c", script]))
}

/// pythonFailed faults with `av`. It is only reached through an APPLY on a
/// taken #match arm, so an unselected arm cannot panic.
pythonFailed = \(av: AnyValue) Unit {
    (#panic av)
}

/// checkExit faults unless `code` is zero. It turns a non-zero python or uv
/// exit (for example a failing test) into a failed task instead of a silently
/// accepted partial output tree.
.checkExit = \(code: B8) Unit {
    (#match (#eq code (B8 0)) {
        0 => (#apply pythonFailed (#anyValue (String "python: command exited with a non-zero status"))),
        1 => {},
    })
}
