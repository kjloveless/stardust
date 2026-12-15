const std = @import("std");
const html = @import("document.zig");
const jsc = @import("jsc.zig");
const wire = @import("script_wire.zig");

const allocator = std.heap.c_allocator;

extern fn platform_script_worker_run() c_int;

pub fn main() u8 {
    return @intCast(platform_script_worker_run());
}

const Demo = struct {
    arena: std.heap.ArenaAllocator,
    doc: html.Document,
    runtime: jsc.Runtime,
    remote: bool,

    fn create(source: []const u8, page_url: ?[]const u8) !*Demo {
        const demo = try allocator.create(Demo);
        errdefer allocator.destroy(demo);
        demo.arena = .init(allocator);
        errdefer demo.arena.deinit();
        const storage = demo.arena.allocator();
        demo.doc = try html.Document.parse(storage, source, true);
        demo.remote = page_url != null;
        demo.runtime = try jsc.Runtime.create(allocator, &demo.doc, page_url);
        demo.runtime.cookies.scope = @import("site_permissions.zig").search_cookies;
        if (!demo.remote) {
            for (demo.doc.scripts.items) |id| {
                const script = demo.doc.get(id);
                if (!script.has_script_src) demo.runtime.evaluate(script.text) catch break;
            }
        }
        return demo;
    }

    fn destroy(self: *Demo) void {
        self.runtime.deinit();
        self.arena.deinit();
        allocator.destroy(self);
    }

    fn snapshot(self: *const Demo, output: []u8) !usize {
        var result: wire.Encoder = .{ .bytes = output };
        try result.number(wire.version);
        var handlers: u32 = 0;
        for (1..self.doc.nodes.items.len) |id| {
            if (self.runtime.handlesClick(@intCast(id))) handlers += 1;
        }
        try result.number(handlers);
        for (1..self.doc.nodes.items.len) |id| {
            if (self.runtime.handlesClick(@intCast(id))) try result.number(@intCast(id));
        }
        var changes: u32 = 0;
        for (self.doc.nodes.items) |node| {
            if (node.replacement != null) changes += 1;
        }
        try result.number(changes);
        for (self.doc.nodes.items, 0..) |node, id| {
            if (node.replacement) |text| {
                try result.number(@intCast(id));
                try result.string(text);
            }
        }
        try result.number(@intCast(self.runtime.image_requests.items.len));
        for (self.runtime.image_requests.items) |image| {
            try result.number(image.parent);
            try result.string(image.src);
            try result.string(image.alt);
        }
        const timer_delay = self.runtime.nextTimerDelay();
        try result.number(if (timer_delay) |delay| delay + 1 else 0);
        try result.number(@intCast(self.runtime.cookie_writes.items.len));
        for (self.runtime.cookie_writes.items) |write| {
            try result.string(write.field);
            try result.number(@truncate(write.written_at));
            try result.number(@truncate(write.written_at >> 32));
        }
        if (self.runtime.navigation) |navigation| {
            try result.number(if (navigation.replace) 2 else 1);
            try result.string(navigation.url);
        } else {
            try result.number(0);
        }
        try result.number(@intCast(self.runtime.fetch_requests.items.len));
        for (self.runtime.fetch_requests.items) |request| {
            try result.number(request.id);
            try result.string(request.url);
        }
        try result.string(self.runtime.diagnostic orelse "");
        return result.offset;
    }
};

export fn script_worker_close(state: *?*Demo) void {
    if (state.*) |demo| demo.destroy();
    state.* = null;
}

export fn script_worker_handle(state: *?*Demo, opcode: u32, node: u32, payload: ?[*]const u8, size: usize, output: [*]u8, capacity: usize) usize {
    const command = std.enums.fromInt(wire.Command, opcode) orelse return 0;
    const limit: usize = if (command == .load_page) wire.max_page_message else wire.max_message;
    if (size > limit or (size != 0 and payload == null)) return 0;
    const content = if (payload) |bytes| bytes[0..size] else "";
    switch (command) {
        .load => {
            script_worker_close(state);
            state.* = Demo.create(@embedFile("demo.html"), null) catch return 0;
        },
        .load_page => {
            const load = wire.decodePage(content) catch return 0;
            script_worker_close(state);
            state.* = Demo.create(load.html, load.url) catch return 0;
        },
        else => {},
    }
    const demo = state.* orelse return 0;
    defer demo.runtime.clearImages();
    defer demo.runtime.clearTaskRequests();
    const source = if (demo.remote) switch (command) {
        .evaluate_script, .evaluate_inline, .document_interactive, .document_ready, .window_load, .click, .timer_tick, .fetch_result => task: {
            const task = wire.decodeTask(allocator, content) catch return 0;
            defer allocator.free(task.cookies);
            if (command != .evaluate_script and command != .fetch_result and task.source.len != 0) return 0;
            if (command == .evaluate_script and (!std.unicode.utf8ValidateSlice(task.source) or
                std.mem.indexOfScalar(u8, task.source, 0) != null)) return 0;
            demo.runtime.prepareTask(task.url, task.cookies) catch return 0;
            break :task task.source;
        },
        else => content,
    } else content;
    switch (command) {
        .load, .load_page => {},
        .evaluate_inline => {
            if (!demo.remote or node >= demo.doc.nodes.items.len) return 0;
            const script = demo.doc.get(node);
            if (script.tag != .script or script.has_script_src or script.script_nonce.len == 0 or script.text.len == 0) return 0;
            demo.runtime.evaluateScript(node, script.text);
        },
        .evaluate_script => {
            if (!demo.remote or node >= demo.doc.nodes.items.len) return 0;
            const script = demo.doc.get(node);
            if (script.tag != .script or !script.has_script_src or script.src.len == 0) return 0;
            demo.runtime.evaluateScript(node, source);
        },
        .document_interactive, .document_ready, .window_load => if (demo.remote and node == 0) demo.runtime.documentReady(command) else return 0,
        .timer_tick => if (demo.remote and node == 0) demo.runtime.runTimer() else return 0,
        .fetch_result => {
            if (!demo.remote or node == 0) return 0;
            const result = wire.decodeFetchResult(source) catch return 0;
            demo.runtime.completeFetch(node, result);
        },
        .click => {
            if (!demo.runtime.handlesClick(node)) return 0;
            demo.runtime.click(node);
        },
        .smoke_exception => if (!demo.remote) demo.runtime.evaluate("throw new Error('stardust smoke test')") catch {} else return 0,
        .smoke_timeout => if (!demo.remote) demo.runtime.evaluate("while (true) {}") catch {} else return 0,
    }
    return demo.snapshot(output[0..@min(capacity, wire.max_message)]) catch 0;
}
