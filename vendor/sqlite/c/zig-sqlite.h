// Root header for the translate-c step that produces the `c` module.
//
// The session extension's declarations in sqlite3.h are guarded by
// SQLITE_ENABLE_SESSION, and its implementation in sqlite3.c by both
// SQLITE_ENABLE_SESSION and SQLITE_ENABLE_PREUPDATE_HOOK. Defining them here
// makes the whole session/changeset API visible to Zig. build.zig passes the
// same two defines to the C compile of sqlite3.c.
#ifndef ZIG_SQLITE_H
#define ZIG_SQLITE_H

#define SQLITE_ENABLE_SESSION 1
#define SQLITE_ENABLE_PREUPDATE_HOOK 1

#include "sqlite3.h"
#include "workaround.h"

#endif
