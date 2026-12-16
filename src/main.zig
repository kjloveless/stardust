const builtin = @import("builtin");

extern fn platform_run() c_int;

comptime {
    _ = @import("browser/api.zig");
    _ = @import("smoke_browser.zig");
    _ = @import("smoke_scripts.zig");
    if (builtin.os.tag == .windows) _ = @import("windows.zig");
}

pub fn main() u8 {
    return @intCast(platform_run());
}
