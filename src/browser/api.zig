const std = @import("std");
const html_encoding = @import("../html_encoding.zig");
const nav = @import("../navigation.zig");
const script_wire = @import("../script_wire.zig");
const page_scripts = @import("../page_scripts.zig");
const http = @import("../resource_cache.zig");
const allocator = std.heap.c_allocator;
const paint = @import("../paint.zig");
const ticks = @import("../metrics.zig").ticks;
const Browser = @import("../browser.zig").Browser;
const loader = @import("loader.zig");
const scripts = @import("scripts.zig");
const input = @import("input.zig");
pub const demo_url = @import("../browser.zig").demo_url;

pub var browser: Browser = .{};

export fn browser_frame(generation: u64) void {
    if (generation != browser.page_generation or browser.pending != null) return;
    const page = browser.page orelse return;
    page.frame_pending = false;
    if (page.dirty and !page.waiting_styles) browser.reflow(nav.fragment(browser.history.current().?) != null);
}

export fn browser_cache_path(path: [*:0]const u8) void {
    browser.cache.open(std.mem.span(path));
}

export fn browser_report() void {
    browser.metrics.report();
}

pub export fn browser_start() void {
    browser.navigate(demo_url, .visit);
}

pub export fn browser_shutdown() void {
    browser.shutdown();
}

pub export fn browser_demo() void {
    browser_start();
}

pub export fn browser_script_timer(generation: u64, token: u64) void {
    const page = browser.page orelse return;
    if (generation != browser.page_generation or page.script_timer != token) return;
    page.script_timer = null;
    if (page.scripts_ready and page.script_job == null) scripts.dispatch(&browser, .timer_tick, 0);
}

pub export fn browser_script_reply(generation: u64, request: u64, bytes: ?[*]const u8, length: usize, problem: ?[*:0]const u8) void {
    const page = browser.page orelse return;
    if (generation != browser.page_generation or page.script_job != request) return;
    page.script_job = null;
    if (problem) |message| {
        scripts.fail(&browser, page, std.mem.span(message));
        return;
    }
    if (length > script_wire.max_message) {
        scripts.fail(&browser, page, "The JavaScript worker exceeded its message limit.");
        return;
    }
    const data = bytes orelse {
        scripts.fail(&browser, page, "The JavaScript worker returned no data.");
        return;
    };
    scripts.applyReply(&browser, page, data[0..length]) catch scripts.fail(&browser, page, "The JavaScript worker returned invalid data.");
}

pub export fn browser_address(raw: [*:0]const u8) void {
    const url = nav.address(allocator, std.mem.span(raw)) catch {
        browser.state("Enter a valid HTTPS address.");
        return;
    };
    defer allocator.free(url);
    browser.navigate(url, .visit);
}

pub export fn browser_step(forward: bool) void {
    const index = browser.history.step(forward) orelse return;
    const entry = browser.history.entries.items[index];
    browser.navigate(entry.url, .{ .traverse = index });
}

fn sequenceTarget(forward: bool) ?[]const u8 {
    if (browser.pending != null) return null;
    const page = browser.page orelse return null;
    return if (forward) page.next_page else page.previous_page;
}

pub export fn browser_has_page_link(forward: bool) bool {
    return sequenceTarget(forward) != null;
}

pub export fn browser_follow_page_link(forward: bool) void {
    const url = sequenceTarget(forward) orelse return;
    browser.beginNavigation(url, .visit, null, .link);
}

pub export fn browser_reload() void {
    if (browser.pending != null and browser.pending.?.body != null) {
        browser.state("A form submission is already in progress.");
        return;
    }
    const url = if (browser.pending) |pending| pending.url else browser.history.current() orelse return;
    const action = if (browser.pending) |pending| pending.action else .reload;
    browser.navigate(url, action);
}

pub export fn browser_resize(width: f32) void {
    if (!std.math.isFinite(width) or width < 1 or @abs(browser.width - width) < 0.5) return;
    browser.width = width;
    if (browser.page) |page| {
        if (page.static()) {
            _ = page.prepareStyles(width);
            if (page.waiting_styles) {
                loader.pump(&browser);
                return;
            }
        }
    }
    browser.reflow(false);
    if (browser.page) |page| if (!page.scripts and page.policy == null) loader.pump(&browser);
}

export fn browser_interactive(x: f32, y: f32) bool {
    return input.targetAt(&browser, x, y) != null;
}

// Copied by the native status view before the next pointer event.
var preview_buffer: [nav.max_url + 1]u8 = undefined;

pub export fn browser_link_at(x: f32, y: f32) ?[*:0]const u8 {
    const id = input.targetAt(&browser, x, y) orelse return null;
    const page = browser.page.?;
    const node = page.doc.get(id);
    if (node.tag != .a or node.getAttribute("href") == null) return null;
    const target = input.resolveLink(&browser, page, node.href) catch return null;
    defer allocator.free(target);
    return (std.fmt.bufPrintSentinel(&preview_buffer, "{s}", .{target}, 0) catch return null).ptr;
}

pub export fn browser_click(x: f32, y: f32) void {
    input.click(&browser, x, y);
}

pub export fn browser_form_edit(id: u32, text: [*:0]const u8) void {
    input.edit(&browser, id, std.mem.span(text));
}

export fn browser_form_end(id: u32) void {
    input.end(&browser, id);
}

pub export fn browser_form_key(key: c_int) bool {
    const action = std.enums.fromInt(input.Key, key) orelse return false;
    return input.keyDown(&browser, action);
}

export fn browser_paint(canvas: ?*anyopaque, top: f32, height: f32) void {
    const page = browser.page orelse return;
    if (page.waiting_styles) return;
    defer if (browser.metrics.paint_ms == null and browser.metrics.styled_ms != null and browser.pending == null) {
        browser.metrics.paint_ms = ticks() - browser.metrics.start;
    };
    paint.draw(canvas, &page.layout, &page.doc, browser.width, browser.focused_field, top, height);
}

pub export fn browser_set_script_origin(raw: [*:0]const u8) bool {
    const origin = std.mem.span(raw);
    page_scripts.checkOrigin(origin) catch return false;
    if (browser.script_origin != null) return false;
    browser.script_origin = allocator.dupe(u8, origin) catch return false;
    return true;
}

pub export fn browser_response(id: u64, status: c_uint, location: ?[*:0]const u8, mime: ?[*:0]const u8, data: ?[*]const u8, length: usize, message: ?[*:0]const u8) void {
    browser_response_with_headers(id, status, location, mime, data, length, message, null, null, 0);
}

pub export fn browser_response_with_headers(
    id: u64,
    status: c_uint,
    location: ?[*:0]const u8,
    mime: ?[*:0]const u8,
    data: ?[*]const u8,
    length: usize,
    message: ?[*:0]const u8,
    csp: ?[*:0]const u8,
    set_cookies: ?[*]const [*:0]const u8,
    cookie_count: usize,
) void {
    browser_network_response(id, status, location, mime, data, length, message, csp, set_cookies, cookie_count, null);
}

fn span(value: ?[*:0]const u8) []const u8 {
    return if (value) |text| std.mem.span(text) else "";
}

pub export fn browser_network_response(
    id: u64,
    status: c_uint,
    location: ?[*:0]const u8,
    mime: ?[*:0]const u8,
    data: ?[*]const u8,
    length: usize,
    message: ?[*:0]const u8,
    csp: ?[*:0]const u8,
    set_cookies: ?[*]const [*:0]const u8,
    cookie_count: usize,
    cache_headers: ?*const http.Headers,
) void {
    const diagnostic = span(message);
    const accept_cookies = diagnostic.len == 0 and status >= 200 and status < 600 and cookie_count <= 32;
    browser.receive(id, .{
        .status = status,
        .location = span(location),
        .mime = span(mime),
        .body = if (data) |pointer| pointer[0..length] else "",
        .message = diagnostic,
        .csp = span(csp),
        .cookies = if (accept_cookies and set_cookies != null) set_cookies.?[0..cookie_count] else &.{},
        .has_set_cookie = cookie_count != 0,
        .cache = if (cache_headers) |headers| headers.* else .{},
    });
}

// Parse a saved result without running scripts or sending network requests.
// Never substitute fixture pixels for an unavailable remote image.
export fn browser_replay_images(address: [*:0]const u8, bytes: [*]const u8, length: usize) bool {
    if (length == 0 or length > nav.max_document) return false;
    const url = nav.address(allocator, std.mem.span(address)) catch return false;
    defer allocator.free(url);
    const decoded = html_encoding.decode(allocator, "text/html", bytes[0..length]) catch return false;
    defer allocator.free(decoded);
    browser.fixture_transport = true;
    defer browser.fixture_transport = false;
    defer browser_shutdown();
    browser.commit(url, decoded, .visit, .{});
    const page = browser.page orelse return false;
    var remote: usize = 0;
    while (browser.firstResource()) |resource| {
        remote += 1;
        browser_response(resource.request.id, 0, null, null, null, 0, "Offline");
    }
    std.debug.print("Found {d} image elements with sources. Painted {d} embedded images. Skipped {d} remote requests.\n", .{
        page.doc.images.items.len, browser_probe_image_count(), remote,
    });
    return page.doc.images.items.len > 0;
}

pub export fn browser_probe_image_count() c_int {
    if (browser.pending != null or browser.firstResource() != null) return -1;
    const page = browser.page orelse return 0;
    if (page.script_job != null or page.script_timer != null or page.script_fetches.items.len != 0) return -1;
    var count: c_int = 0;
    for (page.layout.commands.items) |command| {
        if (command.content == .image) count += 1;
    }
    return count;
}

export fn browser_probe_status() c_int {
    if (browser.pending != null) return 0;
    const page = browser.page orelse return 2;
    if (page.waiting_styles) return 0;
    if (page.scripts or page.layout.commands.items.len == 0) return 2;
    return 1;
}
