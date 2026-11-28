const std = @import("std");
const svc = @import("root.zig");

pub const CID = [32]u8;

pub const Req = extern union {
    pub const Get = struct {
        cid: [32]u8,
    };
    pub const Post = struct {
        buf: svc.Cap.Token,
    };
    get: Get,
    post: Post,
};

pub const Resp = extern union {
    pub const Get = extern struct {
        offset: u64,
        len: u32,
        dek: [16]u8,
    };
    get: Get,
};

pub const Service = struct {
    userdata: ?*anyopaque,
    vtable: *const VTable,
    pub const VTable = struct {};
};

pub const Client = struct {};

pub const Server = struct {};
