const std = @import("std");
const html = @import("document.zig");
const nav = @import("navigation.zig");
const rendering = @import("layout.zig");
const page_scripts = @import("page_scripts.zig");
const forms = @import("forms.zig");
const http = @import("resource_cache.zig");
const allocator = std.heap.c_allocator;
const Layout = rendering.Layout;
const NodeId = html.NodeId;
const paint = @import("paint.zig");
const Metrics = @import("metrics.zig").Metrics;
const ticks = @import("metrics.zig").ticks;

extern fn platform_image_open([*]const u8, usize, *f32, *f32) ?*anyopaque;
extern fn platform_image_close(*anyopaque) void;

const ScriptFetch = struct {
    const Response = struct { status: c_uint = 0, body: []const u8 = &.{} };

    id: u32,
    url: ?[]const u8 = null,
    request: ?nav.Request = null,
    response: ?Response = null,

    pub fn deinit(self: ScriptFetch) void {
        if (self.url) |url| allocator.free(url);
        if (self.response) |response| allocator.free(response.body);
    }
};

pub const Page = struct {
    arena: std.heap.ArenaAllocator,
    layout_arena: std.heap.ArenaAllocator,
    doc: html.Document,
    http_status: c_uint = 0,
    style_cache: html.StyleCache = .{},
    url: []const u8,
    layout: Layout = .{},
    scripts: bool = false,
    script_node_count: usize = 0,
    policy: ?page_scripts.Policy = null,
    next_script: usize = 0,
    scripts_ready: bool = false,
    script_interactive_sent: bool = false,
    script_ready_sent: bool = false,
    script_load_sent: bool = false,
    script_timer: ?u64 = null,
    script_fetches: std.ArrayList(ScriptFetch) = .empty,
    script_job: ?u64 = null,
    script_handlers: []u32 = &.{},
    script_clicks: std.ArrayList(NodeId) = .empty,
    script_diagnostic: ?[]u8 = null,
    script_failed: bool = false,
    allow_site_styles: bool = false,
    allow_site_images: bool = false,
    next_style: usize = 0,
    stylesheet_requests: usize = 0,
    stylesheet_bytes: usize = 0,
    waiting_styles: bool = false,
    dirty: bool = false,
    last_layout: i64 = 0,
    frame_pending: bool = false,
    cached_sheets: std.ArrayList(*http.Entry) = .empty,
    reload: bool = false,
    next_image: usize = 0,
    resource_count: usize = 0,
    image_pixels: usize = 0,
    previous_page: ?[]const u8 = null,
    next_page: ?[]const u8 = null,

    pub const Mode = enum { html, scripted_html, text };

    pub fn create(url: []const u8, source: []const u8, mode: Mode) !*Page {
        const page = try allocator.create(Page);
        page.* = .{
            .arena = .init(allocator),
            .layout_arena = .init(allocator),
            .doc = undefined,
            .url = undefined,
            .scripts = mode == .scripted_html,
        };
        errdefer allocator.destroy(page);
        errdefer page.arena.deinit();
        errdefer page.layout_arena.deinit();
        const storage = page.arena.allocator();
        page.doc = switch (mode) {
            .text => try html.Document.fromText(storage, source),
            .html, .scripted_html => try html.Document.parse(storage, source, page.scripts),
        };
        page.script_node_count = page.doc.nodes.items.len;
        try forms.normalizeRadios(&page.doc, allocator);
        page.url = try storage.dupe(u8, url);
        return page;
    }

    pub fn resolveDocumentLinks(self: *Page, csp: []const u8) !void {
        try self.doc.freezeBase(self.url, csp);
        inline for (.{ false, true }) |forward| {
            if (try self.doc.sequenceTarget(allocator, self.url, forward)) |url| {
                defer allocator.free(url);
                const target = try self.arena.allocator().dupe(u8, url);
                if (forward) self.next_page = target else self.previous_page = target;
            }
        }
    }

    pub fn clearScriptFetches(self: *Page) void {
        for (self.script_fetches.items) |fetch| fetch.deinit();
        self.script_fetches.clearRetainingCapacity();
    }

    pub fn destroy(self: *Page) void {
        self.clearScriptFetches();
        self.script_fetches.deinit(allocator);
        allocator.free(self.script_handlers);
        self.script_clicks.deinit(allocator);
        if (self.script_diagnostic) |message| allocator.free(message);
        for (self.doc.nodes.items) |node| if (node.replacement) |text| allocator.free(text);
        for (self.doc.controls.items) |id| {
            if (self.doc.get(id).control.?.edited_value) |value| allocator.free(value);
        }
        for (self.doc.images.items) |id| {
            if (self.doc.get(id).image) |image| platform_image_close(image.handle);
        }
        self.layout_arena.deinit();
        for (self.cached_sheets.items) |entry| entry.release();
        self.arena.deinit();
        allocator.destroy(self);
    }

    pub fn handlesClick(self: *const Page, id: NodeId) bool {
        if (!self.scripts or self.script_failed) return false;
        if (self.policy != null and !self.scripts_ready) return false;
        return std.mem.indexOfScalar(u32, self.script_handlers, id) != null;
    }

    pub fn static(self: *const Page) bool {
        return self.policy == null and !self.scripts;
    }

    pub fn prepareStyles(self: *Page, width: f32) bool {
        self.next_style = 0;
        var pending = false;
        for (self.doc.styles.items) |id| {
            const node = &self.doc.nodes.items[id];
            node.style_active = node.getAttribute("disabled") == null and !node.hasRelation("alternate") and
                @import("css.zig").screenMedia(node.getAttribute("media") orelse "", width);
            if (node.style_active and node.tag == .link and !node.style_requested) pending = true;
        }
        return pending;
    }

    pub fn installSheet(self: *Page, node: NodeId, source: []const u8, url: []const u8, cached: ?*http.Entry) !void {
        const storage = self.arena.allocator();
        if (cached) |entry| {
            const sheet = try entry.stylesheet(storage);
            try self.cached_sheets.append(storage, entry);
            _ = entry.retain();
            try self.doc.installStylesheet(node, sheet);
        } else try self.doc.setStylesheet(node, source);
        const base = try storage.dupe(u8, url);
        for (self.doc.get(node).sheet.declarations) |decl| {
            if (decl.style.background_image) |image| image.base = base;
        }
    }

    pub fn reflow(self: *Page, width: f32, metrics: *Metrics) !void {
        const start = ticks();
        var new_arena = std.heap.ArenaAllocator.init(allocator);
        errdefer new_arena.deinit();
        const new_layout = try Layout.make(new_arena.allocator(), &self.doc, width, paint.measure);
        self.layout_arena.deinit();
        self.layout_arena = new_arena;
        self.layout = new_layout;
        self.last_layout = ticks();
        self.dirty = false;
        metrics.layout_ms += self.last_layout - start;
        metrics.layouts += 1;
    }

    pub fn decodeImage(self: *Page, node: NodeId, data: []const u8) bool {
        var width: f32 = 0;
        var height: f32 = 0;
        const handle = platform_image_open(data.ptr, data.len, &width, &height) orelse return false;
        const pixels: usize = @intFromFloat(width * height);
        if (pixels > 32 * 1024 * 1024 - self.image_pixels) {
            platform_image_close(handle);
            return false;
        }
        self.image_pixels += pixels;
        self.doc.nodes.items[node].image = .{ .handle = handle, .width = width, .height = height };
        return true;
    }

    pub fn scrollTo(self: *const Page, url: []const u8) f32 {
        const fragment = nav.fragment(url) orelse return 0;
        var scratch: [nav.max_url]u8 = undefined;
        @memcpy(scratch[0..fragment.len], fragment);
        const id = self.doc.find(std.Uri.percentDecodeInPlace(scratch[0..fragment.len])) orelse return 0;
        return self.layout.anchors.get(id) orelse 0;
    }
};
