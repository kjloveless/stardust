//! One document and JavaScriptCore context in the isolated worker.
//! The browser authorizes and sends each script as a separate task.
const std = @import("std");
const parser = @import("../html/parser.zig");
const html = @import("../html/document.zig");
const jsc = @import("jsc.zig");
const wire = @import("wire.zig");

const Worker = @This();
const allocator = std.heap.c_allocator;

arena: std.heap.ArenaAllocator,
doc: html.Document,
runtime: jsc.Runtime,

pub fn create(page: wire.PageLoad) !*Worker {
    const self = try allocator.create(Worker);
    errdefer allocator.destroy(self);
    self.arena = .init(allocator);
    errdefer self.arena.deinit();
    const storage = self.arena.allocator();
    self.doc = try parser.parse(storage, page.html, true);
    self.runtime = try jsc.Runtime.create(allocator, &self.doc, page.url);
    return self;
}

pub fn destroy(self: *Worker) void {
    self.runtime.deinit();
    self.arena.deinit();
    allocator.destroy(self);
}

pub fn run(self: *Worker, command: wire.Command, node: html.NodeId, payload: []const u8, output: []u8) !usize {
    defer self.runtime.clearImages();
    defer self.runtime.clearTaskRequests();

    if (command != .load_page) {
        const source = try self.prepareTask(command, payload);
        try self.dispatch(command, node, source);
    }
    return self.snapshot(output);
}

fn prepareTask(self: *Worker, command: wire.Command, payload: []const u8) ![]const u8 {
    const task = try wire.decodeTask(allocator, payload);
    defer allocator.free(task.cookies);
    switch (command) {
        .evaluate_script => if (!std.unicode.utf8ValidateSlice(task.source) or
            std.mem.indexOfScalar(u8, task.source, 0) != null) return error.InvalidMessage,
        .fetch_result => {},
        else => if (task.source.len != 0) return error.InvalidMessage,
    }
    try self.runtime.prepareTask(task.url, task.cookies);
    return task.source;
}

fn dispatch(self: *Worker, command: wire.Command, node: html.NodeId, source: []const u8) !void {
    switch (command) {
        .evaluate_inline, .evaluate_script => {
            if (node >= self.doc.nodes.items.len) return error.InvalidMessage;
            const script = self.doc.get(node);
            if (script.tag != .script or script.has_script_src != (command == .evaluate_script)) return error.InvalidMessage;
            if (script.has_script_src) {
                if (script.src.len == 0) return error.InvalidMessage;
                self.runtime.evaluateScript(node, source);
            } else {
                if (script.script_nonce.len == 0 or script.text.len == 0) return error.InvalidMessage;
                self.runtime.evaluateScript(node, script.text);
            }
        },
        .document_interactive, .document_ready, .window_load => {
            if (node != 0) return error.InvalidMessage;
            self.runtime.documentReady(command);
        },
        .timer_tick => {
            if (node != 0) return error.InvalidMessage;
            self.runtime.runTimer();
        },
        .fetch_result => {
            if (node == 0) return error.InvalidMessage;
            self.runtime.completeFetch(node, try wire.decodeFetchResult(source));
        },
        .click => {
            if (!self.runtime.handlesClick(node)) return error.InvalidMessage;
            self.runtime.click(node);
        },
        .load_page => unreachable,
    }
}

fn snapshot(self: *const Worker, output: []u8) !usize {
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
