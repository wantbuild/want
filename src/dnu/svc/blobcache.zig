const std = @import("std");
const dev = @import("dev");
const svc = @import("root.zig");

pub const CID = [32]u8;

pub const Op = enum {
    GET,
    POST,
};

// Req is the request union
const Req = extern union {
    pub const Get = struct {
        cid: [32]u8,
    };
    pub const Post = struct {
        buf: svc.Cap.Token,
    };
    get: Get,
    post: Post,
};

const Resp = extern union {
    pub const Get = extern struct {
        offset: u64,
        len: u32,
        dek: [16]u8,
    };
    get: Get,
};

const proto = svc.AskProtocol(Req, Resp);

pub const Service = struct {
    userdata: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        pub const Post = fn (data: []const u8) anyerror!CID;
        pub const Get = fn (cid: CID, dst: []u8) anyerror!usize;

        post: *const Post,
        get: *const Get,
    };
};

/// Client implements Service
pub const Client = struct {
    asker: proto.Client,
};

pub const Server = struct {
    handler: Service,
    asker: proto.Server,

    pub fn init(h: Service, pipe: dev.Pipe) Server {
        return .{
            .handler = h,
            .asker = proto.Server.init(pipe),
        };
    }

    pub fn serveOne(self: *Server, io: std.Io) !void {
        return self.asker.serveOne(
            io,
            self,
            callback,
        );
    }

    fn callback(self: *anyopaque) !void {}
};
