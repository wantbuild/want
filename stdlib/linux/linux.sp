(#import "build")
(#import "ns")

/// MountSrc is the tagged union of mount sources, matching CSpawnTask's
/// Mount.Src: a snapshot of an existing FS, a writable output capture, or a
/// fresh empty_dir/procfs/sysfs/cgroup2fs/devpts.
(#def MountSrc (#Sum {
    snapshot  : build.FS,
    output    : Unit,
    port      : (#Port Empty Empty),
    empty_dir : Unit,
    procfs    : Unit,
    sysfs     : Unit,
    cgroup2fs : Unit,
    devpts    : Unit,
}))

/// Mount pins a container path to a source. It is a plain Product (not a
/// Struct) so CSpec's base Product descriptor cid-matches linux.cspawn's
/// CSpawnTask at the host's unwrapAnyValue: nested fields' types must match
/// the host exactly, and a Struct field would tag the mounts List cells as a
/// Distinct.
(#def Mount (#Product {
    dst : String,
    src : MountSrc,
}))

/// Input is how a process's stdin is wired, matching CSpawnTask.Input: closed,
/// attached to a port, connected to a port, or an open empty (/dev/null) stream.
(#def Input (#Sum {
    closed : Unit,
    attach : (#Port Empty Empty),
    port   : (#Port Empty Empty),
    null   : Unit,
}))

/// Output is how a process's stdout/stderr is captured, matching
/// CSpawnTask.Output: closed, the job log, or a port.
(#def Output (#Sum {
    closed : Unit,
    log    : Unit,
    port   : (#Port Empty Empty),
}))

/// CSpec is everything needed to spawn one process inside a new container. It
/// marshals directly onto the host's CSpawnTask: the init descriptor, its
/// argv/env/working directory, its mounts, and its stdin/stdout/stderr
/// plumbing. The field order mirrors linux.cspawn's input struct.
(#def CSpec (#Struct {
    init   : Init,
    args   : (#List String),
    env    : (#List String),
    wd     : String,
    mounts : (#List Mount),
    stdin  : Input,
    stderr : Output,
    stdout : Output,
}))

/// Init is what the container's main process executes: either the
/// executable's bytes as a flat single-file FS (memfd — exec'd from an
/// anonymous memfd, the original behavior), or an absolute path of an
/// executable already within the container root (exec'd after chroot, so
/// /proc/self/exe names a real, openable file — required by self re-execing
/// payloads like zig). The case order mirrors CSpawnTask.Init.
(#def Init (#Sum {
    memfd : build.FS,
    path  : String,
}))

/// initMemfd wraps a flat single-file FS as the container's init: the bytes
/// are copied into an anonymous memfd and exec'd.
(#def initMemfd \{fs : build.FS} Init {
    {0 : fs}
})

/// initPath names an executable already within the container root as the
/// container's init.
(#def initPath \{p : String} Init {
    {1 : p}
})

/// CSpawnResult is what a cspawn returns: the payload's exit code plus the
/// wantfs trees captured from any output mounts.
(#def CSpawnResult (#Product {
    exit_code : B8,
    outputs   : (#List build.FS),
}))

/// snapshot mounts an existing FS, materialized into the container.
(#def snapshot \{root : build.FS} MountSrc {
    {0 : root}
})

/// output mounts a fresh writable directory whose contents are captured back
/// into wantfs after the process exits.
(#def output \{} MountSrc {
    {1 : {}}
})

/// emptyDir mounts a fresh empty directory.
(#def emptyDir \{} MountSrc {
    {3 : {}}
})

/// procfs mounts a fresh procfs.
(#def procfs \{} MountSrc {
    {4 : {}}
})

/// sysfs mounts a fresh sysfs.
(#def sysfs \{} MountSrc {
    {5 : {}}
})

/// cgroup2fs mounts a trimmed cgroup2 filesystem.
(#def cgroup2fs \{} MountSrc {
    {6 : {}}
})

/// devpts mounts a fresh devpts.
(#def devpts \{} MountSrc {
    {7 : {}}
})

/// mount pins a source onto a container path.
(#def mount \{dst : String, src : MountSrc} Mount {
    {dst, src}
})

/// portSrc binds a host directory behind a port (e.g. the "cwd" context
/// entry's host_rw port) as a mount source.
(#def portSrc \{p : (#Port Empty Empty)} MountSrc {
    {2 : p}
})

/// mountPort binds the directory behind a host port onto a container path.
(#def mountPort \{dst : String, p : (#Port Empty Empty)} Mount {
    {dst, (portSrc p)}
})

/// stdinClosed closes the process's stdin.
(#def stdinClosed \{} Input {
    {0 : {}}
})

/// stdinNull gives the process an open, empty (/dev/null) stdin, for runtimes
/// that require standard descriptors to be open rather than closed.
(#def stdinNull \{} Input {
    {3 : {}}
})

/// outputClosed closes a process output stream.
(#def outputClosed \{} Output {
    {0 : {}}
})

/// outputLog captures a process output stream to the job log.
(#def outputLog \{} Output {
    {1 : {}}
})

/// stdin attaches a process's stdin to the build context's stdin port,
/// so the container inherits the host terminal's stdin.
(#def stdin \{ctx : build.Ctx} Input {
    {1 : (#unwrapAnyValue (#Port Empty Empty) (#field (ns.get ctx "stdin") 0))}
})

/// stdout connects a process's stdout to the build context's stdout port.
(#def stdout \{ctx : build.Ctx} Output {
    {2 : (#unwrapAnyValue (#Port Empty Empty) (#field (ns.get ctx "stdout") 0))}
})

/// stderr connects a process's stderr to the build context's stderr port.
(#def stderr \{ctx : build.Ctx} Output {
    {2 : (#unwrapAnyValue (#Port Empty Empty) (#field (ns.get ctx "stderr") 0))}
})

/// run spawns the container described by cspec through the linux executor,
/// returning the CSpawnResult (exit code plus captured outputs). The spec is
/// sent as its annotated Struct: the host unwraps the matching CSpawnTask
/// Struct (its base Product is the same plain Product the spec would uncraft
/// to).
(#def run \{ctx : build.Ctx, cspec : CSpec} CSpawnResult {
    (build.spawn ctx "linux.cspawn" cspec)
})

/// fileAtPath pulls a single file out of a container FS/rootfs as a flat
/// single-file FS.
(#def fileAtPath \{ctx : build.Ctx, root : build.FS, path : String} build.FS {
    (build.fileAt ctx root path)
})
