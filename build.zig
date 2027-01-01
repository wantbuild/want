const std = @import("std");
const dnu_build = @import("src/dnu_steps.zig");

pub fn build(b: *std.Build) void {
    // Standard target options allow the person running `zig build` to choose
    // what target to build for. Here we do not override the defaults, which
    // means any target is allowed, and the default is native. Other options
    // for restricting supported target set are available.
    const target = b.standardTargetOptions(.{});
    // Standard optimization options allow the person running `zig build` to select
    // between Debug, ReleaseSafe, ReleaseFast, and ReleaseSmall. Here we do not
    // set a preferred release mode, allowing the user to decide how to optimize.
    const optimize = b.standardOptimizeOption(.{});
    // is_native is false for a cross build (e.g. the `binaries` step's
    // `-Dtarget=x86_64-linux-musl`). The self-hosted backend cannot emit error
    // return tracing for non-native targets, so the modules turn it off there.
    const is_native = target.query.isNative();

    // Debug builds keep DWARF for stack traces; release builds strip it by
    // default (debug info is the bulk of the binary size). Pass -Dstrip=false
    // to keep symbols in a release build, or -Dstrip=true to strip a Debug one.
    const strip = b.option(bool, "strip", "Strip debug info from installed executables") orelse (optimize != .debug);

    // BEGIN outside dependencies
    const ordered_dep = b.dependency("ordered", .{});
    const ordered_module = ordered_dep.module("ordered");
    const lmdb_dep = b.dependency("lmdb", .{
        .target = target,
        .optimize = optimize,
    });
    const lmdb_module = lmdb_dep.module("lmdb");
    // sqlite is the vendored zig-sqlite + session bindings; it fetches the
    // SQLite amalgamation from sqlite.org (pinned in vendor/sqlite/build.zig.zon).
    const sqlite_dep = b.dependency("sqlite", .{
        .target = target,
        .optimize = optimize,
    });
    const sqlite_module = sqlite_dep.module("sqlite");
    // zio is the async I/O runtime (a full std.Io implementation with
    // networking); see DEV.md. It is a declared remote dependency fetched and
    // hash-checked by `zig build` / build/zig-pkg.want, not vendored.
    const zio_dep = b.dependency("zio", .{
        .target = target,
        .optimize = optimize,
    });
    const zio_module = zio_dep.module("zio");
    // END outside dependencies

    // `misc` holds small, dependency-free utilities shared across modules. It
    // is currently just `Lazy`, the delayed-setup wrapper the job system (and
    // the worktree module) uses.
    const misc_mod = b.addModule("misc", .{
        .root_source_file = b.path("src/misc/root.zig"),
        .target = target,
    });
    const stores_mod = b.addModule("stores", .{
        .root_source_file = b.path("src/stores/stores.zig"),
        .target = target,
    });
    const mycelium_mod = b.addModule("mycelium", .{
        .root_source_file = b.path("src/mycelium/mycelium.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
        },
    });
    const zigcelium_mod = b.addModule("zigcelium", .{
        .root_source_file = b.path("src/zigcelium/zigcelium.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
        },
    });
    const myccanon_mod = b.addModule("myccanon", .{
        .root_source_file = b.path("src/myccanon/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "zigcelium", .module = zigcelium_mod },
        },
    });
    // myccanon owns the canonical Struct/TaggedUnion (TypeInfo) definitions and
    // zigcelium's annotated-type path consumes them; allow the cyclical import
    // (Zig permits cyclical module imports).
    zigcelium_mod.addImport("myccanon", myccanon_mod);
    const mvm_mod = b.addModule("mvm", .{
        .root_source_file = b.path("src/mvm/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
        },
    });
    // `mach` is the per-architecture machine state: the hart registers and the
    // page-table entry layout. It is a package (stdlib/mach/build.zig); the dnu
    // package re-exports it as `dnu/mach`, and the mach tests read the source
    // directly below.
    const wantfs_mod = b.addModule("wantfs", .{
        .root_source_file = b.path("src/wantfs/wantfs.zig"),
        .target = target,
        .link_libc = true,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "zigcelium", .module = zigcelium_mod },
            .{ .name = "ordered", .module = ordered_module },
            .{ .name = "lmdb", .module = lmdb_module },
            .{ .name = "misc", .module = misc_mod },
        },
    });
    // Generate a Zig source containing the standard library as a JSON object of
    // package path -> contents, embedded into the spore module at compile time.
    const stdlib_json = embedDirJSON(b, "src/spore/stdlib") catch |err| {
        std.debug.print("failed to generate the spore standard library: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    const stdlib_wf = b.addWriteFiles();
    const stdlib_mod = stdlib_wf.add("spore_stdlib.zig", std.fmt.allocPrint(
        b.allocator,
        "pub const json = \\\\{s}\n;\n",
        .{stdlib_json},
    ) catch @panic("OOM"));
    const spore_stdlib_mod = b.addModule("spore_stdlib", .{
        .root_source_file = stdlib_mod,
        .target = target,
    });
    // Generate a Zig source holding the src/spore/testdata corpus as a JSON
    // object of file name -> contents. The spore test suite iterates it; like
    // the stdlib, embedding it makes an edit to (or file added under)
    // src/spore/testdata re-run the spore tests instead of hitting a cached
    // test binary.
    const testdata_json = embedDirJSON(b, "src/spore/testdata") catch |err| {
        std.debug.print("failed to generate the spore testdata: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    const testdata_wf = b.addWriteFiles();
    const testdata_mod = testdata_wf.add("spore_testdata.zig", std.fmt.allocPrint(
        b.allocator,
        "pub const json = \\\\{s}\n;\n",
        .{testdata_json},
    ) catch @panic("OOM"));
    const spore_testdata_mod = b.addModule("spore_testdata", .{
        .root_source_file = testdata_mod,
        .target = target,
    });
    const spore_mod = b.addModule("spore", .{
        .root_source_file = b.path("src/spore/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "zigcelium", .module = zigcelium_mod },
            .{ .name = "wantfs", .module = wantfs_mod },
            .{ .name = "mvm", .module = mvm_mod },
            .{ .name = "spore_stdlib", .module = spore_stdlib_mod },
            .{ .name = "spore_testdata", .module = spore_testdata_mod },
            .{ .name = "myccanon", .module = myccanon_mod },
        },
    });

    // Generate a Zig source for the *want* build standard library (top-level
    // stdlib/), independent of the spore stdlib: a JSON object of package
    // path -> contents embedded into the `want` module (not spore_stdlib) so
    // `run` can pass it to a spore Builder alongside the worktree source and
    // the spore stdlib.
    const wasm_shim_bin = buildWasmShim(b) catch |err| {
        std.debug.print("failed to build the wasm shim: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    const want_stdlib_json = embedDirJSONExtra(b, "stdlib", .{
        .path = "lang/wasm/shim",
        .data = wasm_shim_bin,
    }) catch |err| {
        std.debug.print("failed to generate the want standard library: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    const want_stdlib_wf = b.addWriteFiles();
    // Build linuxemu for amd64 freestanding and embed it in the stdlib module,
    // so the Spore `dnu` binding can run Linux guests under vm.amd64_u from
    // `#embedFile "want:os/dnu/linuxemu/linuxemu-amd64"` without building the
    // emulator from inside every target.
    const dnu_embed_dep = b.dependency("dnu", .{});
    const linuxemu_embed_exe = b.addExecutable(.{
        .name = "want-linuxemu-amd64",
        .root_module = b.createModule(.{
            .root_source_file = b.path("stdlib/os/dnu/linuxemu/main.zig"),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .x86_64,
                .os_tag = .freestanding,
                .cpu_model = .baseline,
            }),
            .optimize = .ReleaseFast,
            .strip = strip,
            .imports = &.{
                .{ .name = "dnu/user", .module = dnu_embed_dep.module("dnu/user") },
                .{ .name = "dnu/svc", .module = dnu_embed_dep.module("dnu/svc") },
                .{ .name = "dnu/dev", .module = dnu_embed_dep.module("dnu/dev") },
                .{ .name = "dnu/boot", .module = dnu_embed_dep.module("dnu/boot") },
                .{ .name = "dnu/launch", .module = dnu_embed_dep.module("dnu/launch") },
                .{ .name = "linuxemu", .module = dnu_embed_dep.module("linuxemu_amd64") },
            },
        }),
    });
    linuxemu_embed_exe.image_base = 0x6000_0000;
    _ = want_stdlib_wf.addCopyFile(linuxemu_embed_exe.getEmittedBin(), "linuxemu-amd64.elf");
    const want_stdlib_file = want_stdlib_wf.add("want_stdlib.zig", std.fmt.allocPrint(
        b.allocator,
        "pub const json = \\\\{s}\n;\npub const linuxemu_amd64 = @embedFile(\"linuxemu-amd64.elf\");\n",
        .{want_stdlib_json},
    ) catch @panic("OOM"));
    const want_stdlib_mod = b.addModule("stdlib", .{
        .root_source_file = want_stdlib_file,
        .target = target,
    });

    // `embedded` exposes the generated payload binaries (src/embedded/, written
    // by the `embedded_bins` step) as module constants. It is rooted at
    // src/embedded.zig so modules rooted in subdirectories (`sys`, `exec`) can
    // embed the binaries without importing outside their module paths.
    const embedded_mod = b.addModule("embedded", .{
        .root_source_file = b.path("src/embedded.zig"),
        .target = target,
    });

    // `nnc` is the container spawn layer (src/nnc/root.zig): the config shared
    // by the host spawner and the in-container shim, the libc-free shim, and
    // the host-side spawn() helper. It embeds the shim binary and is consumed
    // by the `exec` usermode driver.
    const nnc_mod = b.addModule("nnc", .{
        .root_source_file = b.path("src/nnc/root.zig"),
        .target = target,
        .link_libc = true,
        .imports = &.{
            .{ .name = "embedded", .module = embedded_mod },
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "wantfs", .module = wantfs_mod },
        },
    });

    // `sys` is the core system module. It must NOT depend on any UI; only the
    // CLI entry points pull in presentation code.
    const sys_mod = b.addModule("sys", .{
        .root_source_file = b.path("src/sys/root.zig"),
        .target = target,
        .link_libc = true,
        .link_libcpp = false,
        .imports = &.{
            .{ .name = "ordered", .module = ordered_module },
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "myccanon", .module = myccanon_mod },
            .{ .name = "zigcelium", .module = zigcelium_mod },
            .{ .name = "wantfs", .module = wantfs_mod },
            .{ .name = "lmdb", .module = lmdb_module },
            .{ .name = "zio", .module = zio_module },
            .{ .name = "misc", .module = misc_mod },
        },
        .error_tracing = is_native,
    });

    // `worktree` owns the `.want` directory for a mounted worktree: its
    // lazily-opened directory (misc.Lazy), the job log, and the local LMDB
    // environment at `.want/local_db` that backs the directory import cache.
    // It depends on `sys` for the System/store and job-id types, `wantfs` for
    // the importer and the segments it loads, and `lmdb` for the local DB.
    const worktree_mod = b.addModule("worktree", .{
        .root_source_file = b.path("src/worktree/worktree.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "sys", .module = sys_mod },
            .{ .name = "misc", .module = misc_mod },
            .{ .name = "wantfs", .module = wantfs_mod },
            .{ .name = "lmdb", .module = lmdb_module },
        },
    });

    // store_bench is a standalone benchmark for the sys module's blob Store
    // (src/sys/store.zig). It is deliberately its own module so it can import
    // store.zig directly and build a Store without going through the public
    // `sys` root. Run it with `zig build store-bench`.
    const store_bench_mod = b.addModule("store_bench", .{
        .root_source_file = b.path("src/sys/store_bench.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "lmdb", .module = lmdb_module },
            .{ .name = "zio", .module = zio_module },
        },
    });
    const store_bench_exe = b.addExecutable(.{
        .name = "store-bench",
        .root_module = store_bench_mod,
    });
    const store_bench_step = b.step("store-bench", "Run the blob store benchmark");
    store_bench_step.dependOn(&b.addRunArtifact(store_bench_exe).step);

    // `want` is the build-system module: it plans and runs builds from a source
    // snapshot and owns PathSet. It depends on `sys` (for the System and wasm
    // executor).
    const want_mod = b.addModule("want", .{
        .root_source_file = b.path("src/want/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "sys", .module = sys_mod },
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "zigcelium", .module = zigcelium_mod },
            .{ .name = "myccanon", .module = myccanon_mod },
            .{ .name = "wantfs", .module = wantfs_mod },
            .{ .name = "spore", .module = spore_mod },
            .{ .name = "stdlib", .module = want_stdlib_mod },
        },
    });
    // oci_mod interacts with OCI image registries, in both directions: it
    // pulls images by digest and pushes (uploads) OCI image layouts read from
    // a wantfs tree.
    const oci_mod = b.addModule("oci", .{
        .root_source_file = b.path("src/3p/oci/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "wantfs", .module = wantfs_mod },
        },
    });

    // `publish` is the HTTP volume: a server exposing a root cell and a
    // content-addressed store, and a client that pulls a volume's root and
    // every blob it references into a local store.
    const publish_mod = b.addModule("publish", .{
        .root_source_file = b.path("src/publish/publish.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "wantfs", .module = wantfs_mod },
        },
    });

    // `usnet` is the userspace IPv4 stack shared by the host and vm
    // executors. It is standalone (std only), so neither executor depends on
    // the other to give a guest networking.
    const usnet_mod = b.addModule("usnet", .{
        .root_source_file = b.path("src/usnet/usnet.zig"),
        .target = target,
    });

    // `exec` is the executor module (src/exec/root.zig): the job executors
    // System drives (host, mvm, io, spore, want) plus the shared task
    // marshaller and single-flight/cache helpers. It imports `sys`
    // for System/Ctx and `want` for the want executor's Build state; `want`
    // imports it back for the task marshaller, so the two modules form a
    // cycle, which Zig's lazy analysis handles. It also contains the vm
    // executor's usermode driver (`src/exec/vm/user.zig`) and filesystem
    // service (`src/exec/vm/fs.zig`), which are the former `sandbox` module.
    const exec_mod = b.addModule("exec", .{
        .root_source_file = b.path("src/exec/root.zig"),
        .target = target,
        .link_libc = true,
        .link_libcpp = false,
        .imports = &.{
            .{ .name = "sys", .module = sys_mod },
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "myccanon", .module = myccanon_mod },
            .{ .name = "zigcelium", .module = zigcelium_mod },
            .{ .name = "mvm", .module = mvm_mod },
            .{ .name = "wantfs", .module = wantfs_mod },
            .{ .name = "spore", .module = spore_mod },
            .{ .name = "want", .module = want_mod },
            .{ .name = "publish", .module = publish_mod },
            .{ .name = "embedded", .module = embedded_mod },
            .{ .name = "nnc", .module = nnc_mod },
            .{ .name = "oci", .module = oci_mod },
            .{ .name = "usnet", .module = usnet_mod },
            .{ .name = "dnu/svc", .module = b.dependency("dnu", .{}).module("dnu/svc") },
            .{ .name = "dnu/dev", .module = b.dependency("dnu", .{}).module("dnu/dev") },
            .{ .name = "dnu/boot", .module = b.dependency("dnu", .{}).module("dnu/boot") },
            .{ .name = "dnu/launch", .module = b.dependency("dnu", .{}).module("dnu/launch") },
            .{ .name = "dnu/mach", .module = b.dependency("dnu", .{}).module("dnu/mach") },
        },
        .error_tracing = is_native,
    });
    // `want` uses the executor module for the task marshaller and the want
    // executor's task shapes; exec needs want first (the cycle in the comment
    // above), so wire the import after the fact.
    want_mod.addImport("exec", exec_mod);

    // `cpio` encodes and decodes `newc` CPIO archives, the Linux initramfs
    // format. It is standalone (std only): the want executor serializes a
    // wantfs tree into a bootable image, and the vm executor reads one.
    const cpio_mod = b.addModule("cpio", .{
        .root_source_file = b.path("src/3p/cpio/cpio.zig"),
        .target = target,
    });
    // The want executor serializes a wantfs tree to a CPIO image; wire the
    // import after the fact since cpio is declared below the exec module.
    exec_mod.addImport("cpio", cpio_mod);

    // `elf` parses static 64-bit ELF images without depending on the compile
    // target, so `vm.loadELF` can read an image for any guest architecture.
    const elf_mod = b.addModule("elf", .{
        .root_source_file = b.path("src/3p/elf/elf.zig"),
        .target = target,
    });
    exec_mod.addImport("elf", elf_mod);

    // `dirhash` is the directory-tree hashing library, a Zig port of Go's
    // sumdb/dirhash. It is standalone (std only). download.checked uses its
    // BLAKE3 variant to audit a callback's filesystem independently of the
    // wantfs serialization.
    const dirhash_mod = b.addModule("dirhash", .{
        .root_source_file = b.path("src/3p/dirhash/dirhash.zig"),
        .target = target,
    });
    // The io executor (src/exec/io/download.zig) audits checked downloads with
    // the dirhash module; wire the import after the fact since dirhash is
    // declared below the exec module.
    exec_mod.addImport("dirhash", dirhash_mod);

    // `git` is the git worktree discovery helper used by `cmd` and `wantfs`.
    const git_mod = b.addModule("git", .{
        .root_source_file = b.path("src/3p/git/git.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "stores", .module = stores_mod },
        },
    });
    // wantfs's git importer consumes the git module; wire the import after the
    // fact since wantfs is declared above.
    wantfs_mod.addImport("git", git_mod);
    // `sys` builds a git.Repo for System.gitImporter; wire it after the fact too.
    sys_mod.addImport("git", git_mod);
    // The io executor (src/exec/io/download.zig) uses the git module; wire it
    // after the fact since git is declared below the exec module.
    exec_mod.addImport("git", git_mod);

    // `qemu` builds the command line for a QEMU `qemu-system-x86_64`
    // invocation: binary resolution, the KVM check, the shared-memory backend
    // vhost-user devices need, the block and virtio-fs argument shapes, and
    // the vhost-user sockets behind the shares. The vm executor owns the
    // task/result contract, staging, and process management.
    const qemu_mod = b.addModule("qemu", .{
        .root_source_file = b.path("src/3p/qemu/qemu.zig"),
        .target = target,
    });
    exec_mod.addImport("qemu", qemu_mod);

    // `kvm` is the direct Linux KVM wrapper: the /dev/kvm ioctl/register ABI
    // and the x86-64 guest boot helper. The usermode VM executor uses it for
    // native amd64 guests instead of spawning QEMU; machine-mode guests stay on
    // QEMU and non-native usermode guests still use QEMU/TCG.
    const kvm_mod = b.addModule("kvm", .{
        .root_source_file = b.path("src/3p/kvm/kvm.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "elf", .module = elf_mod },
        },
    });
    exec_mod.addImport("kvm", kvm_mod);

    // `tui` is the CLI's terminal job-tree renderer. It depends on `sys`,
    // `want` (for the build metadata the renderer displays), and `exec` (for
    // the executor task states it recognizes), so the static CLI can link it.
    const tui_mod = b.addModule("tui", .{
        .root_source_file = b.path("src/tui/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "sys", .module = sys_mod },
            .{ .name = "want", .module = want_mod },
            .{ .name = "exec", .module = exec_mod },
        },
    });

    // `cmd` is the CLI entry point. It references `sys` and the build modules.
    const cmd_mod = b.addModule("cmd", .{
        .root_source_file = b.path("src/cmd/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "sys", .module = sys_mod },
            .{ .name = "git", .module = git_mod },
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "zigcelium", .module = zigcelium_mod },
            .{ .name = "wantfs", .module = wantfs_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "myccanon", .module = myccanon_mod },
            .{ .name = "spore", .module = spore_mod },
            .{ .name = "want", .module = want_mod },
            .{ .name = "tui", .module = tui_mod },
            .{ .name = "exec", .module = exec_mod },
            .{ .name = "zio", .module = zio_module },
            .{ .name = "sqlite", .module = sqlite_module },
            .{ .name = "worktree", .module = worktree_mod },
            .{ .name = "publish", .module = publish_mod },
        },
        .error_tracing = is_native,
    });

    // linuxTarget is used for builds which should always be for linux.
    // e.g. container shims, and container test payloads
    const linuxTarget = b.resolveTargetQuery(.{ .os_tag = .linux });

    const shim_exe = b.addExecutable(.{
        .name = "want-shim",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/nnc/shim.zig"),
            .target = linuxTarget,
            .optimize = .ReleaseSmall,
            .link_libc = false,
            .link_libcpp = false,
            .pic = true,
            .error_tracing = true,
        }),
    });

    const payload_test_exe = b.addExecutable(.{
        .name = "want-payload-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/nnc/payload_test_main.zig"),
            .target = linuxTarget,
            .optimize = optimize,
        }),
    });

    const embedded_bins = b.addUpdateSourceFiles();
    embedded_bins.addCopyFileToSource(shim_exe.getEmittedBin(), "src/embedded/want-shim");
    embedded_bins.addCopyFileToSource(payload_test_exe.getEmittedBin(), "src/embedded/want-payload-test");

    const exe = b.addExecutable(.{
        .name = "want",
        .root_module = cmd_mod,
        .use_lld = false,
        .use_llvm = false,
        // The CLI is the artifact we ship and run inside bare containers, so
        // link it statically — but only for musl targets. A static glibc
        // binary cannot load NSS modules: getaddrinfo dlopens libnss_*.so at
        // runtime, and on hosts whose nsswitch.conf routes `hosts` through
        // nss-resolve (e.g. systemd-resolved) that segfaults, taking the whole
        // build down on the first download. musl's resolver is self-contained,
        // so a static musl CLI resolves hosts correctly; native glibc builds
        // stay dynamic. (Other OSes do not support static executables.)
        .linkage = if (target.result.os.tag == .linux and target.result.abi == .musl) .static else null,
    });
    exe.step.dependOn(&embedded_bins.step);

    // The default `zig build` installs exactly one host executable:
    //   - `want` the CLI (src/cmd/main.zig). It imports `sys`, `git`, and the
    //            build modules.
    // The shim/payload test binaries are inputs to `embedded_bins` (they are
    // @embedFile'd into host modules), not installed artifacts.
    b.installArtifact(exe);

    // `cli` installs the `want` CLI. The bootstrap script (`./want.sh`) uses
    // it; the default step installs the same single executable.
    const cli_step = b.step("cli", "Install the want CLI");
    const install_cli = b.addInstallArtifact(exe, .{});
    cli_step.dependOn(&install_cli.step);

    // This creates a top level step. Top level steps have a name and can be
    // invoked by name when running `zig build` (e.g. `zig build run`).
    // This will evaluate the `run` step rather than the default step.
    // For a top level step to actually do something, it must depend on other
    // steps (e.g. a Run step, as we will see in a moment).
    const run_step = b.step("run", "Run the app");

    // This creates a RunArtifact step in the build graph. A RunArtifact step
    // invokes an executable compiled by Zig. Steps will only be executed by the
    // runner if invoked directly by the user (in the case of top level steps)
    // or if another step depends on it, so it's up to you to define when and
    // how this Run step will be executed. In our case we want to run it when
    // the user runs `zig build run`, so we create a dependency link.
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    // By making the run step depend on the default step, it will be run from the
    // installation directory rather than directly from within the cache directory.
    run_cmd.step.dependOn(b.getInstallStep());

    // This allows the user to pass arguments to the application in the build
    // command itself, like this: `zig build run -- arg1 arg2 etc`
    run_cmd.addPassthruArgs();

    // One test artifact per root module. A test executable only covers a single
    // module, so each module gets its own. Building/running one of these only
    // pulls in that module's dependency closure, so `zig build <module>` can be
    // used to test a module in isolation even if the rest of the project is
    // broken. Note: `want` (the library `mod`) and the `exe` (src/main.zig) both
    // embed the shim/payload binaries at comptime, so they depend on
    // `embedded_bins.step` first.
    const stores_tests = b.addTest(.{
        .root_module = stores_mod,
    });
    const git_tests = b.addTest(.{
        .root_module = git_mod,
    });
    const mycelium_tests = b.addTest(.{
        .root_module = mycelium_mod,
    });
    const mvm_tests = b.addTest(.{
        .root_module = mvm_mod,
    });
    const spore_tests = b.addTest(.{
        .root_module = spore_mod,
    });
    const zigcelium_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zigcelium/zigcelium_test.zig"),
            .target = target,
            .imports = &.{
                .{ .name = "stores", .module = stores_mod },
                .{ .name = "mycelium", .module = mycelium_mod },
                .{ .name = "zigcelium", .module = zigcelium_mod },
                .{ .name = "myccanon", .module = myccanon_mod },
                .{ .name = "wantfs", .module = wantfs_mod },
            },
        }),
    });
    const wantfs_tests = b.addTest(.{
        .root_module = wantfs_mod,
    });
    // `worktree` tests cover the import root, the `.want/local_db` importer
    // cache, and the `.wantignore` matcher (src/worktree/wantignore.zig). The
    // module imports `sys`, which embeds the generated shim/payload binaries,
    // so the artifact depends on `embedded_bins`.
    const worktree_tests = b.addTest(.{
        .root_module = worktree_mod,
    });
    worktree_tests.step.dependOn(&embedded_bins.step);
    // `tui` tests are pure: rendering, snapshot classification, and terminal
    // framing need no tty and no containers.
    const tui_tests = b.addTest(.{
        .root_module = tui_mod,
    });
    tui_tests.step.dependOn(&embedded_bins.step);
    const oci_tests = b.addTest(.{
        .root_module = oci_mod,
    });
    const publish_tests = b.addTest(.{
        .root_module = publish_mod,
    });
    const cpio_tests = b.addTest(.{
        .root_module = cpio_mod,
    });
    const dirhash_tests = b.addTest(.{
        .root_module = dirhash_mod,
    });
    // `nnc` tests cover the standalone container spawn layer
    // (src/nnc/spawn_test.zig): the shim/spawn boundary, mounts, and fd
    // handling.
    const nnc_tests = b.addTest(.{
        .root_module = nnc_mod,
    });
    nnc_tests.step.dependOn(&embedded_bins.step);
    // `usnet` tests cover the userspace IPv4 stack on its own, with no
    // executor: it is a standalone module by design.
    const usnet_tests = b.addTest(.{
        .root_module = usnet_mod,
    });
    // `kvm` tests cover the direct KVM wrapper's x86-64 ABI layout and open
    // check; they skip on hosts without /dev/kvm.
    const kvm_tests = b.addTest(.{
        .root_module = kvm_mod,
    });
    // `zio` tests exercise the async runtime dependency itself (task
    // scheduling, the blocking path for plain threads, child processes, and
    // loopback HTTP). The artifact is self-contained: it imports only zio, so
    // it does not depend on any want module.
    const zio_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zio_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zio", .module = zio_module },
            },
        }),
    });
    // The vendored sqlite package runs its own tests (the upstream suite plus
    // src/session.zig's create/attach/changeset/apply test) as one artifact.
    const sqlite_tests = b.addTest(.{
        .root_module = sqlite_module,
    });
    // `sys` tests run the tests declared inside the sys library module itself
    // (src/sys/root.zig pulls in src/sys/test.zig -> sys_test.zig and
    // resource.zig). sys sits at the bottom of the dependency graph, so its
    // tests run against a small test executor defined in sys_test.zig.
    const sys_tests = b.addTest(.{
        .root_module = sys_mod,
    });
    // `mach` tests run the machine module's suite (the page table and the
    // riscv64 hart, pulled in by the module's test blocks). It is a pure
    // interpreter with no host dependencies, so the artifact needs nothing
    // else.
    const mach_test_mod = b.createModule(.{
        .root_source_file = b.path("stdlib/mach/mach.zig"),
        .target = b.graph.host,
    });
    const mach_tests = b.addTest(.{
        .root_module = mach_test_mod,
    });

    // `exec` runs the tests declared inside the exec module itself in one
    // artifact (src/exec/root.zig pulls in every executor's test file, e.g.
    // host/host_test.zig and want/want_test.zig). It embeds the
    // shim/payload binaries, so it depends on `embedded_bins` first.
    //
    // Every executor subsystem is also exposed as its own step and filtered
    // artifact (`zig build exec-host`, `zig build exec-mvm`, ...), so a
    // focused run recompiles and runs only that subsystem's tests. They are
    // deliberately kept out of the aggregate `exec`/`test` steps: a test
    // compile peaks near 500MB RSS, and running all eight plus the other
    // suites' artifacts exhausts an 8GB machine (observed OOM kills of
    // compiles and flaky container-limit tests). On a larger machine
    // `zig build exec-host exec-spore ...` runs several at once.
    //
    // The per-subsystem artifacts are selected by the tests' file-qualified
    // names: every exec file reaches root.zig (each imports `../root.zig`,
    // which imports every executor), so per-subsystem root modules would each
    // pull in the whole suite. `execTestFilterGuard` (defined below) fails the
    // build at configure time if a test is covered by no group or by more
    // than one, so the partition cannot silently drift.
    const exec_test_groups = [_]ExecTestFilters{
        .{ .step = "exec-root", .desc = "Build and test the exec Executor", .filters = &.{"root."} },
        .{ .step = "exec-host", .desc = "Build and test the host executor", .filters = &.{"host."} },
        .{ .step = "exec-io", .desc = "Build and test the io executor", .filters = &.{"io."} },
        // "mvm.mvm." (not "mvm."), so the spore tests that mention mvm.apply
        // do not also match this group.
        .{ .step = "exec-mvm", .desc = "Build and test the mvm executor", .filters = &.{"mvm.mvm."} },
        .{ .step = "exec-spore", .desc = "Build and test the spore executor", .filters = &.{"spore."} },
        .{ .step = "exec-want", .desc = "Build and test the want executor", .filters = &.{"want."} },
        .{ .step = "exec-vm", .desc = "Build and test the vm executor", .filters = &.{ "vm.root_test.", "vm.vhost_fs.", "vm.vhost_user.", "vm.fs.", "vm.http." } },
        .{ .step = "exec-vm-native", .desc = "Build and test direct-KVM vm host<->userspace communication (no QEMU)", .filters = &.{"vm.native_test."} },
        .{ .step = "exec-cache", .desc = "Build and test the task cache and single-flight", .filters = &.{ "cache.", "cache_dir.", "singleflight." } },
    };
    execTestFilterGuard(b, &exec_test_groups);
    const exec_tests = b.addTest(.{
        .root_module = exec_mod,
    });
    exec_tests.step.dependOn(&embedded_bins.step);
    const exec_test_runs = blk: {
        var runs: [exec_test_groups.len]*std.Build.Step.Run = undefined;
        for (exec_test_groups, 0..) |group, i| {
            const tests = b.addTest(.{ .root_module = exec_mod, .filters = group.filters });
            tests.step.dependOn(&embedded_bins.step);
            runs[i] = b.addRunArtifact(tests);
        }
        break :blk runs;
    };

    // `want` tests cover src/want/test.zig. The test artifacts depend on
    // `embedded_bins` for the shim/payload binaries the host modules embed.
    //
    // The file's tests are split across several filtered artifacts because a
    // single test artifact runs its tests serially, and this file was the long
    // pole of `zig build test`. `wantTestFilterGuard` (defined below) fails the
    // build at configure time if a test in the file matches no group, so a
    // newly added test can never be silently skipped.
    const want_test_mod = b.createModule(.{
        .root_source_file = b.path("src/want/test.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "sys", .module = sys_mod },
            .{ .name = "stores", .module = stores_mod },
            .{ .name = "mycelium", .module = mycelium_mod },
            .{ .name = "zigcelium", .module = zigcelium_mod },
            .{ .name = "wantfs", .module = wantfs_mod },
            .{ .name = "spore", .module = spore_mod },
            .{ .name = "myccanon", .module = myccanon_mod },
            .{ .name = "stdlib", .module = want_stdlib_mod },
            .{ .name = "want", .module = want_mod },
            .{ .name = "mvm", .module = mvm_mod },
            .{ .name = "exec", .module = exec_mod },
        },
    });
    // One entry per test artifact. The union of all entries must cover every
    // test name in src/want/test.zig; this is enforced by wantTestFilterGuard.
    const want_test_filters = [_][]const []const u8{
        // The stdlib descriptor test that dominated the suite's wall time.
        &.{"Struct/TaggedUnion"},
        // Stdlib parse/compile tests plus the planning tests.
        &.{
            "embedded",       "importable",  "packages compile",
            "ctxPort",        "assembleCtx", "plan",
            "module config",  "shapeResult", "PathSet",
            "publish checks", "launch",      "pushRef",
        },
        // The Build table: a data table of toy modules run through the build
        // executor. It gets its own artifact because the stdlib/planning tests
        // in group 2 are unrelated and would otherwise serialize ahead of it.
        &.{"Build"},
        // A failing sink's error propagation: quick, but it spawns a whole
        // build, so it gets its own artifact rather than queueing behind the
        // Build table.
        &.{"failing sink"},
    };
    wantTestFilterGuard(b, "src/want/test.zig", &want_test_filters);
    const want_test_runs = blk: {
        var runs: [want_test_filters.len]*std.Build.Step.Run = undefined;
        for (want_test_filters, 0..) |filters, i| {
            const t = b.addTest(.{ .root_module = want_test_mod, .filters = filters });
            t.step.dependOn(&embedded_bins.step);
            runs[i] = b.addRunArtifact(t);
        }
        break :blk runs;
    };

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    exe_tests.step.dependOn(&embedded_bins.step);

    // One top-level step per module: `zig build <name>` builds and runs that
    // module's tests in isolation, independent of breakage anywhere else.
    // Modules are listed leaf-first so a step only builds what it names; the
    // aggregate `test` step below depends on every one of these, so `zig build
    // test` still runs the whole suite.
    const stores_step = b.step("stores", "Build and test the stores module");
    stores_step.dependOn(&b.addRunArtifact(stores_tests).step);

    const git_step = b.step("git", "Build and test the git module");
    git_step.dependOn(&b.addRunArtifact(git_tests).step);

    const oci_step = b.step("oci", "build and test the oci module");
    oci_step.dependOn(&b.addRunArtifact(oci_tests).step);

    const publish_step = b.step("publish", "Build and test the publish HTTP volume module");
    publish_step.dependOn(&b.addRunArtifact(publish_tests).step);
    const cpio_step = b.step("cpio", "build and test the cpio module");
    cpio_step.dependOn(&b.addRunArtifact(cpio_tests).step);

    const dirhash_step = b.step("dirhash", "Build and test the dirhash module");
    dirhash_step.dependOn(&b.addRunArtifact(dirhash_tests).step);

    const zio_step = b.step("zio", "Build and test the zio runtime dependency");
    zio_step.dependOn(&b.addRunArtifact(zio_tests).step);

    const sqlite_step = b.step("sqlite", "Build and test the vendored sqlite and session bindings");
    sqlite_step.dependOn(&b.addRunArtifact(sqlite_tests).step);

    const mycelium_step = b.step("mycelium", "Build and test the mycelium module");
    mycelium_step.dependOn(&b.addRunArtifact(mycelium_tests).step);

    const mvm_step = b.step("mvm", "Build and test the mvm module");
    mvm_step.dependOn(&b.addRunArtifact(mvm_tests).step);

    const spore_step = b.step("spore", "Build and test the spore module");
    spore_step.dependOn(&b.addRunArtifact(spore_tests).step);
    // The test suite iterates the embedded testdata corpus; regenerate it
    // (and so re-run the tests) when src/spore/testdata changes.
    spore_step.dependOn(&testdata_wf.step);

    const zigcelium_step = b.step("zigcelium", "Build and test the zigcelium module");
    zigcelium_step.dependOn(&b.addRunArtifact(zigcelium_tests).step);

    const wantfs_step = b.step("wantfs", "Build and test the wantfs module");
    wantfs_step.dependOn(&b.addRunArtifact(wantfs_tests).step);

    const worktree_step = b.step("worktree", "Build and test the worktree module");
    worktree_step.dependOn(&b.addRunArtifact(worktree_tests).step);

    const tui_step = b.step("tui", "Build and test the terminal renderer module");
    tui_step.dependOn(&b.addRunArtifact(tui_tests).step);

    const sys_step = b.step("sys", "Build and test the sys module");
    sys_step.dependOn(&b.addRunArtifact(sys_tests).step);

    const mach_step = b.step("mach", "Build and test the machine module");
    mach_step.dependOn(&b.addRunArtifact(mach_tests).step);

    const nnc_step = b.step("nnc", "Build and test the nnc container module");
    nnc_step.dependOn(&b.addRunArtifact(nnc_tests).step);

    const usnet_step = b.step("usnet", "Build and test the userspace networking module");
    usnet_step.dependOn(&b.addRunArtifact(usnet_tests).step);

    const kvm_step = b.step("kvm", "Build and test the direct KVM library");
    kvm_step.dependOn(&b.addRunArtifact(kvm_tests).step);

    // `exec` is the aggregate step. Each executor subsystem also gets its own
    // `exec-<name>` step (see exec_test_groups above), so e.g.
    // `zig build exec-mvm` rebuilds and runs only the mvm executor's tests.
    const exec_step = b.step("exec", "Build and test every exec module");
    const exec_all_run = b.addRunArtifact(exec_tests);
    exec_step.dependOn(&exec_all_run.step);
    for (exec_test_runs, exec_test_groups) |run, group| {
        const step = b.step(group.step, group.desc);
        step.dependOn(&run.step);
    }
    // `want` covers the `want` module test (src/want/test.zig) and the
    // application's `cmd` root module (src/cmd/main.zig), since a test
    // executable only covers one module at a time. The `sys` and `exec`
    // modules have their own steps.
    const want_step = b.step("want", "Build and test the want and cmd modules");
    for (&want_test_runs) |run| want_step.dependOn(&run.step);
    want_step.dependOn(&b.addRunArtifact(exe_tests).step);

    // Aggregate `test` step: runs every module's tests, including the
    // container and build-integration suites. Each per-module step is
    // independent, so they run in parallel.
    //
    // It deliberately does NOT depend on the install step: compiling the
    // `want` executable is not needed to run tests. Use `zig build` or
    // `build-git` to validate the executable.
    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(stores_step);
    test_step.dependOn(git_step);
    test_step.dependOn(dirhash_step);
    test_step.dependOn(mycelium_step);
    test_step.dependOn(mvm_step);
    test_step.dependOn(spore_step);
    test_step.dependOn(zigcelium_step);
    test_step.dependOn(wantfs_step);
    test_step.dependOn(worktree_step);
    test_step.dependOn(tui_step);
    test_step.dependOn(sys_step);
    test_step.dependOn(mach_step);
    test_step.dependOn(nnc_step);
    test_step.dependOn(usnet_step);
    test_step.dependOn(kvm_step);
    test_step.dependOn(exec_step);
    test_step.dependOn(want_step);
    test_step.dependOn(zio_step);
    test_step.dependOn(sqlite_step);
    test_step.dependOn(publish_step);

    // The suites exercise the embedded standard libraries: `spore`/`mvm` embed
    // the spore stdlib (src/spore/stdlib) and `want`/`cmd` embed the want stdlib
    // (stdlib/). Both are generated from their `.sp` files at configure time
    // (see embedDir, which registers the files with `dependOnFileContents`), so
    // depend on the generation steps explicitly: an edit under either directory
    // re-runs `test`, not only the module imports that happen to reach them.
    test_step.dependOn(&stdlib_wf.step);
    test_step.dependOn(&want_stdlib_wf.step);

    // `test-fast` is the edit/compile inner loop: it runs only the fast,
    // dependency-light module tests and skips the suites that dominate wall
    // time (the `want`/`sys` container and build-integration tests). These
    // modules do not embed the generated shim/payload binaries,
    // so the step also avoids the `embedded_bins` rebuild. Use `zig build test`
    // before committing.
    const test_fast_step = b.step("test-fast", "Run the fast module tests (no containers or build integration)");
    test_fast_step.dependOn(stores_step);
    test_fast_step.dependOn(dirhash_step);
    test_fast_step.dependOn(mycelium_step);
    test_fast_step.dependOn(mvm_step);
    test_fast_step.dependOn(spore_step);
    test_fast_step.dependOn(zigcelium_step);
    test_fast_step.dependOn(wantfs_step);
    test_fast_step.dependOn(tui_step);
    test_fast_step.dependOn(mach_step);
    test_fast_step.dependOn(oci_step);
    test_fast_step.dependOn(publish_step);
    test_fast_step.dependOn(zio_step);
    test_fast_step.dependOn(kvm_step);

    // `check` is the step ZLS's build-on-save runs (`zig build check`). It
    // compiles every first-party module, test, and executable but never
    // installs or runs anything: each artifact below is deliberately a
    // check-only duplicate kept out of `b.installArtifact`/`addRunArtifact`, so
    // the build runner invokes the compiler with `-fno-emit-bin` and it stops
    // after semantic analysis instead of code-generating and linking. That is
    // what keeps the step fast. The set is driven from the same module lists
    // the real artifacts use, so coverage cannot drift.
    const check_step = b.step("check", "Check that the project compiles");

    // The com packages ship their own Zig build files, which assemble the dnu
    // sources directly instead of using the dnu package dependency. Compile
    // those build files as part of the test/check steps so a change to the dnu
    // module graph cannot silently break them.
    const com_guests_step = b.step("com-guests", "Build the com packages' standalone guest build files");
    addComGuestBuilds(b, com_guests_step);
    test_step.dependOn(com_guests_step);
    test_fast_step.dependOn(com_guests_step);
    check_step.dependOn(com_guests_step);

    // The dnu build targets: the guest-side modules, the bare-metal guests
    // they embed, the boot path, the benches, and the tests. stdlib/os/dnu/build.zig
    // owns them and hangs the dnu tests off the aggregate and check steps, so
    // nothing needs to be handed back.
    const dnu_payloads = dnu_build.add(b, target, zio_module, exec_mod, elf_mod, kvm_mod, test_step, test_fast_step, check_step);

    // The vm-executor tests boot the payloads installed under zig-out/bin/, so
    // they must depend on the install steps; otherwise changing linuxemu leaves
    // the test reading a stale ELF (the build runner has no other reason to
    // rebuild it).
    //
    // The aggregate `exec` step runs the unfiltered artifact, which contains
    // the same usermode tests, so it needs the installs too. Without them
    // `zig build exec` (and therefore `zig build test`) boots whatever guest
    // ELF already sits in zig-out/bin, which can predate host-side ABI changes
    // and fail inside the guest.
    const dnu_payload_steps = [_]*std.Build.Step{
        dnu_payloads.linuxemu_amd64,
        dnu_payloads.linuxemu_riscv64,
        dnu_payloads.guest_amd64,
        dnu_payloads.guest_riscv64,
        dnu_payloads.httpguest_amd64,
        dnu_payloads.httpguest_riscv64,
        dnu_payloads.github_guest_amd64,
        dnu_payloads.cloudflare_guest_amd64,
        dnu_payloads.pipeguest_amd64,
    };
    for (dnu_payload_steps) |payload_step| {
        exec_all_run.step.dependOn(payload_step);
        for (exec_test_runs, exec_test_groups) |run, group| {
            if (std.mem.eql(u8, group.step, "exec-vm") or std.mem.eql(u8, group.step, "exec-vm-native"))
                run.step.dependOn(payload_step);
        }
    }

    // Entry points: the installed executable.
    const check_exes = [_]struct { name: []const u8, module: *std.Build.Module }{
        .{ .name = "want", .module = cmd_mod },
    };
    for (check_exes) |spec| {
        const check = b.addExecutable(.{ .name = spec.name, .root_module = spec.module });
        check.step.dependOn(&embedded_bins.step);
        check_step.dependOn(&check.step);
    }

    // Every remaining test root. Executables do not compile `test` blocks, so
    // each root is duplicated as a check-only `addTest` (no matching
    // `addRunArtifact`, so the tests are type-checked but never run). The dnu
    // roots are added by `dnu_build.add`; this lists the rest. Several
    // @embedFile the generated shim/payload binaries, hence the `embedded_bins`
    // dependency.
    const check_test_modules = [_]*std.Build.Module{
        stores_tests.root_module,
        dirhash_tests.root_module,
        mycelium_tests.root_module,
        mvm_tests.root_module,
        spore_tests.root_module,
        zigcelium_tests.root_module,
        wantfs_tests.root_module,
        worktree_tests.root_module,
        tui_tests.root_module,
        sys_tests.root_module,
        mach_tests.root_module,
        nnc_tests.root_module,
        exec_tests.root_module,
        publish_tests.root_module,
        want_test_mod,
        exe_tests.root_module,
    };
    for (check_test_modules) |module| {
        const check = b.addTest(.{ .root_module = module });
        check.step.dependOn(&embedded_bins.step);
        check_step.dependOn(&check.step);
    }

    // `binaries` installs the static CLI for the requested `-Dtarget` as
    // `want`. It exists for the project's own build (`build/execs.want` via the
    // stdlib `zig.build`), which runs it once per release target in a pinned
    // container (a bare Zig tarball with no system libc, so it passes a `musl`
    // target and `-Doptimize=ReleaseFast`) and republishes the result under the
    // platform name `want_<os>_<arch>`. Keeping the installed name stable means
    // the release target list and its naming live entirely in `build/execs.want`.
    const binaries_step = b.step("binaries", "Install the static want CLI for the requested target");
    const install_bin = b.addInstallFile(exe.getEmittedBin(), "want");
    binaries_step.dependOn(&install_bin.step);
    // The usermode sandbox payloads (linuxemu) come from the dnu step builder;
    // only those are added, so `zig.build` does not pull the whole install.
    binaries_step.dependOn(dnu_payloads.linuxemu_riscv64);
    binaries_step.dependOn(dnu_payloads.linuxemu_amd64);
    binaries_step.dependOn(dnu_payloads.guest_riscv64);
    binaries_step.dependOn(dnu_payloads.guest_amd64);
    binaries_step.dependOn(dnu_payloads.httpguest_riscv64);
    binaries_step.dependOn(dnu_payloads.httpguest_amd64);
    binaries_step.dependOn(dnu_payloads.github_guest_amd64);
    binaries_step.dependOn(dnu_payloads.cloudflare_guest_amd64);
}

/// guestLessThan orders the discovered guest programs by stem, so the embedded
/// entries and the built executables have a stable order.
fn guestLessThan(_: void, a: []const u8, c: []const u8) bool {
    return std.mem.lessThan(u8, a, c);
}

/// wantTestFilterGuard panics at configure time if any `test "..."` declared in
/// `path` matches none of `groups`, or matches more than one. The build splits
/// a module's tests across filtered artifacts so they run in parallel; the
/// guard keeps the partition exact so a test is neither silently skipped nor
/// run twice. Only the simple `test "name"` form is understood, which is all
/// the test file uses.
fn wantTestFilterGuard(b: *std.Build, path: []const u8, groups: []const []const []const u8) void {
    b.dependOnFileContents(b.path(path));
    const io = b.graph.io;
    const root = b.root.openDir(io, ".", .{}) catch |err| {
        std.debug.panic("want test filter guard: cannot open build root: {s}", .{@errorName(err)});
    };
    defer root.close(io);
    const src = root.readFileAlloc(io, path, b.allocator, .unlimited) catch |err| {
        std.debug.panic("want test filter guard: cannot read {s}: {s}", .{ path, @errorName(err) });
    };
    defer b.allocator.free(src);

    var it = std.mem.splitScalar(u8, src, '\n');
    var test_count: usize = 0;
    while (it.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (!std.mem.startsWith(u8, trimmed, "test \"")) continue;
        const rest = trimmed["test \"".len..];
        const end = std.mem.indexOfScalar(u8, rest, '"') orelse continue;
        const name = rest[0..end];
        test_count += 1;

        var matches: usize = 0;
        for (groups) |group| {
            var group_matches = false;
            for (group) |filter| {
                if (std.mem.indexOf(u8, name, filter) != null) {
                    group_matches = true;
                    break;
                }
            }
            if (group_matches) matches += 1;
        }
        if (matches == 0) {
            std.debug.panic(
                "test not covered by any filter group in build.zig (it would not run): \"{s}\"",
                .{name},
            );
        }
        if (matches > 1) {
            std.debug.panic(
                "test matches {d} filter groups in build.zig (it would run {d} times): \"{s}\"",
                .{ matches, matches, name },
            );
        }
    }
    if (test_count == 0) {
        std.debug.panic("want test filter guard: no tests found in {s}", .{path});
    }
}

/// ExecTestFilters names one exec test artifact: the top-level step to expose
/// (`step`), its description, and the `--test-filter` substrings selecting
/// that executor's tests.
const ExecTestFilters = struct {
    step: []const u8,
    desc: []const u8,
    filters: []const []const u8,
};

/// execTestFilterGuard panics at configure time if any named test declared
/// under src/exec matches none of `groups`, or matches more than one. Exec
/// test names are qualified with the declaring file's path relative to the
/// module root ("host.host_test.test.<name>"), so the filters can partition
/// by executor file even though every file's import graph reaches the whole
/// module. Bare `test {` blocks are collected into every artifact (the
/// compiler only filters named tests), so they are not part of the partition.
/// The guard keeps it exact: a new test or test file is either covered by a
/// group or fails the build, and no named test runs twice.
fn execTestFilterGuard(b: *std.Build, groups: []const ExecTestFilters) void {
    const io = b.graph.io;
    const alloc = b.allocator;
    const dir = b.root.openDir(io, "src/exec", .{ .iterate = true }) catch |err| {
        std.debug.panic("exec test filter guard: cannot open src/exec: {s}", .{@errorName(err)});
    };
    defer dir.close(io);

    var walker = dir.walk(alloc) catch |err| {
        std.debug.panic("exec test filter guard: cannot walk src/exec: {s}", .{@errorName(err)});
    };
    defer walker.deinit();

    const covered = alloc.alloc(usize, groups.len) catch @panic("OOM");
    defer alloc.free(covered);
    @memset(covered, 0);

    var test_count: usize = 0;
    while (walker.next(io) catch |err| {
        std.debug.panic("exec test filter guard: cannot walk src/exec: {s}", .{@errorName(err)});
    }) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;
        // A new or edited test file must re-run the configure phase so the
        // guard sees it.
        b.dependOnFileContents(b.path(b.pathJoin(&.{ "src/exec", entry.path })));
        const src = dir.readFileAlloc(io, entry.path, alloc, .unlimited) catch |err| {
            std.debug.panic("exec test filter guard: cannot read src/exec/{s}: {s}", .{ entry.path, @errorName(err) });
        };
        defer alloc.free(src);

        const stem = entry.path[0 .. entry.path.len - ".zig".len];
        const prefix = std.mem.replaceOwned(u8, alloc, stem, "/", ".") catch @panic("OOM");
        defer alloc.free(prefix);

        var it = std.mem.splitScalar(u8, src, '\n');
        while (it.next()) |line| {
            const trimmed = std.mem.trimStart(u8, line, " \t");
            if (!std.mem.startsWith(u8, trimmed, "test \"")) continue;
            const rest = trimmed["test \"".len..];
            const end = std.mem.indexOfScalar(u8, rest, '"') orelse continue;
            const name = std.fmt.allocPrint(alloc, "{s}.test.{s}", .{ prefix, rest[0..end] }) catch @panic("OOM");
            defer alloc.free(name);
            test_count += 1;

            var matches: usize = 0;
            for (groups, 0..) |group, gi| {
                var group_matches = false;
                for (group.filters) |filter| {
                    if (std.mem.indexOf(u8, name, filter) != null) {
                        group_matches = true;
                        break;
                    }
                }
                if (group_matches) {
                    matches += 1;
                    covered[gi] += 1;
                }
            }
            if (matches == 0) {
                std.debug.panic(
                    "exec test not covered by any exec-* filter group in build.zig (it would not run): \"{s}\"",
                    .{name},
                );
            }
            if (matches > 1) {
                std.debug.panic(
                    "exec test matches {d} exec-* filter groups in build.zig (it would run {d} times): \"{s}\"",
                    .{ matches, matches, name },
                );
            }
        }
    }

    if (test_count == 0) {
        std.debug.panic("exec test filter guard: no tests found under src/exec", .{});
    }
    for (groups, covered) |group, n| {
        if (n == 0) {
            std.debug.panic("exec test filter guard: {s} matches no tests", .{group.step});
        }
    }
}

const FileEntry = struct {
    path: []const u8,
    data: []const u8,
};

fn ltFileEntry(_: void, a: FileEntry, b: FileEntry) bool {
    return std.mem.order(u8, a.path, b.path) == .lt;
}

/// addComGuestBuilds compiles each `stdlib/com/<name>/build.zig` guest through
/// its own standalone build file and hangs the build on the given steps. The
/// guest build files wire the dnu sources by relative path, so compiling them
/// here catches module-graph drift that the root dnu package build would miss.
fn addComGuestBuilds(b: *std.Build, step: *std.Build.Step) void {
    const packages = [_][]const u8{ "github", "cloudflare" };
    for (packages) |name| {
        const cache_dir = b.fmt(".zig-cache/com-{s}-guest", .{name});
        const run = b.addSystemCommand(&.{ b.graph.zig_exe, "build" });
        run.setName(b.fmt("build com/{s} guest", .{name}));
        run.addArg("--build-file");
        run.addFileArg(b.path(b.fmt("stdlib/com/{s}/build.zig", .{name})));
        run.addArgs(&.{
            "--prefix",    b.pathJoin(&.{ cache_dir, "out" }),
            "--cache-dir", b.pathJoin(&.{ cache_dir, "cache" }),
        });
        run.setCwd(b.path("."));
        run.stdio = .inherit;
        step.dependOn(&run.step);
    }
}

/// buildWasmShim builds the dnu/usermode wasm shim from its own Zig package
/// (stdlib/lang/wasm, which carries the zwasm dependency) and returns the ELF
/// bytes. Running the package build here keeps the root package free of a
/// wasm dependency while still shipping the shim inside the want stdlib.
fn buildWasmShim(b: *std.Build) ![]u8 {
    // Register every shim input so the configure phase reruns when the Zig
    // package or its vendored zwasm changes.
    {
        const dir = try b.root.openDir(b.graph.io, "stdlib/lang/wasm", .{ .iterate = true });
        defer dir.close(b.graph.io);
        var walker = try dir.walk(b.allocator);
        defer walker.deinit();
        while (try walker.next(b.graph.io)) |entry| {
            if (entry.kind != .file) continue;
            b.dependOnFileContents(b.path(b.pathJoin(&.{ "stdlib/lang/wasm", entry.path })));
        }
    }
    const build_file = try b.root.joinString(b.allocator, "stdlib/lang/wasm/build.zig");
    const cache = try b.root.joinString(b.allocator, ".zig-cache/wasm-shim");
    const prefix = b.pathJoin(&.{ cache, "out" });
    try std.Io.Dir.cwd().createDirPath(b.graph.io, prefix);
    const argv = [_][]const u8{
        b.graph.zig_exe,
        "build",
        "--build-file",
        build_file,
        "--prefix",
        prefix,
        "--cache-dir",
        b.pathJoin(&.{ cache, "cache" }),
    };
    const res = try std.process.run(b.allocator, b.graph.io, .{
        .argv = &argv,
    });
    defer b.allocator.free(res.stdout);
    defer b.allocator.free(res.stderr);
    switch (res.term) {
        .exited => |code| if (code != 0) {
            std.debug.print("wasm shim build failed ({d}): {s}\n", .{ code, res.stderr });
            return error.WasmShimBuildFailed;
        },
        else => return error.WasmShimBuildFailed,
    }
    const bin_path = b.pathJoin(&.{ prefix, "bin", "wasm" });
    return std.Io.Dir.cwd().readFileAlloc(b.graph.io, bin_path, b.allocator, .unlimited);
}

fn embedDirJSONExtra(b: *std.Build, dirpath: []const u8, extra: FileEntry) ![]const u8 {
    const ents = try embedDir(b, dirpath);
    var list: std.ArrayList(FileEntry) = .empty;
    defer list.deinit(b.allocator);
    try list.ensureTotalCapacity(b.allocator, ents.len + 1);
    for (ents) |e| {
        if (std.mem.eql(u8, e.path, extra.path)) continue;
        try list.append(b.allocator, e);
    }
    try list.append(b.allocator, extra);
    std.mem.sort(FileEntry, list.items, {}, ltFileEntry);
    var out = std.Io.Writer.Allocating.init(b.allocator);
    defer out.deinit();
    var w = &out.writer;
    try w.writeAll("{");
    for (list.items, 0..) |entry, i| {
        if (i != 0) try w.writeByte(',');
        try std.json.Stringify.value(entry.path, .{}, w);
        try w.writeByte(':');
        if (std.unicode.utf8ValidateSlice(entry.data)) {
            try std.json.Stringify.value(entry.data, .{}, w);
        } else {
            const enc_len = std.base64.standard.Encoder.calcSize(entry.data.len);
            const b64 = try b.allocator.alloc(u8, enc_len);
            defer b.allocator.free(b64);
            _ = std.base64.standard.Encoder.encode(b64, entry.data);
            try w.writeAll("{\"base64\":");
            try std.json.Stringify.value(b64, .{}, w);
            try w.writeByte('}');
        }
    }
    try w.writeAll("}");
    return out.toOwnedSlice();
}

fn embedDirJSON(b: *std.Build, dirpath: []const u8) ![]const u8 {
    const ents = try embedDir(b, dirpath);
    var out = std.Io.Writer.Allocating.init(b.allocator);
    defer out.deinit();
    var w = &out.writer;
    try w.writeAll("{");
    for (ents, 0..) |entry, i| {
        if (i != 0) try w.writeByte(',');
        try std.json.Stringify.value(entry.path, .{}, w);
        try w.writeByte(':');
        try std.json.Stringify.value(entry.data, .{}, w);
    }
    try w.writeAll("}");
    return out.toOwnedSlice();
}

/// selfContainedZigPackages are stdlib packages with their own build.zig and
/// dependencies. Only their Spore files belong in the embedded want stdlib;
/// their Zig sources and vendored trees are compiled by their own build, and
/// any payload they produce is injected as a separate embedded entry.
const selfContainedZigPackages = [_][]const u8{
    "lang/wasm/",
};

/// isEmbeddedFile selects what the embedded stdlib carries: spore packages,
/// plus the Zig and linker sources a stdlib package builds its guest programs
/// from. The extra files are invisible to spore imports (which read `.sp`
/// only); `#embedFile` and the rendered `LATEST` filesystem are how a package
/// reaches them.
fn isEmbeddedFile(path: []const u8) bool {
    for (selfContainedZigPackages) |prefix| {
        if (std.mem.startsWith(u8, path, prefix) and !std.mem.endsWith(u8, path, ".sp")) return false;
    }
    const exts = [_][]const u8{ ".sp", ".zig", ".ld", ".S", ".zon" };
    for (exts) |ext| {
        if (std.mem.endsWith(u8, path, ext)) return true;
    }
    return false;
}

fn embedDir(b: *std.Build, dirpath: []const u8) ![]const FileEntry {
    const io = b.graph.io;
    const alloc = b.allocator;
    const dir = try b.root.openDir(io, dirpath, .{ .iterate = true });

    // Register every walked directory's contents so that adding or removing a
    // .sp file re-runs the configure phase (and regenerates the embedded JSON),
    // not just changing an existing file's contents.
    b.dependOnDirectoryContents(b.path(dirpath));

    var list: std.ArrayList(FileEntry) = .empty;
    errdefer list.deinit(alloc);
    var walker = try dir.walk(alloc);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) {
            b.dependOnDirectoryContents(b.path(b.pathJoin(&.{ dirpath, entry.path })));
            continue;
        }
        if (entry.kind != .file) continue;
        if (!isEmbeddedFile(entry.path)) continue;
        // The embedded JSON depends on these files' contents; register them so
        // the configure phase re-runs (and the embedded stdlib regenerates)
        // when a source file changes, without a manual cache wipe.
        b.dependOnFileContents(b.path(b.pathJoin(&.{ dirpath, entry.path })));
        const data = try dir.readFileAlloc(io, entry.path, b.allocator, .unlimited);
        const path = try b.allocator.dupe(u8, entry.path);
        try list.append(b.allocator, .{ .path = path, .data = data });
    }
    std.mem.sort(FileEntry, list.items, {}, ltFileEntry);
    return list.items;
}
