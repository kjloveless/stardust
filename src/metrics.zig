const std = @import("std");

pub fn ticks() i64 {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds();
}

pub const Metrics = struct {
    start: i64 = 0,
    document_ms: i64 = 0,
    styled_ms: ?i64 = null,
    paint_ms: ?i64 = null,
    layout_ms: i64 = 0,
    layouts: usize = 0,
    requests: usize = 0,
    hits: usize = 0,
    validated: usize = 0,
    merged: usize = 0,
    bytes: usize = 0,
    peak: usize = 0,

    pub fn report(m: Metrics) void {
        std.debug.print("document={d}ms styled={?d}ms first_paint={?d}ms elapsed={d}ms layout={d}ms layouts={d} requests={d} peak={d} cache_hits={d} revalidated={d} merged={d} received={d}B\n", .{
            m.document_ms, m.styled_ms, m.paint_ms, ticks() - m.start, m.layout_ms, m.layouts, m.requests, m.peak, m.hits, m.validated, m.merged, m.bytes,
        });
    }
};
