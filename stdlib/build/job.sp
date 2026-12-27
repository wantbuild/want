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

/// Cost is a value for each kind of resource want tracks.
/// `memory` is in bytes
/// `cpu` is in microseconds per second (1_000_000 is one core);
/// `timeout` is a wall-clock ceiling in seconds (0 means no ceiling).
/// A child running longer than `timeout` is cancelled automatically.
.Cost = (#Struct {
	.memory  = B64
	.cpu     = B64
	.timeout = B64
})

/// SpawnReq is the spawn request payload: the child's budget and its task
/// (the plain `(Product SmallString AnyValue)` the host's sys.Task marshals to).
.SpawnReq = (#Struct {
	.budget = Cost
	.task   = (#Product SmallString AnyValue)
})

/// LogReq is the payload of the log motor case: which child job's log to read
/// and the stream name (a bounded SmallString).
.LogReq = (#Struct {
	.job  = JobID
	.name = SmallString
})

/// CacheReq asks the host for a named persistent build cache. The host
/// returns the capability port only if setup pre-registered that cache name;
/// a job cannot add a new cache capability. TODO: the tokens are still
/// forgeable, so access control is not complete.
.CacheReq = (#Struct {
	.name = String
})

/// JobReq is the JobCtx (sys) port motor: spawn a Task, inspect a JobID,
/// await any of a list of JobIDs, read the current Job's own budget, read a
/// child's named log stream, or open a named cache port.
.JobReq = (#TaggedUnion {
	.spawn    = SpawnReq
	.inspect  = JobID
	.awaitAny = (#List JobID)
	.budget   = Unit
	.log      = LogReq
	.cache    = CacheReq
})

/// JobResp is the JobCtx (sys) port sensor: the response's active case
/// mirrors the request that produced it.
.JobResp = (#TaggedUnion {
	.spawned   = JobID
	.inspected = JobState
	.awaited   = JobID
	.budget    = Cost
	.log       = AnyValue
	.cache     = (#Port Unit Unit)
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
	(#unwrap JobCtx ((ns.get ctx "sys") 1))
}

/// jobReqSpawn/jobReqInspect/jobReqAwaitAny/jobReqBudget build the JobReq motor cases.
/// They give the union literals a declared return type, since a bare `{.case}`
/// literal needs an expected TaggedUnion type.
jobReqSpawn = \(budget: Cost, task: Task) JobReq {
	{.spawn = {.budget = budget .task = (#base task)}}
}

jobReqInspect = \(id: JobID) JobReq {
	{.inspect = id}
}

jobReqAwaitAny = \(ids: (#List JobID)) JobReq {
	{.awaitAny = ids}
}

jobReqBudget = \() JobReq {
	{.budget = {}}
}

/// spawn asks the host to run the operator op on input as a child job under
/// `budget`, returning the child's JobID immediately. The op name is a
/// compile-time SmallString literal, e.g. `(SmallString "want.pick")`; the
/// task is cast to its base Product[SmallString, AnyValue] so the host's
/// sys.Task matches. The host answers a spawn request with the `.spawned`
/// case, so its payload (`resp 0`) is the JobID.
.spawn = \(jc: JobCtx, budget: Cost, op: SmallString, input: AnyValue) JobID {
	resp = (#interact jc (jobReqSpawn budget (mkTask op input)))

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

/// budget returns the current Job's spawn-time resource ceiling. Spawning a
/// child with it passes the ceiling down unchanged, so no level of the job
/// tree invents a budget of its own. The host answers with the `.budget` case
/// (resp 3), whose payload is the Cost struct.
.budget = \(jc: JobCtx) Cost {
	resp = (#interact jc (jobReqBudget))

	(resp 3)
}

/// jobReqCollectLogs builds the log motor case.
jobReqCollectLogs = \(id: JobID, name: SmallString) JobReq {
	{.log = {.job = id .name = name}}
}

/// collectJobLogs reads a child job's named log stream and returns its bytes
/// as a String. If the child's result came from the task cache (or it
/// followed a single-flight leader), the bytes come from the producer Job the
/// cache recorded, so a cached task still exposes the logs that produced it.
/// A stream that was never written reads as the empty string. The host answers
/// with the `.log` case (resp 4).
.collectJobLogs = \(jc: JobCtx, id: JobID, name: SmallString) String {
	resp = (#interact jc (jobReqCollectLogs id name))

	(#unwrap String (resp 4))
}

/// jobReqCache builds the cache motor case.
jobReqCache = \(name: String) JobReq {
	{.cache = {.name = name}}
}

/// cache asks the host for the named persistent build cache volume and
/// returns its capability port. Only cache volumes pre-registered by the host
/// can be opened; a job cannot add one. The host answers with the `.cache`
/// case (resp 5).
.cache = \(jc: JobCtx, name: String) (#Port Unit Unit) {
	resp = (#interact jc (jobReqCache name))

	(resp 5)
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
	(#match r {
		{.ok = 'v}  => v,
		{.err = 'e} => (#apply failJob e),
		_           => {},
	})
}

/// await waits for the child job `id` to finish and returns its result. A
/// job that finished with an error faults with the error value. Like
/// jobResultValue, it uses the Unit convention so its fault arm erases.
.await = \(jc: JobCtx, id: JobID) Unit {
	done_id = (awaitAny jc [id])
	st      = (inspect jc done_id)

	(#match st {
		{.running = _}  => (#apply failJob (#anyValue st)),
		{.done = 'r}    => (jobResultValue r),
		_               => {},
	})
}
