ns = (#import "ns")

/// Ctx is the build context: a namespace handed to every build task. A build
/// is hermetic, so the context carries only the build's job port ("sys", used
/// to spawn sub-jobs) and the target's filtered "input" tree — no host
/// streams, working directory, or devices.
.Ctx = ns.NS

/// Task is a well-defined unit of work handed to the host: the operator name
/// and the operator's input value. The field order mirrors sys.Task.
.Task = (#Struct {
    .op_name = String
    .input   = AnyValue
})

/// JobID is the 32-bit index of a child job within its parent's child list.
.JobID = B32

/// JobResult is the outcome of a finished job: the value the op produced
/// (ok) or a marshalled application error (err).
.JobResult = (#TaggedUnion {
    .ok  = AnyValue
    .err = AnyValue
})

/// JobState describes a child job: running, or done with a result.
.JobState = (#TaggedUnion {
    .running = Unit
    .done    = JobResult
})

/// JobReq is the JobCtx (sys) port motor: spawn a Task, inspect a JobID, or
/// await any of a list of JobIDs. The spawn payload is the plain uncrafted
/// `(Product String AnyValue)` shape the host's sys.Task marshals to.
.JobReq = (#TaggedUnion {
    .spawn    = (#Product String AnyValue)
    .inspect  = JobID
    .awaitAny = (#List JobID)
})

/// JobResp is the JobCtx (sys) port sensor: the response's active case
/// mirrors the request that produced it.
.JobResp = (#TaggedUnion {
    .spawned   = JobID
    .inspected = JobState
    .awaited   = JobID
})

/// JobCtx is the build's job port: the capability a task needs to spawn child
/// jobs and await their results. The motor is JobReq, the sensor JobResp,
/// matching the descriptor the host annotates the context's "sys" entry with.
.JobCtx = (#Port JobReq JobResp)

/// mkTask builds the task envelope a spawn sends through the JobCtx port.
mkTask = \(op: String, input: AnyValue) Task {
    {.op_name = op .input = input}
}

/// jobctx recovers the typed JobCtx (sys) port from the context namespace. The
/// sys entry is a Maybe-wrapped AnyValue-wrapped Port token; unwrapAnyValue
/// derefs the AnyValue back to the (Port JobReq JobResp) it carries.
.jobctx = \(ctx: ns.NS) JobCtx {
    (#unwrapAnyValue JobCtx ((ns.get ctx "sys") 1))
}

/// jobReqSpawn/jobReqInspect/jobReqAwaitAny build the JobReq motor cases.
/// They give the union literals a declared return type, since a bare `{.case}`
/// literal needs an expected TaggedUnion type.
jobReqSpawn = \(task: Task) JobReq {
    {.spawn = (#uncraft task)}
}

jobReqInspect = \(id: JobID) JobReq {
    {.inspect = id}
}

jobReqAwaitAny = \(ids: (#List JobID)) JobReq {
    {.awaitAny = ids}
}

/// spawn asks the host to run the operator op on input as a child job,
/// returning the child's JobID immediately. The task is uncrafted to its
/// plain Product[String, AnyValue] so the host's sys.Task matches. The host
/// answers a spawn request with the `.spawned` case, so its payload (`resp 0`)
/// is the JobID.
.spawn = \(jc: JobCtx, op: String, input: AnyValue) JobID {
    resp = (#interact jc (jobReqSpawn (mkTask op input)))

    (resp 0)
}

/// awaitAny blocks until one of ids is done and returns its JobID. The host
/// answers with the `.awaited` case (resp 2).
.awaitAny = \(jc: JobCtx, ids: (#List JobID)) JobID {
    resp = (#interact jc (jobReqAwaitAny ids))

    (resp 2)
}

/// inspect returns the current JobState of a child job without blocking. The
/// host answers with the `.inspected` case (resp 1).
.inspect = \(jc: JobCtx, id: JobID) JobState {
    resp = (#interact jc (jobReqInspect id))

    (resp 1)
}

/// failJob faults the machine with `av`. It is always invoked through an
/// APPLY on a taken `#match` arm: the VM's effect scheduler guards APPLY (but
/// not a bare `#panic`) under a condition, so a bare panic in an arm would run
/// even when the arm is not selected.
failJob = \(av: AnyValue) Unit {
    (#panic av)
}

/// jobResultValue extracts a finished job's value: the ok payload, or a fault
/// carrying the error payload on a failed job. Its return type is left to the
/// Unit convention (AnyValue output), so the fault arm erases.
jobResultValue = \(r: JobResult) Unit {
    (#match (#which r) {
        0: (r 0),
        1: (#apply failJob (r 1)),
    })
}

/// await waits for the child job `id` to finish and returns its result. A
/// job that finished with an error faults with the error value. Like
/// jobResultValue, it uses the Unit convention so its fault arm erases.
.await = \(jc: JobCtx, id: JobID) Unit {
    done_id = (awaitAny jc [id])
    st      = (inspect jc done_id)

    (#match (#which st) {
        0: (#apply failJob (#anyValue st)),
        1: (jobResultValue (st 1)),
    })
}

/// ctxPort recovers the raw port token a context entry binds. A context entry
/// is an AnyValue wrapping a Port token; unwrapAnyValue derefs the AnyValue
/// back to the (Port Unit Unit) it carries. The named key must be present in
/// the context (a build context binds "sys"; `want run` additionally binds
/// stdin/stdout/stderr/cwd/devnull).
.ctxPort = \(ctx: Ctx, name: String) (#Port Unit Unit) {
    (#unwrapAnyValue (#Port Unit Unit) ((ns.get ctx name) 1))
}

/// withInput returns the context with its "input" entry rebound to fs: the
/// build's captured output tree becomes the next build's input tree. The new
/// entry is prepended to the namespace list, so ns.get resolves it ahead of
/// any stale "input" binding the context still carries.
.withInput = \(ctx: Ctx, fs: FS) Ctx {
    (#concat ((#List ns.Entry) [(ns.mkEntry "input" (#anyValue fs))]) ctx)
}

/// NetBackend is what a container network interface is connected to.
/// `loopback` and `private` need no capability; `internet` requires a Port
/// granting internet access and `log` requires a Port granting a stream.
.NetBackend = (#TaggedUnion {
    .loopback = Unit
    .private  = Unit
    .internet = (#Port Unit Unit)
    .log      = (#Port Unit Unit)
})

/// net recovers a network backend from the context. `want run --net
/// <ifname>:<backend>` binds one at key `net/<ifname>`; scripts that expect
/// networking read it and pass it to linux.net.
.net = \(ctx: Ctx, name: String) NetBackend {
    (#unwrapAnyValue NetBackend ((ns.get ctx name) 1))
}
