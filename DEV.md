# Development Process

- `./want.sh` is the bootstrap script.  It builds WBS in debug mode, and then runs it, passing on all arguments.
- `zig build test` is the test suite.  Run this while making changes.
- `./want.sh build-git` is CI.  This must pass before merging, it builds all project artifacts.
- The environment variable `WANT_STATE_DIR` can be used to change where want stores its state (defaults to `$HOME/.want`; `want config` prints it).
- `std.Io` before `std.mem.Allocator` in argument lists.
