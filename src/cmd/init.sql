PRAGMA foreign_keys = ON;

-- mycelium holds mycelium values
CREATE TABLE mycelium_store(
    -- cid is a 256 bit hash of data
    cid BLOB NOT NULL PRIMARY KEY,
    -- data will be <= than the maximum blob size
    data BLOB NOT NULL,
    -- type_cid when NULL should be interpretted as 256 0 bits
    type_cid BLOB
) STRICT, WITHOUT ROWID;

CREATE TABLE jobs (
    id BLOB NOT NULL PRIMARY KEY,

    budget_cpu INT NOT NULL,
    budget_mem INT NOT NULL,
    budget_timeout INT NOT NULL,

    -- task_cid is a ref to the task bytes
    task_cid BLOB NOT NULL REFERENCES mycelium_store(cid),
    -- task_op is the opname extracted from task
    task_op TEXT NOT NULL,

    created_at_sec INTEGER NOT NULL,
    created_at_ns INTEGER NOT NULL
) STRICT, WITHOUT ROWID;

-- jobs_task_cid_idx supports looking up jobs by the task they run.
CREATE INDEX jobs_task_cid_idx ON jobs(task_cid);

CREATE TABLE job_runs (
    job BLOB NOT NULL PRIMARY KEY REFERENCES jobs(id),

    -- first_at records the timestamp when the job started running.
    first_at_sec INTEGER NOT NULL,
    first_at_ns INTEGER NOT NULL,
    -- queued_acc is the total time spent queueing.
    queued_acc_sec INTEGER NOT NULL,
    queued_acc_ns INTEGER NOT NULL,

    -- queuing_since is set when the job is currently waiting in a queue.
    queuing_since_sec INTEGER,
    queuing_since_ns INTEGER

) STRICT, WITHOUT ROWID;

CREATE TABLE job_results (
    job BLOB NOT NULL PRIMARY KEY REFERENCES jobs(id),

    -- is_error is > 0 when the job failed.
    is_error INT NOT NULL,
    payload BLOB NOT NULL REFERENCES mycelium_store(cid),
    done_at_sec INTEGER NOT NULL,
    done_at_ns INTEGER NOT NULL
) STRICT, WITHOUT ROWID;

CREATE TABLE jobs_jobs (
    parent BLOB NOT NULL REFERENCES jobs(id),
    slot INT NOT NULL,
    child BLOB NOT NULL REFERENCES jobs(id),
    PRIMARY KEY (parent, slot)
) STRICT, WITHOUT ROWID;

-- holds completed log streams for a job
CREATE TABLE job_logs_done (
    job BLOB NOT NULL REFERENCES jobs(id),
    name TEXT NOT NULL,

    compress TEXT NOT NULL, -- "" is no compression
    data BLOB NOT NULL, -- data is the (potentially compressed) log stream

    PRIMARY KEY (job, name)
) STRICT, WITHOUT ROWID;

-- cache is an index from task inputs to their computed outputs
CREATE TABLE cache (
    input BLOB NOT NULL PRIMARY KEY REFERENCES mycelium_store(cid),
    output BLOB NOT NULL REFERENCES mycelium_store(cid)
) STRICT, WITHOUT ROWID;

-- wantfs_segs identifies mycelium values as wantfs segments.
-- id is a synthetic row key; cid is the segment's opaque-ref content address.
CREATE TABLE wantfs_segs (
    id INTEGER NOT NULL PRIMARY KEY,
    cid BLOB NOT NULL REFERENCES mycelium_store(cid),
    UNIQUE(cid)
) STRICT;

-- wantfs_infos is indexed information about a wantfs filesystem.
CREATE TABLE wantfs_infos (
    seg INTEGER NOT NULL REFERENCES wantfs_segs(id),
    path TEXT NOT NULL,
    mode INTEGER NOT NULL,

    PRIMARY KEY(seg, path)
) STRICT, WITHOUT ROWID;

-- wantfs_exts is indexed information about a wantfs filesystem.
CREATE TABLE wantfs_exts (
    seg INTEGER NOT NULL REFERENCES wantfs_segs(id),
    path TEXT NOT NULL,
    end_at INTEGER NOT NULL,
    len INTEGER NOT NULL,
    cid BLOB NOT NULL REFERENCES mycelium_store(cid),

    PRIMARY KEY(seg, path, end_at)
) STRICT, WITHOUT ROWID;

-- builds is indexed information about a build
CREATE TABLE builds (
    id INTEGER NOT NULL PRIMARY KEY,

    -- srcfs is a ref to root passed to want.build.
    -- srcfs should contain a WANT file at the root
    srcfs BLOB NOT NULL REFERENCES mycelium_store(cid),
    UNIQUE(srcfs)
) STRICT;

-- build_subs indexes information about a build
CREATE TABLE build_subs (
    super INTEGER NOT NULL REFERENCES builds(id),
    sub INTEGER NOT NULL REFERENCES builds(id),
    PRIMARY KEY(super, sub)
) STRICT, WITHOUT ROWID;

-- build_targets indexes information about a build
CREATE TABLE build_targets (
    build INTEGER NOT NULL REFERENCES builds(id),
    -- slot is the position in the targets list output by the build.
    slot INTEGER NOT NULL,
    -- path is the path within the module to the wantfile.
    path TEXT NOT NULL,

    PRIMARY KEY (build, slot)
) STRICT, WITHOUT ROWID;

CREATE TABLE build_target_outputs (
    target_build INTEGER NOT NULL,
    target_slot INTEGER NOT NULL,
    outfs BLOB NOT NULL REFERENCES mycelium_store(cid),

    PRIMARY KEY (target_build, target_slot),
    FOREIGN KEY (target_build, target_slot) REFERENCES build_targets(build, slot)
) STRICT, WITHOUT ROWID;
