const sys = @import("sys");
const myc = @import("mycelium");

/// Port is a port representing a system resource
pub const Port = union(enum) {
    in_stream: myc.Port(myc.Size, myc.String),
    out_stream: myc.Port(myc.String, myc.Unit),

    pub fn init(token: u256, r: sys.Capability) !Port {
        switch (r) {
            .bytes_in => .{ .in_stream = .{ .token = token } },
            else => return error.CannotMakePort,
        }
    }
};
