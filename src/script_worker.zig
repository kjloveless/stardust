//! C entry points shared by the XPC service and the Win32 worker process.
//! The platform owns the buffers. A zero-length reply signals a failed task.
const std = @import("std");
const Worker = @import("script/worker.zig");
const wire = @import("script/wire.zig");

extern fn platform_script_worker_run() c_int;

pub fn main() u8 {
    return @intCast(platform_script_worker_run());
}

export fn script_worker_close(state: *?*Worker) void {
    if (state.*) |worker| worker.destroy();
    state.* = null;
}

export fn script_worker_handle(state: *?*Worker, opcode: u32, node: u32, payload: ?[*]const u8, size: usize, output: [*]u8, capacity: usize) usize {
    const command = std.enums.fromInt(wire.Command, opcode) orelse return 0;
    const limit: usize = if (command == .load_page) wire.max_page_message else wire.max_message;
    if (size > limit or (size != 0 and payload == null)) return 0;
    const content = if (payload) |bytes| bytes[0..size] else "";
    if (command == .load_page) {
        const load = wire.decodePage(content) catch return 0;
        script_worker_close(state);
        state.* = Worker.create(load) catch return 0;
    }
    const worker = state.* orelse return 0;
    return worker.run(command, node, content, output[0..@min(capacity, wire.max_message)]) catch 0;
}
