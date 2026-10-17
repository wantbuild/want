//! io_forward is a comptime-forwarding std.Io.VTable: every method calls
//! the same method on the wrapped io's `base` field, rewriting the first
//! (userdata) argument from the wrapper to the base's userdata. A wrapper
//! type `T` used with Forward must have:
//!
//!   base: std.Io,
//!   fn netConnectIp(self: *T, *const Io.net.IpAddress,
//!       Io.net.IpAddress.ConnectOptions) Io.net.IpAddress.ConnectError!Io.net.Socket,
//!
//! The forwarders are generated from std.Io.VTable itself, so they stay in
//! lockstep with std: if the vtable gains a field, `vtable` below fails to
//! compile until the field is added. Do not hand-edit; regenerate and
//! format with:
//!
//!   zig run tool/gen_io_forward.zig > src/exec/io/io_forward.zig
//!   zig fmt src/exec/io/io_forward.zig

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const process = std.process;

pub fn Forward(comptime T: type) type {
    return struct {
        fn fwd_crashHandler(a0: ?*anyopaque) void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.crashHandler(self.base.userdata);
        }

        fn fwd_async(a0: ?*anyopaque, a1: []u8, a2: mem.Alignment, a3: []const u8, a4: mem.Alignment, a5: *const fn (*const anyopaque, *anyopaque) void) ?*Io.AnyFuture {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.async(self.base.userdata, a1, a2, a3, a4, a5);
        }

        fn fwd_concurrent(a0: ?*anyopaque, a1: usize, a2: mem.Alignment, a3: []const u8, a4: mem.Alignment, a5: *const fn (*const anyopaque, *anyopaque) void) error{ConcurrencyUnavailable}!*Io.AnyFuture {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.concurrent(self.base.userdata, a1, a2, a3, a4, a5);
        }

        fn fwd_await(a0: ?*anyopaque, a1: *Io.AnyFuture, a2: []u8, a3: mem.Alignment) void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.await(self.base.userdata, a1, a2, a3);
        }

        fn fwd_cancel(a0: ?*anyopaque, a1: *Io.AnyFuture, a2: []u8, a3: mem.Alignment) void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.cancel(self.base.userdata, a1, a2, a3);
        }

        fn fwd_groupAsync(a0: ?*anyopaque, a1: *Io.Group, a2: []const u8, a3: mem.Alignment, a4: *const fn (*const anyopaque) void) void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.groupAsync(self.base.userdata, a1, a2, a3, a4);
        }

        fn fwd_groupConcurrent(a0: ?*anyopaque, a1: *Io.Group, a2: []const u8, a3: mem.Alignment, a4: *const fn (*const anyopaque) void) error{ConcurrencyUnavailable}!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.groupConcurrent(self.base.userdata, a1, a2, a3, a4);
        }

        fn fwd_groupAwait(a0: ?*anyopaque, a1: *Io.Group, a2: *anyopaque) error{Canceled}!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.groupAwait(self.base.userdata, a1, a2);
        }

        fn fwd_groupCancel(a0: ?*anyopaque, a1: *Io.Group, a2: *anyopaque) void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.groupCancel(self.base.userdata, a1, a2);
        }

        fn fwd_recancel(a0: ?*anyopaque) void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.recancel(self.base.userdata);
        }

        fn fwd_swapCancelProtection(a0: ?*anyopaque, a1: Io.CancelProtection) Io.CancelProtection {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.swapCancelProtection(self.base.userdata, a1);
        }

        fn fwd_checkCancel(a0: ?*anyopaque) error{Canceled}!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.checkCancel(self.base.userdata);
        }

        fn fwd_futexWait(a0: ?*anyopaque, a1: *const u32, a2: u32, a3: Io.Timeout) error{Canceled}!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.futexWait(self.base.userdata, a1, a2, a3);
        }

        fn fwd_futexWaitUncancelable(a0: ?*anyopaque, a1: *const u32, a2: u32) void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.futexWaitUncancelable(self.base.userdata, a1, a2);
        }

        fn fwd_futexWake(a0: ?*anyopaque, a1: *const u32, a2: u32) void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.futexWake(self.base.userdata, a1, a2);
        }

        fn fwd_operate(a0: ?*anyopaque, a1: Io.Operation) error{Canceled}!Io.Operation.Result {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.operate(self.base.userdata, a1);
        }

        fn fwd_batchAwaitAsync(a0: ?*anyopaque, a1: *Io.Batch) error{Canceled}!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.batchAwaitAsync(self.base.userdata, a1);
        }

        fn fwd_batchAwaitConcurrent(a0: ?*anyopaque, a1: *Io.Batch, a2: Io.Timeout) error{ Canceled, ConcurrencyUnavailable, Timeout }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.batchAwaitConcurrent(self.base.userdata, a1, a2);
        }

        fn fwd_batchCancel(a0: ?*anyopaque, a1: *Io.Batch) void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.batchCancel(self.base.userdata, a1);
        }

        fn fwd_dirCreateDir(a0: ?*anyopaque, a1: Io.Dir, a2: []const u8, a3: Io.File.Permissions) error{ AccessDenied, BadPathName, Canceled, DiskQuota, FileNotFound, LinkQuotaExceeded, NameTooLong, NetworkNotFound, NoDevice, NoSpaceLeft, NotDir, PathAlreadyExists, PermissionDenied, ReadOnlyFileSystem, SymLinkLoop, SystemResources, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirCreateDir(self.base.userdata, a1, a2, a3);
        }

        fn fwd_dirCreateDirPath(a0: ?*anyopaque, a1: Io.Dir, a2: []const u8, a3: Io.File.Permissions) error{ AccessDenied, AntivirusInterference, BadPathName, Canceled, DeviceBusy, DiskQuota, FileBusy, FileLocksUnsupported, FileNotFound, FileTooBig, IsDir, LinkQuotaExceeded, NameTooLong, NetworkNotFound, NoDevice, NoSpaceLeft, NotDir, PathAlreadyExists, PermissionDenied, PipeBusy, ProcessFdQuotaExceeded, ReadOnlyFileSystem, Streaming, SymLinkLoop, SystemFdQuotaExceeded, SystemResources, Unexpected, WouldBlock }!Io.Dir.CreatePathStatus {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirCreateDirPath(self.base.userdata, a1, a2, a3);
        }

        fn fwd_dirCreateDirPathOpen(a0: ?*anyopaque, a1: Io.Dir, a2: []const u8, a3: Io.File.Permissions, a4: Io.Dir.OpenOptions) error{ AccessDenied, AntivirusInterference, BadPathName, Canceled, DeviceBusy, DiskQuota, FileBusy, FileLocksUnsupported, FileNotFound, FileTooBig, IsDir, LinkQuotaExceeded, NameTooLong, NetworkNotFound, NoDevice, NoSpaceLeft, NotDir, PathAlreadyExists, PermissionDenied, PipeBusy, ProcessFdQuotaExceeded, ReadOnlyFileSystem, Streaming, SymLinkLoop, SystemFdQuotaExceeded, SystemResources, Unexpected, WouldBlock }!Io.Dir {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirCreateDirPathOpen(self.base.userdata, a1, a2, a3, a4);
        }

        fn fwd_dirOpenDir(a0: ?*anyopaque, a1: Io.Dir, a2: []const u8, a3: Io.Dir.OpenOptions) error{ AccessDenied, BadPathName, Canceled, FileNotFound, NameTooLong, NetworkNotFound, NoDevice, NotDir, PermissionDenied, ProcessFdQuotaExceeded, SymLinkLoop, SystemFdQuotaExceeded, SystemResources, Unexpected }!Io.Dir {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirOpenDir(self.base.userdata, a1, a2, a3);
        }

        fn fwd_dirStat(a0: ?*anyopaque, a1: Io.Dir) error{ AccessDenied, Canceled, PermissionDenied, Streaming, SystemResources, Unexpected }!Io.File.Stat {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirStat(self.base.userdata, a1);
        }

        fn fwd_dirStatFile(a0: ?*anyopaque, a1: Io.Dir, a2: []const u8, a3: Io.Dir.StatFileOptions) error{ AccessDenied, AntivirusInterference, BadPathName, Canceled, DeviceBusy, FileBusy, FileLocksUnsupported, FileNotFound, FileTooBig, IsDir, NameTooLong, NetworkNotFound, NoDevice, NoSpaceLeft, NotDir, PathAlreadyExists, PermissionDenied, PipeBusy, ProcessFdQuotaExceeded, ReadOnlyFileSystem, Streaming, SymLinkLoop, SystemFdQuotaExceeded, SystemResources, Unexpected, WouldBlock }!Io.File.Stat {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirStatFile(self.base.userdata, a1, a2, a3);
        }

        fn fwd_dirAccess(a0: ?*anyopaque, a1: Io.Dir, a2: []const u8, a3: Io.Dir.AccessOptions) error{ AccessDenied, BadPathName, Canceled, FileBusy, FileNotFound, InputOutput, NameTooLong, PermissionDenied, ReadOnlyFileSystem, SymLinkLoop, SystemResources, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirAccess(self.base.userdata, a1, a2, a3);
        }

        fn fwd_dirCreateFile(a0: ?*anyopaque, a1: Io.Dir, a2: []const u8, a3: Io.Dir.CreateFileOptions) error{ AccessDenied, AntivirusInterference, BadPathName, Canceled, DeviceBusy, FileBusy, FileLocksUnsupported, FileNotFound, FileTooBig, IsDir, NameTooLong, NetworkNotFound, NoDevice, NoSpaceLeft, NotDir, PathAlreadyExists, PermissionDenied, PipeBusy, ProcessFdQuotaExceeded, ReadOnlyFileSystem, SymLinkLoop, SystemFdQuotaExceeded, SystemResources, Unexpected, WouldBlock }!Io.File {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirCreateFile(self.base.userdata, a1, a2, a3);
        }

        fn fwd_dirCreateFileAtomic(a0: ?*anyopaque, a1: Io.Dir, a2: []const u8, a3: Io.Dir.CreateFileAtomicOptions) error{ AccessDenied, AntivirusInterference, BadPathName, Canceled, FileBusy, FileNotFound, NameTooLong, NetworkNotFound, NoDevice, NoSpaceLeft, NotDir, PermissionDenied, ProcessFdQuotaExceeded, ReadOnlyFileSystem, SymLinkLoop, SystemFdQuotaExceeded, SystemResources, Unexpected, WouldBlock }!Io.File.Atomic {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirCreateFileAtomic(self.base.userdata, a1, a2, a3);
        }

        fn fwd_dirOpenFile(a0: ?*anyopaque, a1: Io.Dir, a2: []const u8, a3: Io.Dir.OpenFileOptions) error{ AccessDenied, AntivirusInterference, BadPathName, Canceled, DeviceBusy, FileBusy, FileLocksUnsupported, FileNotFound, FileTooBig, IsDir, NameTooLong, NetworkNotFound, NoDevice, NoSpaceLeft, NotDir, PathAlreadyExists, PermissionDenied, PipeBusy, ProcessFdQuotaExceeded, ReadOnlyFileSystem, SymLinkLoop, SystemFdQuotaExceeded, SystemResources, Unexpected, WouldBlock }!Io.File {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirOpenFile(self.base.userdata, a1, a2, a3);
        }

        fn fwd_dirClose(a0: ?*anyopaque, a1: []const Io.Dir) void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirClose(self.base.userdata, a1);
        }

        fn fwd_dirRead(a0: ?*anyopaque, a1: *Io.Dir.Reader, a2: []Io.Dir.Entry) error{ AccessDenied, Canceled, PermissionDenied, SystemResources, Unexpected }!usize {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirRead(self.base.userdata, a1, a2);
        }

        fn fwd_dirRealPath(a0: ?*anyopaque, a1: Io.Dir, a2: []u8) error{ AccessDenied, AntivirusInterference, Canceled, DeviceBusy, FileBusy, FileNotFound, FileSystem, FileTooBig, InputOutput, IsDir, NameTooLong, NetworkNotFound, NoDevice, NoSpaceLeft, NotDir, OperationUnsupported, PathAlreadyExists, PermissionDenied, PipeBusy, ProcessFdQuotaExceeded, SymLinkLoop, SystemFdQuotaExceeded, SystemResources, Unexpected, UnrecognizedVolume }!usize {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirRealPath(self.base.userdata, a1, a2);
        }

        fn fwd_dirRealPathFile(a0: ?*anyopaque, a1: Io.Dir, a2: []const u8, a3: []u8) error{ AccessDenied, AntivirusInterference, BadPathName, Canceled, DeviceBusy, FileBusy, FileNotFound, FileSystem, FileTooBig, InputOutput, IsDir, NameTooLong, NetworkNotFound, NoDevice, NoSpaceLeft, NotDir, OperationUnsupported, PathAlreadyExists, PermissionDenied, PipeBusy, ProcessFdQuotaExceeded, SymLinkLoop, SystemFdQuotaExceeded, SystemResources, Unexpected, UnrecognizedVolume }!usize {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirRealPathFile(self.base.userdata, a1, a2, a3);
        }

        fn fwd_dirDeleteFile(a0: ?*anyopaque, a1: Io.Dir, a2: []const u8) error{ AccessDenied, BadPathName, Canceled, FileBusy, FileNotFound, FileSystem, IsDir, NameTooLong, NetworkNotFound, NotDir, PermissionDenied, ReadOnlyFileSystem, SymLinkLoop, SystemResources, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirDeleteFile(self.base.userdata, a1, a2);
        }

        fn fwd_dirDeleteDir(a0: ?*anyopaque, a1: Io.Dir, a2: []const u8) error{ AccessDenied, BadPathName, Canceled, DirNotEmpty, FileBusy, FileNotFound, FileSystem, NameTooLong, NetworkNotFound, NotDir, PermissionDenied, ReadOnlyFileSystem, SymLinkLoop, SystemResources, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirDeleteDir(self.base.userdata, a1, a2);
        }

        fn fwd_dirRename(a0: ?*anyopaque, a1: Io.Dir, a2: []const u8, a3: Io.Dir, a4: []const u8) error{ AccessDenied, AntivirusInterference, BadPathName, Canceled, CrossDevice, DirNotEmpty, DiskQuota, FileBusy, FileNotFound, HardwareFailure, IsDir, LinkQuotaExceeded, NameTooLong, NetworkNotFound, NoDevice, NoSpaceLeft, NotDir, PermissionDenied, PipeBusy, ReadOnlyFileSystem, SymLinkLoop, SystemResources, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirRename(self.base.userdata, a1, a2, a3, a4);
        }

        fn fwd_dirRenamePreserve(a0: ?*anyopaque, a1: Io.Dir, a2: []const u8, a3: Io.Dir, a4: []const u8) error{ AccessDenied, AntivirusInterference, BadPathName, Canceled, CrossDevice, DirNotEmpty, DiskQuota, FileBusy, FileNotFound, HardwareFailure, IsDir, LinkQuotaExceeded, NameTooLong, NetworkNotFound, NoDevice, NoSpaceLeft, NotDir, OperationUnsupported, PathAlreadyExists, PermissionDenied, PipeBusy, ReadOnlyFileSystem, SymLinkLoop, SystemResources, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirRenamePreserve(self.base.userdata, a1, a2, a3, a4);
        }

        fn fwd_dirSymLink(a0: ?*anyopaque, a1: Io.Dir, a2: []const u8, a3: []const u8, a4: Io.Dir.SymLinkFlags) error{ AccessDenied, BadPathName, Canceled, DiskQuota, FileNotFound, FileSystem, NameTooLong, NetworkNotFound, NoSpaceLeft, NotDir, PathAlreadyExists, PermissionDenied, ReadOnlyFileSystem, SymLinkLoop, SystemResources, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirSymLink(self.base.userdata, a1, a2, a3, a4);
        }

        fn fwd_dirReadLink(a0: ?*anyopaque, a1: Io.Dir, a2: []const u8, a3: []u8) error{ AccessDenied, AntivirusInterference, BadPathName, Canceled, FileBusy, FileNotFound, FileSystem, NameTooLong, NetworkNotFound, NotDir, NotLink, PermissionDenied, SymLinkLoop, SystemResources, Unexpected, UnsupportedReparsePointType }!usize {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirReadLink(self.base.userdata, a1, a2, a3);
        }

        fn fwd_dirSetOwner(a0: ?*anyopaque, a1: Io.Dir, a2: ?u32, a3: ?u32) error{ AccessDenied, Canceled, FileNotFound, InputOutput, PermissionDenied, ReadOnlyFileSystem, SymLinkLoop, SystemResources, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirSetOwner(self.base.userdata, a1, a2, a3);
        }

        fn fwd_dirSetFileOwner(a0: ?*anyopaque, a1: Io.Dir, a2: []const u8, a3: ?u32, a4: ?u32, a5: Io.Dir.SetFileOwnerOptions) error{ AccessDenied, BadPathName, Canceled, FileNotFound, InputOutput, NameTooLong, PermissionDenied, ReadOnlyFileSystem, SymLinkLoop, SystemResources, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirSetFileOwner(self.base.userdata, a1, a2, a3, a4, a5);
        }

        fn fwd_dirSetPermissions(a0: ?*anyopaque, a1: Io.Dir, a2: Io.File.Permissions) error{ AccessDenied, Canceled, FileNotFound, InputOutput, PermissionDenied, ReadOnlyFileSystem, SymLinkLoop, SystemResources, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirSetPermissions(self.base.userdata, a1, a2);
        }

        fn fwd_dirSetFilePermissions(a0: ?*anyopaque, a1: Io.Dir, a2: []const u8, a3: Io.File.Permissions, a4: Io.Dir.SetFilePermissionsOptions) error{ AccessDenied, BadPathName, Canceled, FileNotFound, InputOutput, NameTooLong, OperationUnsupported, PermissionDenied, ProcessFdQuotaExceeded, ReadOnlyFileSystem, SymLinkLoop, SystemFdQuotaExceeded, SystemResources, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirSetFilePermissions(self.base.userdata, a1, a2, a3, a4);
        }

        fn fwd_dirSetTimestamps(a0: ?*anyopaque, a1: Io.Dir, a2: []const u8, a3: Io.Dir.SetTimestampsOptions) error{ AccessDenied, BadPathName, Canceled, NameTooLong, PermissionDenied, ReadOnlyFileSystem, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirSetTimestamps(self.base.userdata, a1, a2, a3);
        }

        fn fwd_dirHardLink(a0: ?*anyopaque, a1: Io.Dir, a2: []const u8, a3: Io.Dir, a4: []const u8, a5: Io.File.HardLinkOptions) error{ AccessDenied, BadPathName, Canceled, CrossDevice, DiskQuota, FileNotFound, HardwareFailure, LinkQuotaExceeded, NameTooLong, NoSpaceLeft, NotDir, OperationUnsupported, PathAlreadyExists, PermissionDenied, ReadOnlyFileSystem, SymLinkLoop, SystemResources, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.dirHardLink(self.base.userdata, a1, a2, a3, a4, a5);
        }

        fn fwd_fileStat(a0: ?*anyopaque, a1: Io.File) error{ AccessDenied, Canceled, PermissionDenied, Streaming, SystemResources, Unexpected }!Io.File.Stat {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileStat(self.base.userdata, a1);
        }

        fn fwd_fileLength(a0: ?*anyopaque, a1: Io.File) error{ AccessDenied, Canceled, PermissionDenied, Streaming, SystemResources, Unexpected }!u64 {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileLength(self.base.userdata, a1);
        }

        fn fwd_fileClose(a0: ?*anyopaque, a1: []const Io.File) void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileClose(self.base.userdata, a1);
        }

        fn fwd_fileWritePositional(a0: ?*anyopaque, a1: Io.File, a2: []const u8, a3: []const []const u8, a4: usize, a5: u64) error{ AccessDenied, BrokenPipe, Canceled, DeviceBusy, DiskQuota, FileBusy, FileTooBig, InputOutput, LockViolation, NoDevice, NoSpaceLeft, NotOpenForWriting, PermissionDenied, SystemResources, Unexpected, Unseekable, WouldBlock }!usize {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileWritePositional(self.base.userdata, a1, a2, a3, a4, a5);
        }

        fn fwd_fileWriteFileStreaming(a0: ?*anyopaque, a1: Io.File, a2: []const u8, a3: *Io.File.Reader, a4: Io.Limit) error{ AccessDenied, BrokenPipe, Canceled, CorruptedData, DeviceBusy, DiskQuota, EndOfStream, FileBusy, FileTooBig, InputOutput, LockViolation, NoDevice, NoSpaceLeft, NotOpenForWriting, PermissionDenied, ReadFailed, SystemResources, Unexpected, Unimplemented, WouldBlock }!usize {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileWriteFileStreaming(self.base.userdata, a1, a2, a3, a4);
        }

        fn fwd_fileWriteFilePositional(a0: ?*anyopaque, a1: Io.File, a2: []const u8, a3: *Io.File.Reader, a4: Io.Limit, a5: u64) error{ AccessDenied, BrokenPipe, Canceled, CorruptedData, DeviceBusy, DiskQuota, EndOfStream, FileBusy, FileTooBig, InputOutput, LockViolation, NoDevice, NoSpaceLeft, NotOpenForWriting, PermissionDenied, ReadFailed, SystemResources, Unexpected, Unimplemented, Unseekable, WouldBlock }!usize {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileWriteFilePositional(self.base.userdata, a1, a2, a3, a4, a5);
        }

        fn fwd_fileReadPositional(a0: ?*anyopaque, a1: Io.File, a2: []const []u8, a3: u64) error{ AccessDenied, Canceled, InputOutput, IsDir, LockViolation, NotOpenForReading, SystemResources, Unexpected, Unseekable, WouldBlock }!usize {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileReadPositional(self.base.userdata, a1, a2, a3);
        }

        fn fwd_fileSeekBy(a0: ?*anyopaque, a1: Io.File, a2: i64) error{ AccessDenied, Canceled, Unexpected, Unseekable }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileSeekBy(self.base.userdata, a1, a2);
        }

        fn fwd_fileSeekTo(a0: ?*anyopaque, a1: Io.File, a2: u64) error{ AccessDenied, Canceled, Unexpected, Unseekable }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileSeekTo(self.base.userdata, a1, a2);
        }

        fn fwd_fileSync(a0: ?*anyopaque, a1: Io.File) error{ AccessDenied, Canceled, DiskQuota, InputOutput, NoSpaceLeft, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileSync(self.base.userdata, a1);
        }

        fn fwd_fileIsTty(a0: ?*anyopaque, a1: Io.File) error{Canceled}!bool {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileIsTty(self.base.userdata, a1);
        }

        fn fwd_fileEnableAnsiEscapeCodes(a0: ?*anyopaque, a1: Io.File) error{ Canceled, NotTerminalDevice, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileEnableAnsiEscapeCodes(self.base.userdata, a1);
        }

        fn fwd_fileSupportsAnsiEscapeCodes(a0: ?*anyopaque, a1: Io.File) error{Canceled}!bool {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileSupportsAnsiEscapeCodes(self.base.userdata, a1);
        }

        fn fwd_fileSetLength(a0: ?*anyopaque, a1: Io.File, a2: u64) error{ AccessDenied, Canceled, FileBusy, FileTooBig, InputOutput, NonResizable, PermissionDenied, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileSetLength(self.base.userdata, a1, a2);
        }

        fn fwd_fileSetOwner(a0: ?*anyopaque, a1: Io.File, a2: ?u32, a3: ?u32) error{ AccessDenied, Canceled, FileNotFound, InputOutput, PermissionDenied, ReadOnlyFileSystem, SymLinkLoop, SystemResources, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileSetOwner(self.base.userdata, a1, a2, a3);
        }

        fn fwd_fileSetPermissions(a0: ?*anyopaque, a1: Io.File, a2: Io.File.Permissions) error{ AccessDenied, Canceled, FileNotFound, InputOutput, PermissionDenied, ReadOnlyFileSystem, SymLinkLoop, SystemResources, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileSetPermissions(self.base.userdata, a1, a2);
        }

        fn fwd_fileSetTimestamps(a0: ?*anyopaque, a1: Io.File, a2: Io.File.SetTimestampsOptions) error{ AccessDenied, Canceled, PermissionDenied, ReadOnlyFileSystem, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileSetTimestamps(self.base.userdata, a1, a2);
        }

        fn fwd_fileLock(a0: ?*anyopaque, a1: Io.File, a2: Io.File.Lock) error{ Canceled, FileLocksUnsupported, SystemResources, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileLock(self.base.userdata, a1, a2);
        }

        fn fwd_fileTryLock(a0: ?*anyopaque, a1: Io.File, a2: Io.File.Lock) error{ Canceled, FileLocksUnsupported, SystemResources, Unexpected }!bool {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileTryLock(self.base.userdata, a1, a2);
        }

        fn fwd_fileUnlock(a0: ?*anyopaque, a1: Io.File) void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileUnlock(self.base.userdata, a1);
        }

        fn fwd_fileDowngradeLock(a0: ?*anyopaque, a1: Io.File) error{ Canceled, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileDowngradeLock(self.base.userdata, a1);
        }

        fn fwd_fileRealPath(a0: ?*anyopaque, a1: Io.File, a2: []u8) error{ AccessDenied, AntivirusInterference, Canceled, DeviceBusy, FileBusy, FileNotFound, FileSystem, FileTooBig, InputOutput, IsDir, NameTooLong, NetworkNotFound, NoDevice, NoSpaceLeft, NotDir, OperationUnsupported, PathAlreadyExists, PermissionDenied, PipeBusy, ProcessFdQuotaExceeded, SymLinkLoop, SystemFdQuotaExceeded, SystemResources, Unexpected, UnrecognizedVolume }!usize {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileRealPath(self.base.userdata, a1, a2);
        }

        fn fwd_fileHardLink(a0: ?*anyopaque, a1: Io.File, a2: Io.Dir, a3: []const u8, a4: Io.File.HardLinkOptions) error{ AccessDenied, BadPathName, Canceled, CrossDevice, DiskQuota, FileNotFound, HardwareFailure, LinkQuotaExceeded, NameTooLong, NoSpaceLeft, NotDir, OperationUnsupported, PathAlreadyExists, PermissionDenied, ReadOnlyFileSystem, SymLinkLoop, SystemResources, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileHardLink(self.base.userdata, a1, a2, a3, a4);
        }

        fn fwd_fileMemoryMapCreate(a0: ?*anyopaque, a1: Io.File, a2: Io.File.MemoryMap.CreateOptions) error{ AccessDenied, Canceled, InputOutput, IsDir, LockViolation, LockedMemoryLimitExceeded, NotOpenForReading, OutOfMemory, PermissionDenied, ProcessFdQuotaExceeded, SystemFdQuotaExceeded, SystemResources, Unexpected, Unseekable, WouldBlock }!Io.File.MemoryMap {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileMemoryMapCreate(self.base.userdata, a1, a2);
        }

        fn fwd_fileMemoryMapDestroy(a0: ?*anyopaque, a1: *Io.File.MemoryMap) void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileMemoryMapDestroy(self.base.userdata, a1);
        }

        fn fwd_fileMemoryMapSetLength(a0: ?*anyopaque, a1: *Io.File.MemoryMap, a2: usize) error{ AccessDenied, Canceled, FileBusy, FileTooBig, InputOutput, LockedMemoryLimitExceeded, NonResizable, OperationUnsupported, OutOfMemory, PermissionDenied, ProcessFdQuotaExceeded, SystemFdQuotaExceeded, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileMemoryMapSetLength(self.base.userdata, a1, a2);
        }

        fn fwd_fileMemoryMapRead(a0: ?*anyopaque, a1: *Io.File.MemoryMap) error{ AccessDenied, Canceled, InputOutput, IsDir, LockViolation, NotOpenForReading, SystemResources, Unexpected, Unseekable, WouldBlock }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileMemoryMapRead(self.base.userdata, a1);
        }

        fn fwd_fileMemoryMapWrite(a0: ?*anyopaque, a1: *Io.File.MemoryMap) error{ AccessDenied, BrokenPipe, Canceled, DeviceBusy, DiskQuota, FileBusy, FileTooBig, InputOutput, LockViolation, NoDevice, NoSpaceLeft, NotOpenForWriting, PermissionDenied, SystemResources, Unexpected, Unseekable, WouldBlock }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.fileMemoryMapWrite(self.base.userdata, a1);
        }

        fn fwd_processExecutableOpen(a0: ?*anyopaque, a1: Io.Dir.OpenFileOptions) error{ AccessDenied, AntivirusInterference, BadPathName, Canceled, DeviceBusy, FileBusy, FileLocksUnsupported, FileNotFound, FileSystem, FileTooBig, InputOutput, IsDir, NameTooLong, NetworkNotFound, NoDevice, NoSpaceLeft, NotDir, NotLink, OperationUnsupported, PathAlreadyExists, PermissionDenied, PipeBusy, ProcessFdQuotaExceeded, ProcessNotFound, ReadOnlyFileSystem, SymLinkLoop, SystemFdQuotaExceeded, SystemResources, Unexpected, UnrecognizedVolume, WouldBlock }!Io.File {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.processExecutableOpen(self.base.userdata, a1);
        }

        fn fwd_processExecutablePath(a0: ?*anyopaque, a1: []u8) error{ AccessDenied, AntivirusInterference, BadPathName, Canceled, DeviceBusy, FileNotFound, FileSystem, FileTooBig, InputOutput, IsDir, NameTooLong, NetworkNotFound, NoDevice, NoSpaceLeft, NotDir, NotLink, OperationUnsupported, PathAlreadyExists, PermissionDenied, PipeBusy, ProcessFdQuotaExceeded, ProcessNotFound, SymLinkLoop, SystemFdQuotaExceeded, SystemResources, Unexpected, UnrecognizedVolume }!usize {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.processExecutablePath(self.base.userdata, a1);
        }

        fn fwd_lockStderr(a0: ?*anyopaque, a1: ?Io.Terminal.Mode) error{Canceled}!Io.LockedStderr {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.lockStderr(self.base.userdata, a1);
        }

        fn fwd_tryLockStderr(a0: ?*anyopaque, a1: ?Io.Terminal.Mode) error{Canceled}!?Io.LockedStderr {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.tryLockStderr(self.base.userdata, a1);
        }

        fn fwd_unlockStderr(a0: ?*anyopaque) void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.unlockStderr(self.base.userdata);
        }

        fn fwd_processCurrentPath(a0: ?*anyopaque, a1: []u8) error{ Canceled, CurrentDirUnlinked, NameTooLong, PathExceedsLimit, Unexpected }!usize {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.processCurrentPath(self.base.userdata, a1);
        }

        fn fwd_processSetCurrentDir(a0: ?*anyopaque, a1: Io.Dir) error{ AccessDenied, BadPathName, Canceled, FileNotFound, FileSystem, NameTooLong, NoDevice, NotDir, OperationUnsupported, Unexpected, UnrecognizedVolume }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.processSetCurrentDir(self.base.userdata, a1);
        }

        fn fwd_processSetCurrentPath(a0: ?*anyopaque, a1: []const u8) error{ AccessDenied, BadPathName, Canceled, FileNotFound, FileSystem, InvalidWtf8, NameTooLong, NoDevice, NotDir, OperationUnsupported, SymLinkLoop, SystemResources, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.processSetCurrentPath(self.base.userdata, a1);
        }

        fn fwd_processReplace(a0: ?*anyopaque, a1: process.ReplaceOptions) error{ AccessDenied, BadPathName, Canceled, FileBusy, FileNotFound, FileSystem, InvalidExe, IsDir, NameTooLong, NotDir, OperationUnsupported, OutOfMemory, PermissionDenied, ProcessFdQuotaExceeded, SystemFdQuotaExceeded, SystemResources, Unexpected } {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.processReplace(self.base.userdata, a1);
        }

        fn fwd_processSpawn(a0: ?*anyopaque, a1: process.SpawnOptions) error{ AccessDenied, AntivirusInterference, BadPathName, Canceled, DeviceBusy, FileBusy, FileLocksUnsupported, FileNotFound, FileSystem, FileTooBig, InvalidBatchScriptArg, InvalidExe, InvalidName, InvalidProcessGroupId, InvalidUserId, InvalidWtf8, IsDir, NameTooLong, NetworkNotFound, NoDevice, NoSpaceLeft, NotDir, OperationUnsupported, OutOfMemory, PathAlreadyExists, PermissionDenied, PipeBusy, ProcessAlreadyExec, ProcessFdQuotaExceeded, ReadOnlyFileSystem, ResourceLimitReached, SymLinkLoop, SystemFdQuotaExceeded, SystemResources, Unexpected, UnrecognizedVolume, WouldBlock }!process.Child {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.processSpawn(self.base.userdata, a1);
        }

        fn fwd_childWait(a0: ?*anyopaque, a1: *process.Child) error{ AccessDenied, Canceled, Unexpected }!process.Child.Term {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.childWait(self.base.userdata, a1);
        }

        fn fwd_childKill(a0: ?*anyopaque, a1: *process.Child) void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.childKill(self.base.userdata, a1);
        }

        fn fwd_progressParentFile(a0: ?*anyopaque) error{ EnvironmentVariableMissing, UnrecognizedFormat, UnsupportedOperation }!Io.File {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.progressParentFile(self.base.userdata);
        }

        fn fwd_inheritParentDir(a0: ?*anyopaque, a1: i32) error{ Canceled, Unexpected, UnsupportedOperation }!Io.Dir {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.inheritParentDir(self.base.userdata, a1);
        }

        fn fwd_inheritParentFile(a0: ?*anyopaque, a1: i32, a2: Io.File.Flags) error{ Canceled, Unexpected, UnsupportedOperation }!Io.File {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.inheritParentFile(self.base.userdata, a1, a2);
        }

        fn fwd_now(a0: ?*anyopaque, a1: Io.Clock) Io.Timestamp {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.now(self.base.userdata, a1);
        }

        fn fwd_clockResolution(a0: ?*anyopaque, a1: Io.Clock) error{ ClockUnavailable, Unexpected }!Io.Duration {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.clockResolution(self.base.userdata, a1);
        }

        fn fwd_sleep(a0: ?*anyopaque, a1: Io.Timeout) error{Canceled}!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.sleep(self.base.userdata, a1);
        }

        fn fwd_random(a0: ?*anyopaque, a1: []u8) void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.random(self.base.userdata, a1);
        }

        fn fwd_randomSecure(a0: ?*anyopaque, a1: []u8) error{ Canceled, EntropyUnavailable }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.randomSecure(self.base.userdata, a1);
        }

        fn fwd_netListenIp(a0: ?*anyopaque, a1: *const Io.net.IpAddress, a2: Io.net.IpAddress.ListenOptions) error{ AccessDenied, AddressFamilyUnsupported, AddressInUse, AddressUnavailable, Canceled, NetworkDown, OptionUnsupported, ProcessFdQuotaExceeded, ProtocolUnsupportedByAddressFamily, ProtocolUnsupportedBySystem, SocketModeUnsupported, SystemFdQuotaExceeded, SystemResources, Unexpected }!Io.net.Socket {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.netListenIp(self.base.userdata, a1, a2);
        }

        fn fwd_netAccept(a0: ?*anyopaque, a1: i32, a2: void) error{ BlockedByFirewall, Canceled, ConnectionAborted, NetworkDown, ProcessFdQuotaExceeded, ProtocolFailure, SocketNotListening, SystemFdQuotaExceeded, SystemResources, Unexpected, WouldBlock }!Io.net.Socket {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.netAccept(self.base.userdata, a1, a2);
        }

        fn fwd_netBindIp(a0: ?*anyopaque, a1: *const Io.net.IpAddress, a2: Io.net.IpAddress.BindOptions) error{ AccessDenied, AddressFamilyUnsupported, AddressInUse, AddressUnavailable, Canceled, NetworkDown, OptionUnsupported, ProcessFdQuotaExceeded, ProtocolUnsupportedByAddressFamily, ProtocolUnsupportedBySystem, SocketModeUnsupported, SystemFdQuotaExceeded, SystemResources, Unexpected }!Io.net.Socket {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.netBindIp(self.base.userdata, a1, a2);
        }

        fn fwd_netListenUnix(a0: ?*anyopaque, a1: *const Io.net.UnixAddress, a2: Io.net.UnixAddress.ListenOptions) error{ AccessDenied, AddressFamilyUnsupported, AddressInUse, AddressUnavailable, Canceled, FileNotFound, NetworkDown, NotDir, PermissionDenied, ProcessFdQuotaExceeded, ReadOnlyFileSystem, SymLinkLoop, SystemFdQuotaExceeded, SystemResources, Unexpected }!i32 {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.netListenUnix(self.base.userdata, a1, a2);
        }

        fn fwd_netConnectUnix(a0: ?*anyopaque, a1: *const Io.net.UnixAddress) error{ AccessDenied, AddressFamilyUnsupported, Canceled, ConnectionRefused, FileNotFound, NetworkDown, NotDir, PermissionDenied, ProcessFdQuotaExceeded, ProtocolUnsupportedBySystem, ReadOnlyFileSystem, SocketModeUnsupported, SymLinkLoop, SystemFdQuotaExceeded, SystemResources, Unexpected, WouldBlock }!i32 {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.netConnectUnix(self.base.userdata, a1);
        }

        fn fwd_netSocketCreatePair(a0: ?*anyopaque, a1: Io.net.Socket.CreatePairOptions) error{ AccessDenied, AddressFamilyUnsupported, Canceled, OperationUnsupported, ProcessFdQuotaExceeded, ProtocolUnsupportedByAddressFamily, ProtocolUnsupportedBySystem, SocketModeUnsupported, SystemFdQuotaExceeded, SystemResources, Unexpected }![2]Io.net.Socket {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.netSocketCreatePair(self.base.userdata, a1);
        }

        fn fwd_netWriteFile(a0: ?*anyopaque, a1: i32, a2: []const u8, a3: *Io.File.Reader, a4: Io.Limit) error{ AddressFamilyUnsupported, Canceled, ConnectionRefused, ConnectionResetByPeer, ConnectionTimedOut, EndOfStream, FastOpenAlreadyInProgress, HostUnreachable, NetworkDown, NetworkUnreachable, ReadFailed, SocketNotBound, SocketUnconnected, SystemResources, Unexpected, Unimplemented }!usize {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.netWriteFile(self.base.userdata, a1, a2, a3, a4);
        }

        fn fwd_netClose(a0: ?*anyopaque, a1: []const Io.net.Socket) void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.netClose(self.base.userdata, a1);
        }

        fn fwd_netShutdown(a0: ?*anyopaque, a1: i32, a2: Io.net.ShutdownHow) error{ Canceled, ConnectionAborted, ConnectionResetByPeer, NetworkDown, SocketUnconnected, SystemResources, Unexpected }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.netShutdown(self.base.userdata, a1, a2);
        }

        fn fwd_netInterfaceNameResolve(a0: ?*anyopaque, a1: *const Io.net.Interface.Name) error{ AccessDenied, Canceled, InterfaceNotFound, SystemResources, Unexpected }!Io.net.Interface {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.netInterfaceNameResolve(self.base.userdata, a1);
        }

        fn fwd_netInterfaceName(a0: ?*anyopaque, a1: Io.net.Interface) error{ Canceled, InterfaceNotFound, NameTooLong, Unexpected }!Io.net.Interface.Name {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.netInterfaceName(self.base.userdata, a1);
        }

        fn fwd_netLookup(a0: ?*anyopaque, a1: Io.net.HostName, a2: *Io.Queue(Io.net.HostName.LookupResult), a3: Io.net.HostName.LookupOptions) error{ AccessDenied, AddressFamilyUnsupported, AddressInUse, AddressUnavailable, Canceled, DetectingNetworkConfigurationFailed, InvalidDnsAAAARecord, InvalidDnsARecord, InvalidDnsCnameRecord, NameServerFailure, NetworkDown, NoAddressReturned, OptionUnsupported, ProcessFdQuotaExceeded, ProtocolUnsupportedByAddressFamily, ProtocolUnsupportedBySystem, ResolvConfParseFailed, SocketModeUnsupported, SystemFdQuotaExceeded, SystemResources, Unexpected, UnknownHostName }!void {
            const self: *T = @ptrCast(@alignCast(a0));
            return self.base.vtable.netLookup(self.base.userdata, a1, a2, a3);
        }

        fn entry_netConnectIp(
            a0: ?*anyopaque,
            a1: *const Io.net.IpAddress,
            a2: Io.net.IpAddress.ConnectOptions,
        ) Io.net.IpAddress.ConnectError!Io.net.Socket {
            const self: *T = @ptrCast(@alignCast(a0));
            return T.netConnectIp(self, a1, a2);
        }

        pub const vtable: std.Io.VTable = .{
            .crashHandler = fwd_crashHandler,
            .async = fwd_async,
            .concurrent = fwd_concurrent,
            .await = fwd_await,
            .cancel = fwd_cancel,
            .groupAsync = fwd_groupAsync,
            .groupConcurrent = fwd_groupConcurrent,
            .groupAwait = fwd_groupAwait,
            .groupCancel = fwd_groupCancel,
            .recancel = fwd_recancel,
            .swapCancelProtection = fwd_swapCancelProtection,
            .checkCancel = fwd_checkCancel,
            .futexWait = fwd_futexWait,
            .futexWaitUncancelable = fwd_futexWaitUncancelable,
            .futexWake = fwd_futexWake,
            .operate = fwd_operate,
            .batchAwaitAsync = fwd_batchAwaitAsync,
            .batchAwaitConcurrent = fwd_batchAwaitConcurrent,
            .batchCancel = fwd_batchCancel,
            .dirCreateDir = fwd_dirCreateDir,
            .dirCreateDirPath = fwd_dirCreateDirPath,
            .dirCreateDirPathOpen = fwd_dirCreateDirPathOpen,
            .dirOpenDir = fwd_dirOpenDir,
            .dirStat = fwd_dirStat,
            .dirStatFile = fwd_dirStatFile,
            .dirAccess = fwd_dirAccess,
            .dirCreateFile = fwd_dirCreateFile,
            .dirCreateFileAtomic = fwd_dirCreateFileAtomic,
            .dirOpenFile = fwd_dirOpenFile,
            .dirClose = fwd_dirClose,
            .dirRead = fwd_dirRead,
            .dirRealPath = fwd_dirRealPath,
            .dirRealPathFile = fwd_dirRealPathFile,
            .dirDeleteFile = fwd_dirDeleteFile,
            .dirDeleteDir = fwd_dirDeleteDir,
            .dirRename = fwd_dirRename,
            .dirRenamePreserve = fwd_dirRenamePreserve,
            .dirSymLink = fwd_dirSymLink,
            .dirReadLink = fwd_dirReadLink,
            .dirSetOwner = fwd_dirSetOwner,
            .dirSetFileOwner = fwd_dirSetFileOwner,
            .dirSetPermissions = fwd_dirSetPermissions,
            .dirSetFilePermissions = fwd_dirSetFilePermissions,
            .dirSetTimestamps = fwd_dirSetTimestamps,
            .dirHardLink = fwd_dirHardLink,
            .fileStat = fwd_fileStat,
            .fileLength = fwd_fileLength,
            .fileClose = fwd_fileClose,
            .fileWritePositional = fwd_fileWritePositional,
            .fileWriteFileStreaming = fwd_fileWriteFileStreaming,
            .fileWriteFilePositional = fwd_fileWriteFilePositional,
            .fileReadPositional = fwd_fileReadPositional,
            .fileSeekBy = fwd_fileSeekBy,
            .fileSeekTo = fwd_fileSeekTo,
            .fileSync = fwd_fileSync,
            .fileIsTty = fwd_fileIsTty,
            .fileEnableAnsiEscapeCodes = fwd_fileEnableAnsiEscapeCodes,
            .fileSupportsAnsiEscapeCodes = fwd_fileSupportsAnsiEscapeCodes,
            .fileSetLength = fwd_fileSetLength,
            .fileSetOwner = fwd_fileSetOwner,
            .fileSetPermissions = fwd_fileSetPermissions,
            .fileSetTimestamps = fwd_fileSetTimestamps,
            .fileLock = fwd_fileLock,
            .fileTryLock = fwd_fileTryLock,
            .fileUnlock = fwd_fileUnlock,
            .fileDowngradeLock = fwd_fileDowngradeLock,
            .fileRealPath = fwd_fileRealPath,
            .fileHardLink = fwd_fileHardLink,
            .fileMemoryMapCreate = fwd_fileMemoryMapCreate,
            .fileMemoryMapDestroy = fwd_fileMemoryMapDestroy,
            .fileMemoryMapSetLength = fwd_fileMemoryMapSetLength,
            .fileMemoryMapRead = fwd_fileMemoryMapRead,
            .fileMemoryMapWrite = fwd_fileMemoryMapWrite,
            .processExecutableOpen = fwd_processExecutableOpen,
            .processExecutablePath = fwd_processExecutablePath,
            .lockStderr = fwd_lockStderr,
            .tryLockStderr = fwd_tryLockStderr,
            .unlockStderr = fwd_unlockStderr,
            .processCurrentPath = fwd_processCurrentPath,
            .processSetCurrentDir = fwd_processSetCurrentDir,
            .processSetCurrentPath = fwd_processSetCurrentPath,
            .processReplace = fwd_processReplace,
            .processSpawn = fwd_processSpawn,
            .childWait = fwd_childWait,
            .childKill = fwd_childKill,
            .progressParentFile = fwd_progressParentFile,
            .inheritParentDir = fwd_inheritParentDir,
            .inheritParentFile = fwd_inheritParentFile,
            .now = fwd_now,
            .clockResolution = fwd_clockResolution,
            .sleep = fwd_sleep,
            .random = fwd_random,
            .randomSecure = fwd_randomSecure,
            .netListenIp = fwd_netListenIp,
            .netAccept = fwd_netAccept,
            .netBindIp = fwd_netBindIp,
            .netConnectIp = entry_netConnectIp,
            .netListenUnix = fwd_netListenUnix,
            .netConnectUnix = fwd_netConnectUnix,
            .netSocketCreatePair = fwd_netSocketCreatePair,
            .netWriteFile = fwd_netWriteFile,
            .netClose = fwd_netClose,
            .netShutdown = fwd_netShutdown,
            .netInterfaceNameResolve = fwd_netInterfaceNameResolve,
            .netInterfaceName = fwd_netInterfaceName,
            .netLookup = fwd_netLookup,
        };
    };
}
