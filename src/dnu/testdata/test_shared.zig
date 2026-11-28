/// shared is the fixed address the user tests map the shared page at.
pub const shared: usize = 0x1_0000_0000;

/// time_pipe is the fixed address the clock service pipe is mapped at.
pub const time_pipe: usize = 0x1_0000_1000;

/// mem_pipe is the fixed address the DynMem service pipe is mapped at.
pub const mem_pipe: usize = 0x1_0000_4000;

/// cap_pipe is the fixed address the capability service pipe is mapped at.
pub const cap_pipe: usize = 0x1_0000_8000;

/// socket_pipe is the fixed address the socket service pipe is mapped at.
pub const socket_pipe: usize = 0x1_0000_C000;

/// console_pipe is the fixed address the console service pipe is mapped at.
pub const console_pipe: usize = 0x1_0001_0000;
