ns = (#import "core:ns")

/// SmallString is a string of up to 31 bytes carried inline: 31 data bytes,
/// a 5-bit length, and 3 bits of padding. It mirrors the host's
/// myccanon.SmallString as marshalled into sys.Task (its plain Product form),
/// and `(SmallString "lit")` builds one from a literal at compile time.
.SmallString = (#Product (#Array Byte 31) (#Array Bit 5) (#Array Bit 3))

/// Task is a well-defined unit of work handed to the host: the operator name
/// and the operator's input value. The field order mirrors sys.Task; the op
/// name is a SmallString so a task never references the store for its name.
.Task = (#Struct {
    .op_name = SmallString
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

/// Limits is the resource ceiling a spawn requests for the child job. The host
/// enforces it as the child's hard maximum and pulls claims from it. `memory`
/// is in bytes; `cpu` is in microseconds per second (1_000_000 is one core);
/// `max_duration` is a wall-clock ceiling in seconds (0 means no ceiling). A
/// child running longer than `max_duration` is cancelled automatically.
.Limits = (#Struct {
    .memory       = B64
    .cpu          = B64
    .max_duration = B64
})

/// SpawnReq is the spawn request payload: the child's limits and its task
/// (the plain uncrafted `(Product SmallString AnyValue)` the host's sys.Task
/// marshals to).
.SpawnReq = (#Struct {
    .limits = Limits
    .task   = (#Product SmallString AnyValue)
})

/// JobReq is the JobCtx (sys) port motor: spawn a Task, inspect a JobID,
/// await any of a list of JobIDs, or read the current Job's own limits.
.JobReq = (#TaggedUnion {
    .spawn    = SpawnReq
    .inspect  = JobID
    .awaitAny = (#List JobID)
    .limits   = Unit
})

/// JobResp is the JobCtx (sys) port sensor: the response's active case
/// mirrors the request that produced it.
.JobResp = (#TaggedUnion {
    .spawned   = JobID
    .inspected = JobState
    .awaited   = JobID
    .limits    = Limits
})

/// JobCtx is the build's job port: the capability a task needs to spawn child
/// jobs and await their results. The motor is JobReq, the sensor JobResp,
/// matching the descriptor the host annotates the context's jobs port with.
.JobCtx = (#Port JobReq JobResp)

/// mkTask builds the task envelope a spawn sends through the JobCtx port.
mkTask = \(op: SmallString, input: AnyValue) Task {
    {.op_name = op .input = input}
}

/// jobctx recovers the typed JobCtx (sys) port from the context namespace. The
/// sys entry is a Maybe-wrapped AnyValue-wrapped Port token; unwrapAnyValue
/// derefs the AnyValue back to the (Port JobReq JobResp) it carries.
.jobctx = \(ctx: ns.NS) JobCtx {
    (#unwrapAnyValue JobCtx ((ns.get ctx "sys") 1))
}

/// jobReqSpawn/jobReqInspect/jobReqAwaitAny/jobReqLimits build the JobReq motor cases.
/// They give the union literals a declared return type, since a bare `{.case}`
/// literal needs an expected TaggedUnion type.
jobReqSpawn = \(limits: Limits, task: Task) JobReq {
    {.spawn = {.limits = limits .task = (#uncraft task)}}
}

jobReqInspect = \(id: JobID) JobReq {
    {.inspect = id}
}

jobReqAwaitAny = \(ids: (#List JobID)) JobReq {
    {.awaitAny = ids}
}

jobReqLimits = \() JobReq {
    {.limits = {}}
}

/// spawn asks the host to run the operator op on input as a child job under
/// `limits`, returning the child's JobID immediately. The op name is a
/// compile-time SmallString literal, e.g. `(SmallString "want.pick")`; the
/// task is uncrafted to its plain Product[SmallString, AnyValue] so the host's
/// sys.Task matches. The host answers a spawn request with the `.spawned`
/// case, so its payload (`resp 0`) is the JobID.
.spawn = \(jc: JobCtx, limits: Limits, op: SmallString, input: AnyValue) JobID {
    resp = (#interact jc (jobReqSpawn limits (mkTask op input)))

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

/// limits returns the current Job's spawn-time resource ceiling. Spawning a
/// child with it passes the ceiling down unchanged, so no level of the job
/// tree invents a limit of its own. The host answers with the `.limits` case
/// (resp 3), whose payload is the Limits struct.
.limits = \(jc: JobCtx) Limits {
    resp = (#interact jc (jobReqLimits))

    (resp 3)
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
        0 => (r 0),
        1 => (#apply failJob (r 1)),
    })
}

/// await waits for the child job `id` to finish and returns its result. A
/// job that finished with an error faults with the error value. Like
/// jobResultValue, it uses the Unit convention so its fault arm erases.
.await = \(jc: JobCtx, id: JobID) Unit {
    done_id = (awaitAny jc [id])
    st      = (inspect jc done_id)

    (#match (#which st) {
        0 => (#apply failJob (#anyValue st)),
        1 => (jobResultValue (st 1)),
    })
}
