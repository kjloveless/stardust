//! A page owns one document arena and a separate layout arena. Reflow swaps
//! only the layout, leaving document nodes and loaded resources intact.
const std = @import("std");
const parser = @import("../html/parser.zig");
const html = @import("../html/document.zig");
const nav = @import("../net/navigation.zig");
const rendering = @import("../layout/layout.zig");
const Policy = @import("../script/policy.zig").Policy;
const ScriptSession = @import("../script/session.zig");
const sheets = @import("../css/sheet.zig");
const forms = @import("../html/forms.zig");
const http = @import("cache.zig");
const allocator = std.heap.c_allocator;
const Layout = rendering.Layout;
const NodeId = html.NodeId;
const paint = @import("../layout/paint.zig");
const Metrics = @import("metrics.zig").Metrics;
const ticks = @import("metrics.zig").ticks;

extern fn platform_image_open([*]const u8, usize, *f32, *f32) ?*anyopaque;
extern fn platform_image_close(*anyopaque) void;

pub const Page = struct {
    arena: std.heap.ArenaAllocator,
    layout_arena: std.heap.ArenaAllocator,
    doc: html.Document,
    http_status: c_uint = 0,
    style_cache: html.StyleCache = .{},
    url: []const u8,
    layout: Layout = .{},
    script: ScriptSession,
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

    pub const Mode = enum { html, text };

    pub fn create(url: []const u8, source: []const u8, mode: Mode, session: ScriptSession) !*Page {
        const page = try allocator.create(Page);
        page.* = .{
            .arena = .init(allocator),
            .layout_arena = .init(allocator),
            .doc = undefined,
            .url = undefined,
            .script = session,
        };
        errdefer allocator.destroy(page);
        errdefer page.arena.deinit();
        errdefer page.layout_arena.deinit();
        const storage = page.arena.allocator();
        page.doc = switch (mode) {
            .text => try parser.fromText(storage, source),
            .html => try parser.parse(storage, source, session.active()),
        };
        if (session.policy != null) {
            // A meta policy disables the worker. Parse again with scripting
            // off so that <noscript> content is visible to the renderer.
            if (page.doc.meta_csp) {
                if (session.active()) {
                    _ = page.arena.reset(.free_all);
                    page.doc = try parser.parse(storage, source, false);
                }
                page.script = .{ .policy = Policy.denied };
            }
            for (page.doc.nodes.items) |*node| {
                node.inline_style = .{};
                if (node.tag == .style) node.sheet = .{};
            }
        }
        page.script.node_count = page.doc.nodes.items.len;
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

    pub fn destroy(self: *Page) void {
        self.script.deinit(allocator);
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

    // A failed worker or a restrictive policy must not turn a controlled
    // page into a public page with different resource permissions.
    pub fn static(self: *const Page) bool {
        return self.script.policy == null;
    }

    pub fn prepareStyles(self: *Page, width: f32) bool {
        self.next_style = 0;
        var pending = false;
        for (self.doc.styles.items) |id| {
            const node = &self.doc.nodes.items[id];
            node.style_active = node.getAttribute("disabled") == null and !node.hasRelation("alternate") and
                sheets.screenMedia(node.getAttribute("media") orelse "", width);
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
