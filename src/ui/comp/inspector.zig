const std = @import("std");
const framectx = @import("../framectx.zig");
const filetree = @import("filetree.zig");
const os = std.os;

const StatInfo = struct {
    stx: os.linux.Statx,
};

pub const State = struct {
    content: ?[]const u8,
    file_path: ?[:0]const u8,
    wd_path: []const u8,
    mode: ?u32,
    is_dir: bool,
    stat_info: ?StatInfo,

    pub fn init() State {
        return .{
            .content = null,
            .file_path = null,
            .wd_path = &.{},
            .mode = null,
            .is_dir = false,
            .stat_info = null,
        };
    }

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        if (self.content) |buf| allocator.free(buf);
        if (self.file_path) |p| allocator.free(p);
    }

    pub fn changePath(self: *State, allocator: std.mem.Allocator, io: std.Io, wd_path: []const u8, rel_path: ?[]const u8, info: ?filetree.SelectionInfo) void {
        _ = io;
        self.wd_path = wd_path;
        self.mode = if (info) |i| i.mode else null;
        self.is_dir = if (info) |i| i.is_dir else false;
        self.stat_info = null;

        const p = rel_path orelse {
            if (self.file_path) |fp| {
                allocator.free(fp);
                self.file_path = null;
            }
            return;
        };

        if (self.file_path) |prev| {
            if (std.mem.eql(u8, prev, p)) {
                readStat(self, allocator, p);
                return;
            }
            allocator.free(prev);
            self.file_path = null;
        }

        if (self.content) |buf| {
            allocator.free(buf);
            self.content = null;
        }

        if (self.is_dir) {
            readStat(self, allocator, p);
            self.file_path = allocator.dupeSentinel(u8, p, 0) catch null;
            return;
        }

        const rel = allocator.dupeSentinel(u8, p, 0) catch return;
        readFile(self, allocator, rel);
    }

    pub fn update(_: *State, _: std.mem.Allocator) void {
    }

    pub fn draw(self: *const State, ctx: framectx.FrameCtx) void {
        const line_h = ctx.lineHeight();
        var content_y: f32 = 0;

        if (self.file_path) |path| {
            const card_x: f32 = 8;
            const card_w = @max(ctx.size().x - 16, 120);
            const card_bg: framectx.U32 = 0xFF2B2B2B;
            const header_bg: framectx.U32 = 0xFF3A3A3A;
            const pad_x: f32 = 10;
            const pad_y: f32 = 8;

            const stat_lines: usize = if (self.stat_info != null) 8 else 1;
            const card_h = line_h * @as(f32, @floatFromInt(stat_lines + 1)) + 22;
            const header_h = line_h + 12;

            ctx.rectFilled(card_x, 0, card_w, card_h, card_bg);
            ctx.rectFilled(card_x, 0, card_w, header_h, header_bg);

            var file_buf: [512]u8 = undefined;
            const file_line = std.fmt.bufPrint(&file_buf, "File: {s}", .{path}) catch "File:";
            ctx.textEx(card_x + pad_x, pad_y, file_line);

            if (self.stat_info) |si| {
                drawStatLines(ctx, card_x + pad_x, header_h + 4, line_h, si.stx, self.mode orelse 0);
            }

            content_y = card_h + 10;
        }

        var mode_buf: [64]u8 = undefined;
        if (self.is_dir) {
            return;
        }
        if (self.content) |buf| {
            if (self.mode) |mode| {
                const txt = std.fmt.bufPrint(&mode_buf, "file mode={o}", .{mode}) catch "file";
                ctx.text(0, content_y, txt);
                ctx.textEx(0, content_y + line_h, buf);
            } else {
                ctx.textEx(0, content_y, buf);
            }
        } else if (self.file_path != null) {
            if (self.mode) |mode| {
                const txt = std.fmt.bufPrint(&mode_buf, "file mode={o} (binary or unreadable)", .{mode}) catch "(binary or unreadable)";
                ctx.text(0, content_y, txt);
            } else {
                ctx.text(0, content_y, "(binary or unreadable)");
            }
        } else {
            ctx.text(0, content_y, "inspector");
        }
    }

    pub fn cursorUp(_: *State) void {}
    pub fn cursorDown(_: *State) void {}
    pub fn cursorLeft(_: *State) void {}
    pub fn cursorRight(_: *State) void {}
    pub fn cursorToggle(_: *State) void {}
};

fn isPrintable(data: []const u8) bool {
    for (data) |byte| {
        if (byte > 0x7E) return false;
        if (byte < 0x20 and byte != '\n' and byte != '\r' and byte != '\t') {
            return false;
        }
    }
    return true;
}

fn readFile(self: *State, allocator: std.mem.Allocator, rel_path: [:0]const u8) void {
    if (self.file_path) |old| allocator.free(old);

    if (self.wd_path.len == 0) {
        allocator.free(rel_path);
        self.file_path = null;
        return;
    }
    const abs_path = std.fs.path.joinZ(allocator, &.{ self.wd_path, rel_path }) catch {
        allocator.free(rel_path);
        self.file_path = null;
        return;
    };
    defer allocator.free(abs_path);

    readStatFromAbsPath(self, abs_path);

    const fd_raw = os.linux.open(abs_path.ptr, .{ .ACCMODE = .RDONLY }, 0);
    if (@as(isize, @bitCast(fd_raw)) < 0) {
        allocator.free(rel_path);
        self.file_path = null;
        return;
    }
    defer _ = os.linux.close(@intCast(fd_raw));

    const content = allocator.alloc(u8, 1 << 20) catch {
        allocator.free(rel_path);
        self.file_path = null;
        return;
    };

    const n = os.linux.read(@intCast(fd_raw), content.ptr, content.len);
    if (@as(isize, @bitCast(n)) < 0) {
        allocator.free(content);
        allocator.free(rel_path);
        self.file_path = null;
        return;
    }

    if (n >= 1 << 20) {
        allocator.free(content);
        allocator.free(rel_path);
        self.file_path = null;
        return;
    }

    const actual = content[0..n];

    if (!isPrintable(actual)) {
        allocator.free(content);
        self.file_path = rel_path;
        return;
    }

    const buf = allocator.alloc(u8, n) catch {
        allocator.free(content);
        self.file_path = rel_path;
        return;
    };
    std.mem.copyForwards(u8, buf, actual);
    allocator.free(content);

    if (self.content) |old_buf| allocator.free(old_buf);
    self.content = buf;
    self.file_path = rel_path;
}

fn readStat(self: *State, allocator: std.mem.Allocator, rel_path: []const u8) void {
    if (self.wd_path.len == 0) return;
    const abs_path = std.fs.path.joinZ(allocator, &.{ self.wd_path, rel_path }) catch return;
    defer allocator.free(abs_path);
    readStatFromAbsPath(self, abs_path);
}

fn readStatFromAbsPath(self: *State, abs_path: [:0]const u8) void {
    var stx: os.linux.Statx = undefined;
    const mask: os.linux.STATX = .{
        .TYPE = true,
        .MODE = true,
        .NLINK = true,
        .UID = true,
        .GID = true,
        .ATIME = true,
        .MTIME = true,
        .CTIME = true,
        .BTIME = true,
        .INO = true,
        .SIZE = true,
        .BLOCKS = true,
    };
    const rc = os.linux.statx(std.posix.AT.FDCWD, abs_path.ptr, 0, mask, &stx);
    if (@as(isize, @bitCast(rc)) < 0) return;
    self.stat_info = .{ .stx = stx };
}

fn drawStatLines(ctx: framectx.FrameCtx, x: f32, start_y: f32, line_h: f32, stx: os.linux.Statx, mode_fallback: u32) void {
    var y = start_y;

    var perms_buf: [11]u8 = undefined;
    const perms = formatPerms(if (stx.mode != 0) stx.mode else @as(u16, @intCast(mode_fallback & 0xFFFF)), &perms_buf);

    var line1: [160]u8 = undefined;
    const txt1 = std.fmt.bufPrint(&line1, "Size: {d}    Blocks: {d}    IO Block: {d}", .{ stx.size, stx.blocks, stx.blksize }) catch "";
    ctx.textEx(x, y, txt1);
    y += line_h;

    var line2: [160]u8 = undefined;
    const txt2 = std.fmt.bufPrint(&line2, "Device: {d},{d}    Inode: {d}    Links: {d}", .{ stx.dev_major, stx.dev_minor, stx.ino, stx.nlink }) catch "";
    ctx.textEx(x, y, txt2);
    y += line_h;

    var line3: [200]u8 = undefined;
    const txt3 = std.fmt.bufPrint(&line3, "Access: ({o}/{s})    Uid: ({d})    Gid: ({d})", .{ stx.mode, perms, stx.uid, stx.gid }) catch "";
    ctx.textEx(x, y, txt3);
    y += line_h;

    var time_buf: [96]u8 = undefined;
    const atime = formatStatTime(&time_buf, stx.atime);
    var line4: [200]u8 = undefined;
    const txt4 = std.fmt.bufPrint(&line4, "Access: {s}", .{atime}) catch "";
    ctx.textEx(x, y, txt4);
    y += line_h;

    const mtime = formatStatTime(&time_buf, stx.mtime);
    var line5: [200]u8 = undefined;
    const txt5 = std.fmt.bufPrint(&line5, "Modify: {s}", .{mtime}) catch "";
    ctx.textEx(x, y, txt5);
    y += line_h;

    const ctime = formatStatTime(&time_buf, stx.ctime);
    var line6: [200]u8 = undefined;
    const txt6 = std.fmt.bufPrint(&line6, "Change: {s}", .{ctime}) catch "";
    ctx.textEx(x, y, txt6);
    y += line_h;

    const btime = formatStatTime(&time_buf, stx.btime);
    var line7: [200]u8 = undefined;
    const txt7 = std.fmt.bufPrint(&line7, "Birth:  {s}", .{btime}) catch "";
    ctx.textEx(x, y, txt7);
}

fn formatPerms(mode: u16, out: *[11]u8) []const u8 {
    const tmask = mode & 0o170000;
    out[0] = switch (tmask) {
        0o040000 => 'd',
        0o120000 => 'l',
        0o060000 => 'b',
        0o020000 => 'c',
        0o010000 => 'p',
        0o140000 => 's',
        else => '-',
    };

    const bits = [_]u16{ 0o400, 0o200, 0o100, 0o040, 0o020, 0o010, 0o004, 0o002, 0o001 };
    const chars = "rwxrwxrwx";
    for (bits, 0..) |b, i| {
        out[i + 1] = if ((mode & b) != 0) chars[i] else '-';
    }
    out[10] = 0;
    return out[0..10];
}

fn formatStatTime(buf: []u8, ts: os.linux.statx_timestamp) []const u8 {
    if (ts.sec <= 0) return "<unknown>";

    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = @intCast(ts.sec) };
    const epoch_day = epoch_seconds.getEpochDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();

    return std.fmt.bufPrint(
        buf,
        "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}.{d:0>9}",
        .{
            year_day.year,
            month_day.month.numeric(),
            month_day.day_index + 1,
            day_seconds.getHoursIntoDay(),
            day_seconds.getMinutesIntoHour(),
            day_seconds.getSecondsIntoMinute(),
            ts.nsec,
        },
    ) catch "<invalid-time>";
}
