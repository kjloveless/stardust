//! Browser-side state for one document. Nothing here starts a transport
//! or calls JavaScriptCore. The loader asks for one action per worker reply.
const std = @import("std");
const html = @import("../html/document.zig");
const nav = @import("../net/navigation.zig");
const wire = @import("wire.zig");
const Policy = @import("policy.zig").Policy;
const Allocator = std.mem.Allocator;
const NodeId = html.NodeId;
const Session = @This();

const Phase = enum { disabled, blocking, deferred, ready_pending, resources, loaded, failed };
const Action = union(enum) { external: NodeId, inline_script: NodeId, interactive, document_ready };

const Fetch = struct {
    const Response = struct { status: c_uint = 0, body: []const u8 = &.{} };

    id: u32,
    url: ?[]const u8 = null,
    request: ?nav.Request = null,
    response: ?Response = null,

    pub fn deinit(self: Fetch, allocator: Allocator) void {
        if (self.url) |url| allocator.free(url);
        if (self.response) |response| allocator.free(response.body);
    }
};

phase: Phase = .disabled,
policy: ?Policy = null,
node_count: usize = 0,
next_script: usize = 0,
timer: ?u64 = null,
job: ?u64 = null,
fetches: std.ArrayList(Fetch) = .empty,
handlers: []NodeId = &.{},
clicks: std.ArrayList(NodeId) = .empty,
diagnostic: ?[]u8 = null,

/// Start only when policy and the worker frame both permit it. The caller
/// frees the frame after sending it. Failure leaves resource rules intact.
pub fn prepare(self: *Session, allocator: Allocator, url: []const u8, source: []const u8) ?[]u8 {
    const policy = self.policy orelse return null;
    if (!policy.scripts) return null;
    const frame = wire.encodePage(allocator, url, source) catch return null;
    self.phase = .blocking;
    return frame;
}

pub fn active(self: *const Session) bool {
    return self.phase != .disabled and self.phase != .failed;
}

pub fn ready(self: *const Session) bool {
    return switch (self.phase) {
        .resources, .loaded => true,
        else => false,
    };
}

pub fn handlesClick(self: *const Session, id: NodeId) bool {
    return self.ready() and std.mem.indexOfScalar(NodeId, self.handlers, id) != null;
}

/// Run blocking scripts first, then deferred external scripts in source
/// order. Inline scripts ignore defer. Wait for DOMContentLoaded to return
/// before accepting events or starting the resource phase.
pub fn next(self: *Session, doc: *const html.Document) ?Action {
    switch (self.phase) {
        .blocking, .deferred => {},
        .ready_pending => {
            self.phase = .resources;
            return null;
        },
        else => return null,
    }
    const policy = &self.policy.?;
    while (self.next_script < doc.scripts.items.len) {
        const id = doc.scripts.items[self.next_script];
        self.next_script += 1;
        const script = doc.get(id);
        const deferred = script.has_script_src and script.getAttribute("defer") != null;
        if (deferred != (self.phase == .deferred)) continue;
        if (script.has_script_src) {
            if (policy.external_scripts and script.src.len != 0) return .{ .external = id };
        } else if (policy.allowsInline(script.script_nonce) and script.text.len != 0 and
            std.mem.indexOfScalar(u8, script.text, 0) == null)
        {
            return .{ .inline_script = id };
        }
    }
    if (self.phase == .blocking) {
        self.phase = .deferred;
        self.next_script = 0;
        return .interactive;
    }
    self.phase = .ready_pending;
    return .document_ready;
}

pub fn finishResources(self: *Session) bool {
    if (self.phase != .resources) return false;
    self.phase = .loaded;
    return true;
}

pub fn fail(self: *Session, allocator: Allocator, problem: []const u8) void {
    // A worker failure ends all queued work. The document keeps its policy.
    const message = allocator.dupe(u8, problem) catch null;
    self.deinit(allocator);
    self.* = .{ .phase = .failed, .policy = self.policy, .diagnostic = message };
}

pub fn deinit(self: *Session, allocator: Allocator) void {
    for (self.fetches.items) |fetch| fetch.deinit(allocator);
    self.fetches.deinit(allocator);
    allocator.free(self.handlers);
    self.clicks.deinit(allocator);
    if (self.diagnostic) |message| allocator.free(message);
}

test "script order and load events wait for worker replies" {
    const parser = @import("../html/parser.zig");
    const allocator = std.testing.allocator;
    const source =
        \\<script defer src="/last.js"></script>
        \\<script nonce="wrong">blocked()</script>
        \\<script defer nonce="allowed">first()</script>
        \\<script src="/second.js"></script>
    ;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const doc = try parser.parse(arena.allocator(), source, true);
    const ids = doc.scripts.items;
    try std.testing.expectEqual(4, ids.len);

    var session: Session = .{ .policy = try Policy.parse("script-src 'self' 'nonce-allowed'") };
    defer session.deinit(allocator);
    const frame = session.prepare(allocator, "https://localhost/", source) orelse return error.NoFrame;
    defer allocator.free(frame);
    try std.testing.expectEqual(ids[2], session.next(&doc).?.inline_script);
    try std.testing.expectEqual(ids[3], session.next(&doc).?.external);
    try std.testing.expect(session.next(&doc).? == .interactive);
    try std.testing.expectEqual(ids[0], session.next(&doc).?.external);
    try std.testing.expect(session.next(&doc).? == .document_ready);
    try std.testing.expect(!session.ready() and !session.finishResources());
    try std.testing.expect(session.next(&doc) == null and session.ready());
    try std.testing.expect(session.finishResources());
    try std.testing.expect(!session.finishResources() and session.next(&doc) == null);
}

test "a failed worker releases queued work and preserves the document policy" {
    const allocator = std.testing.allocator;
    var session: Session = .{};
    defer session.deinit(allocator);
    const url = "https://localhost/";
    try std.testing.expect(session.prepare(allocator, url, "") == null);
    session.policy = try Policy.parse("default-src 'none'; script-src 'self'");
    try std.testing.expect(session.prepare(allocator, url, "a\x00b") == null);
    try std.testing.expect(!session.active());

    session.phase = .loaded;
    session.job = 12;
    session.timer = 13;
    session.handlers = try allocator.dupe(NodeId, &.{4});
    try session.clicks.append(allocator, 4);
    try session.fetches.append(allocator, .{ .id = 5 });
    session.fetches.items[0].url = try allocator.dupe(u8, url);
    session.fail(allocator, "timeout");
    try std.testing.expect(!session.active() and !session.handlesClick(4));
    try std.testing.expect(session.job == null and session.timer == null);
    try std.testing.expect(session.fetches.items.len == 0 and session.clicks.items.len == 0);
    try std.testing.expect(!session.policy.?.connect and !session.policy.?.images);
    try std.testing.expectEqualStrings("timeout", session.diagnostic.?);
}
