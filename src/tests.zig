//! Host-only engine tests. Add new test roots here to run them without a window or worker.
test {
    _ = @import("browser/cache.zig");
    _ = @import("html/document_tests.zig");
    _ = @import("html/encoding.zig");
    _ = @import("html/forms.zig");
    _ = @import("images/source.zig");
    _ = @import("images/standalone.zig");
    _ = @import("layout/layout_tests.zig");
    _ = @import("net/cookies.zig");
    _ = @import("net/navigation.zig");
    _ = @import("net/site.zig");
    _ = @import("script/policy.zig");
    _ = @import("script/session.zig");
    _ = @import("script/wire.zig");
}
