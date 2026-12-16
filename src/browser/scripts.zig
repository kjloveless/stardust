const std = @import("std");
const html = @import("../document.zig");
const nav = @import("../navigation.zig");
const script_wire = @import("../script_wire.zig");
const allocator = std.heap.c_allocator;
const Page = @import("../page.zig").Page;
const NodeId = html.NodeId;
const Browser = @import("../browser.zig").Browser;
const loader = @import("loader.zig");

extern fn platform_script_send(u64, u64, u32, u32, [*]const u8, usize) bool;
extern fn platform_script_cancel() void;
extern fn platform_script_schedule(u64, u64, u32) bool;

pub fn cancel() void {
    platform_script_cancel();
}

fn queueScriptFetches(self: *Browser, page: *Page, requests: []const script_wire.FetchRequest) !void {
    if (requests.len > script_wire.max_fetch_jobs - page.script_fetches.items.len) return error.TooManyScriptFetches;
    const base = self.history.current() orelse page.url;
    try page.script_fetches.ensureUnusedCapacity(allocator, requests.len);
    for (requests) |request| {
        for (page.script_fetches.items) |pending| {
            if (pending.id == request.id) return error.DuplicateScriptFetch;
        }
        const url = if (page.policy.?.connect) nav.resolveScriptNavigation(allocator, base, request.url) catch null else null;
        page.script_fetches.appendAssumeCapacity(.{ .id = request.id, .url = url });
    }
}

pub fn pumpFetch(self: *Browser, page: *Page) void {
    if (page.script_failed or self.pending != null or page.script_fetches.items.len == 0) return;
    const fetch = &page.script_fetches.items[0];
    if (fetch.request != null) return;
    if (fetch.response == null) {
        if (fetch.url != null and page.resource_count < nav.max_resources) {
            const url = fetch.url.?;
            page.resource_count += 1;
            const request: nav.Request = .{ .id = self.nextId() };
            fetch.request = request;
            if (self.send(request.id, url, script_wire.max_fetch_body, null, true)) return;
            fetch.request = null;
        }
        fetch.response = .{};
    }
    if (!page.scripts_ready or page.script_job != null) return;
    const result = page.script_fetches.orderedRemove(0);
    defer result.deinit();
    const response = result.response.?;
    var buffer: [script_wire.max_fetch_body + nav.max_url + 16]u8 = undefined;
    const message = script_wire.encodeFetchResult(&buffer, .{
        .status = response.status,
        .url = if (response.status != 0) nav.withoutFragment(result.url.?) else "",
        .body = response.body,
        .failed = response.status == 0,
    }) catch {
        fail(self, page, "Could not prepare the JavaScript fetch response.");
        return;
    };
    send(self, .fetch_result, result.id, message);
}

pub fn acceptFetch(self: *Browser, page: *Page, response: @import("../browser.zig").Response) void {
    const status = if (response.message.len == 0) response.status else 0;
    const data = response.body;
    const fetch = &page.script_fetches.items[0];
    if (nav.isRedirect(status) and response.location.len != 0 and fetch.request.?.redirect(self.nextId())) {
        if (nav.resolveScriptNavigation(allocator, fetch.url.?, response.location)) |target| {
            allocator.free(fetch.url.?);
            fetch.url = target;
            if (self.send(fetch.request.?.id, target, script_wire.max_fetch_body, null, true)) return;
        } else |_| {}
    }
    fetch.request = null;
    fetch.response = .{};
    if (!nav.isRedirect(status) and status >= 200 and status <= 599 and
        data.len <= script_wire.max_fetch_body and std.unicode.utf8ValidateSlice(data))
    {
        if (allocator.dupe(u8, data)) |body| {
            fetch.response = .{ .status = status, .body = body };
        } else |_| {}
    }
    pumpFetch(self, page);
}

fn scheduleScriptTimer(self: *Browser, page: *Page, delay: ?u32) void {
    page.script_timer = null;
    if (page.policy == null or !page.scripts_ready or page.script_failed or page.script_job != null) return;
    const token = if (delay != null) self.nextId() else 0;
    if (!platform_script_schedule(self.page_generation, token, delay orelse 0)) {
        fail(self, page, "Could not schedule a JavaScript timer.");
        return;
    }
    if (token != 0) page.script_timer = token;
}

pub fn dispatch(self: *Browser, command: script_wire.Command, node: NodeId) void {
    send(self, command, node, "");
}

pub fn send(self: *Browser, command: script_wire.Command, node: NodeId, payload: []const u8) void {
    const page = self.page orelse return;
    if (!page.scripts or page.script_failed or page.script_job != null) return;
    var buffer: [script_wire.max_message]u8 = undefined;
    const message = if (page.policy != null and command != .load_page) message: {
        const url = self.history.current() orelse page.url;
        const entries = self.cookies.scriptCookies(allocator, url) catch {
            fail(self, page, "Could not prepare the page cookie state.");
            return;
        };
        defer allocator.free(entries);
        break :message script_wire.encodeTask(&buffer, url, payload, entries) catch {
            fail(self, page, "The JavaScript task exceeded its message limit.");
            return;
        };
    } else payload;
    const request = self.nextId();
    page.script_job = request;
    if (self.replaying_scripts) {
        if (command == .evaluate_inline) {
            std.debug.print("Inline script {d} ({d} bytes)\n", .{ page.next_script, page.doc.get(node).text.len });
        } else std.debug.print("Worker task {s}\n", .{@tagName(command)});
    }
    if (!platform_script_send(self.page_generation, request, @backingInt(command), node, message.ptr, message.len))
        fail(self, page, "Could not start the sandboxed JavaScript worker.");
}

pub fn fail(self: *Browser, page: *Page, problem: []const u8) void {
    platform_script_cancel();
    page.script_timer = null;
    page.clearScriptFetches();
    page.script_job = null;
    page.script_failed = true;
    if (page.script_diagnostic) |old| allocator.free(old);
    page.script_diagnostic = allocator.dupe(u8, problem) catch null;
    page.script_clicks.clearRetainingCapacity();
    self.state(problem);
    loader.pump(self);
}

pub fn applyReply(self: *Browser, page: *Page, data: []const u8) !void {
    var temporary = std.heap.ArenaAllocator.init(allocator);
    defer temporary.deinit();
    const snapshot = try script_wire.decode(temporary.allocator(), data, page.script_node_count);
    if (self.replaying_scripts and snapshot.diagnostic.len != 0 and
        !std.mem.eql(u8, page.script_diagnostic orelse "", snapshot.diagnostic))
    {
        const brief = snapshot.diagnostic[0..@min(320, snapshot.diagnostic.len)];
        std.debug.print("Script exception: {f}\n", .{std.zig.fmtString(brief)});
    }
    if (snapshot.fetches.len > 0) {
        if (page.policy == null or !self.isScriptOrigin(page.url)) return error.UnexpectedScriptFetch;
        try queueScriptFetches(self, page, snapshot.fetches);
    }
    const handlers = try allocator.dupe(u32, snapshot.handlers);
    errdefer allocator.free(handlers);
    const diagnosis = if (snapshot.diagnostic.len > 0) try allocator.dupe(u8, snapshot.diagnostic) else null;
    errdefer if (diagnosis) |message| allocator.free(message);
    try applyChanges(self, page, snapshot, temporary.allocator());
    allocator.free(page.script_handlers);
    page.script_handlers = handlers;
    if (page.script_diagnostic) |message| allocator.free(message);
    page.script_diagnostic = diagnosis;
    if (diagnosis) |message| self.state(message);
    if (page.policy != null and self.isScriptOrigin(page.url)) applyRequests(self, page, snapshot);
    if (page.script_clicks.items.len > 0) dispatch(self, .click, page.script_clicks.orderedRemove(0));
    loader.pump(self);
    pumpFetch(self, page);
    scheduleScriptTimer(self, page, snapshot.timer_delay_ms);
}

fn applyRequests(self: *Browser, page: *Page, snapshot: script_wire.Snapshot) void {
    const url = self.history.current() orelse page.url;
    for (snapshot.cookie_writes) |write| self.cookies.acceptScriptAt(allocator, url, write.field, write.written_at) catch {};
    const intent = snapshot.navigation orelse return;
    if (self.pending != null) return;
    const target = nav.resolveScriptNavigation(allocator, url, intent.url) catch return;
    defer allocator.free(target);
    self.beginNavigation(target, if (intent.replace) .replace else .visit, null, .script);
}

// Keep the previous layout and its backing text valid until reflow succeeds.
fn applyChanges(self: *Browser, page: *Page, snapshot: script_wire.Snapshot, scratch: std.mem.Allocator) !void {
    const previous = try scratch.alloc(?[]const u8, snapshot.changes.len);
    var changed: usize = 0;
    errdefer while (changed > 0) {
        changed -= 1;
        const node = &page.doc.nodes.items[snapshot.changes[changed].node];
        allocator.free(node.replacement.?);
        node.replacement = previous[changed];
    };
    for (snapshot.changes, previous) |change, *old| {
        const node = &page.doc.nodes.items[change.node];
        old.* = node.replacement;
        node.replacement = try allocator.dupe(u8, change.text);
        changed += 1;
    }

    const initial_nodes = page.doc.nodes.items.len;
    const initial_images = page.doc.images.items.len;
    var previous_tail: [nav.max_resources]?NodeId = undefined;
    errdefer {
        while (page.doc.nodes.items.len > initial_nodes) {
            const image = page.doc.nodes.pop().?;
            const parent = &page.doc.nodes.items[image.parent.?];
            parent.last = previous_tail[page.doc.nodes.items.len - initial_nodes];
            if (parent.last) |id| page.doc.nodes.items[id].next = null else parent.first = null;
        }
        page.doc.images.shrinkRetainingCapacity(initial_images);
    }
    if (page.policy != null and page.policy.?.images) {
        const storage = page.doc.allocator;
        for (snapshot.images) |image| {
            if (page.doc.nodes.items.len - page.script_node_count >= nav.max_resources) break;
            const parent = page.doc.get(image.parent);
            if (parent.tag != .div and parent.tag != .p and parent.tag != .body and parent.tag != .section) continue;
            const url = nav.resolve(allocator, page.url, image.src) catch continue;
            defer allocator.free(url);
            if (!nav.sameOrigin(page.url, url)) continue;
            previous_tail[page.doc.nodes.items.len - initial_nodes] = parent.last;
            const id = try page.doc.append(image.parent, .{
                .tag = .img,
                .name = "img",
                .src = try storage.dupe(u8, url),
                .alt = try storage.dupe(u8, image.alt),
            });
            try page.doc.images.append(storage, id);
        }
    }
    if (changed == 0 and page.doc.nodes.items.len == initial_nodes) return;
    try page.reflow(self.width, &self.metrics);
    for (previous) |text| if (text) |old| allocator.free(old);
    self.redraw(-1);
}
