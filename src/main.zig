const builtin = @import("builtin");

extern fn platform_run() c_int;

// Import the Zig callbacks exported to the native event loop.
comptime {
    _ = @import("browser/api.zig");
    _ = @import("smoke/browser.zig");
    _ = @import("smoke/scripts.zig");
    if (builtin.os.tag == .windows) _ = @import("platform/windows/app.zig");
}

pub fn main() u8 {
    return @intCast(platform_run());
}
