const std = @import("std");
const builtin = @import("builtin");
const html = @import("document.zig");
const html_encoding = @import("html_encoding.zig");
const nav = @import("navigation.zig");
const rendering = @import("layout.zig");
const BackgroundImage = @import("css.zig").BackgroundImage;
const script_wire = @import("script_wire.zig");
const page_scripts = @import("page_scripts.zig");
const forms = @import("forms.zig");
const session_cookies = @import("session_cookies.zig");
const site = @import("site.zig");
const permissions = @import("site_permissions.zig");
const commons_images = @import("commons_images.zig");
const google_images = @import("google_images.zig");
const image_source = @import("thumbnail.zig");

const http = @import("resource_cache.zig");
const allocator = std.heap.c_allocator;
const Rect = rendering.Rect;
const Layout = rendering.Layout;
const Font = rendering.Font;
const NodeId = html.NodeId;
const demo_url = "stardust:demo";
const demo_source = @embedFile("demo.html");

extern fn platform_run() c_int;
extern fn platform_schedule_frame(u64) bool;
extern fn platform_cancel_request(u64) void;

export fn browser_frame(generation: u64) void {
    if (generation != browser.page_generation or browser.pending != null) return;
    const page = browser.page orelse return;
    page.frame_pending = false;
    if (page.dirty and !page.waiting_styles) browser.reflow(nav.fragment(browser.history.current().?) != null);
}
extern fn platform_script_send(u64, u64, u32, u32, [*]const u8, usize) bool;
extern fn platform_script_cancel() void;
extern fn platform_script_pump() void;
extern fn platform_script_schedule(u64, u64, u32) bool;
extern fn platform_verification_cookie(*anyopaque, [*:0]const u8) void;
extern fn platform_state([*:0]const u8, [*:0]const u8, bool, bool, bool, [*:0]const u8) void;
extern fn platform_redraw(f32, f32, f32) void;
extern fn platform_request(u64, [*:0]const u8, usize, ?[*]const u8, usize, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8) bool;
extern fn platform_form_open(u32, Rect, c_int, [*:0]const u8, [*:0]const u8, bool) void;
extern fn platform_form_position(Rect) void;
extern fn platform_form_close() void;
extern fn platform_form_page_focus() void;
extern fn platform_form_reveal(Rect) void;
extern fn platform_form_choose(Rect, [*]const FormChoice, usize) u32;
const FormChoice = extern struct { title: [*:0]const u8, disabled: bool };
const NativeFont = extern struct {
    size: f32,
    family: u8,
    bold: bool,
    italic: bool,

    fn from(font: Font) NativeFont {
        return .{ .size = font.size, .family = @backingInt(font.family), .bold = font.bold, .italic = font.italic };
    }
};

extern fn platform_measure([*]const u8, usize, NativeFont) f32;
extern fn platform_path(?*anyopaque, Rect, [*]const @import("svg.zig").Segment, usize, u32) void;
extern fn platform_box(?*anyopaque, Rect, u32, u32, f32, f32) void;
extern fn platform_push_clip(?*anyopaque, Rect) void;
extern fn platform_pop_clip(?*anyopaque) void;
extern fn platform_fill(?*anyopaque, Rect, u32) void;
extern fn platform_text(?*anyopaque, Rect, [*]const u8, usize, NativeFont, u32) void;
extern fn platform_image_open([*]const u8, usize, *f32, *f32) ?*anyopaque;
extern fn platform_image_close(*anyopaque) void;
extern fn platform_image_draw(?*anyopaque, Rect, *anyopaque) void;

comptime {
    if (builtin.os.tag == .windows) _ = @import("windows.zig");
}

pub fn main() u8 {
    return @intCast(platform_run());
}

const ScriptFetch = struct {
    const Response = struct { status: c_uint = 0, body: []const u8 = &.{} };

    id: u32,
    url: ?[]const u8 = null,
    request: ?nav.Request = null,
    response: ?Response = null,

    fn deinit(self: ScriptFetch) void {
        if (self.url) |url| allocator.free(url);
        if (self.response) |response| allocator.free(response.body);
    }
};

const Page = struct {
    arena: std.heap.ArenaAllocator,
    layout_arena: std.heap.ArenaAllocator,
    doc: html.Document,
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
    google_search_notice: bool = false,
    result_source: ?[]const u8 = null,
    verification_widget: bool = false,

    fn create(url: []const u8, source: []const u8, trusted: bool) !*Page {
        const page = try allocator.create(Page);
        page.* = .{
            .arena = undefined,
            .layout_arena = undefined,
            .doc = undefined,
            .url = undefined,
            .scripts = trusted,
        };
        errdefer allocator.destroy(page);
        page.arena = .init(allocator);
        errdefer page.arena.deinit();
        page.layout_arena = .init(allocator);
        errdefer page.layout_arena.deinit();
        const storage = page.arena.allocator();
        page.doc = try html.Document.parse(storage, source, trusted);
        page.script_node_count = page.doc.nodes.items.len;
        try forms.normalizeRadios(&page.doc, allocator);
        page.url = try storage.dupe(u8, url);
        page.layout = .{};
        page.next_style = 0;
        page.next_image = 0;
        page.resource_count = 0;
        page.image_pixels = 0;
        page.google_search_notice = false;
        return page;
    }

    fn resolveDocumentLinks(self: *Page, csp: []const u8) !void {
        try self.doc.freezeBase(self.url, csp);
        inline for (.{ false, true }) |forward| {
            if (try self.doc.sequenceTarget(allocator, self.url, forward)) |url| {
                defer allocator.free(url);
                const target = try self.arena.allocator().dupe(u8, url);
                if (forward) self.next_page = target else self.previous_page = target;
            }
        }
    }

    fn clearScriptFetches(self: *Page) void {
        for (self.script_fetches.items) |fetch| fetch.deinit();
        self.script_fetches.clearRetainingCapacity();
    }

    fn destroy(self: *Page) void {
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

    fn static(self: *const Page) bool {
        return self.policy == null and !self.scripts;
    }

    fn prepareStyles(self: *Page, width: f32) bool {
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

    fn installSheet(self: *Page, node: NodeId, source: []const u8, url: []const u8, cached: ?*http.Entry) !void {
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

    fn reflow(self: *Page, width: f32) !void {
        const start = ticks();
        var new_arena = std.heap.ArenaAllocator.init(allocator);
        errdefer new_arena.deinit();
        const new_layout = try Layout.make(new_arena.allocator(), &self.doc, width, measure);
        self.layout_arena.deinit();
        self.layout_arena = new_arena;
        self.layout = new_layout;
        self.last_layout = ticks();
        self.dirty = false;
        browser.metrics.layout_ms += self.last_layout - start;
        browser.metrics.layouts += 1;
    }

    fn decodeImage(self: *Page, node: NodeId, data: []const u8) bool {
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

    fn scrollTo(self: *const Page, url: []const u8) f32 {
        const fragment = nav.fragment(url) orelse return 0;
        var scratch: [nav.max_url]u8 = undefined;
        @memcpy(scratch[0..fragment.len], fragment);
        const id = self.doc.find(std.Uri.percentDecodeInPlace(scratch[0..fragment.len])) orelse return 0;
        return self.layout.anchors.get(id) orelse 0;
    }
};

const NavigationSource = enum { browser, link, script, image_search };

const Pending = struct {
    url: []const u8,
    body: ?[]u8 = null,
    first_party: bool,
    source: NavigationSource,
    action: nav.History.Action,
    request: nav.Request,
};

fn ticks() i64 {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds();
}

const Metrics = struct {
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
};

const Target = struct { node: NodeId, background: ?*BackgroundImage };

const Resource = struct {
    key: ?http.Key = null,
    stale: ?*http.Entry = null,
    sent: u64 = 0,
    copies: std.ArrayList(Target) = .empty,

    url: []const u8,
    kind: enum { css, image, script },
    background: ?*BackgroundImage = null,
    first_party: bool,
    node: NodeId,
    request: nav.Request,

    fn deinit(self: Resource) void {
        allocator.free(self.url);
        if (self.stale) |entry| entry.release();
    }

    fn limit(kind: @FieldType(Resource, "kind")) usize {
        return switch (kind) {
            .css => nav.max_stylesheet,
            .image => nav.max_image,
            .script => script_wire.max_message,
        };
    }
};

fn resourceAllowed(page: *const Page, kind: @FieldType(Resource, "kind"), url: []const u8) bool {
    if (nav.sameOrigin(page.url, url)) return true;
    if (page.policy != null or page.scripts or kind == .script) return false;
    if (kind == .image and permissions.allowsExternalImage(page.url, url)) return true;
    const permitted = if (kind == .css) page.allow_site_styles else page.allow_site_images;
    return permitted and site.permitsStaticResource(page.url, url);
}

// Do not expand the set of resource origins when the document supplies a
// relevant policy that the static renderer cannot fully evaluate.
fn restrictSiteResources(page: *Page, header: []const u8) void {
    if (page.doc.meta_csp) return;
    page.allow_site_styles = true;
    page.allow_site_images = true;
    var directives = std.mem.tokenizeAny(u8, header, ";,");
    while (directives.next()) |directive| {
        var parts = std.mem.tokenizeAny(u8, directive, " \t\n\r\x0c");
        const name = parts.next() orelse continue;
        const default = std.ascii.eqlIgnoreCase(name, "default-src");
        if (default or std.ascii.eqlIgnoreCase(name, "style-src") or std.ascii.eqlIgnoreCase(name, "style-src-elem"))
            page.allow_site_styles = false;
        if (default or std.ascii.eqlIgnoreCase(name, "img-src")) page.allow_site_images = false;
    }
}

const Browser = struct {
    page: ?*Page = null,
    history: nav.History = .{},
    pending: ?Pending = null,
    cache: http.Cache = .{},
    metrics: Metrics = .{},
    resources: [8]Resource = undefined,
    active: usize = 0,
    width: f32 = 960,
    sequence: u64 = 0,
    page_generation: u64 = 0,
    script_origin: ?[]u8 = null,
    google_query: ?[]u8 = null,
    verified_search_session: bool = false,
    google_startup_used: bool = false,
    google_startup_deadline: u64 = 0,
    cookies: session_cookies.Jar = .{ .scope = permissions.search_cookies },
    focused_field: ?NodeId = null,

    fn nextId(self: *Browser) u64 {
        self.sequence += 1;
        return self.sequence;
    }

    fn state(self: *const Browser, message: []const u8) void {
        const title = if (self.page) |page| page.doc.title else "";
        const title_z = allocator.dupeSentinel(u8, if (title.len == 0) "Stardust" else title, 0) catch return;
        defer allocator.free(title_z);
        const current = self.history.current() orelse demo_url;
        const url = if (self.pending) |pending| pending.url else current;
        const url_z = allocator.dupeSentinel(u8, if (std.mem.eql(u8, url, demo_url)) "" else url, 0) catch return;
        defer allocator.free(url_z);
        const message_z = allocator.dupeSentinel(u8, message, 0) catch return;
        defer allocator.free(message_z);
        platform_state(title_z, url_z, self.history.step(false) != null, self.history.step(true) != null, self.pending != null or (self.page != null and self.page.?.waiting_styles), message_z);
    }

    fn clearPending(self: *Browser) void {
        if (self.pending) |item| {
            allocator.free(item.url);
            if (item.body) |body| allocator.free(body);
        }
        self.pending = null;
    }

    fn firstResource(self: *const Browser) ?Resource {
        return if (self.active > 0) self.resources[0] else null;
    }

    fn removeResource(self: *Browser, index: usize) void {
        self.resources[index].deinit();
        self.active -= 1;
        std.mem.copyForwards(Resource, self.resources[index..self.active], self.resources[index + 1 ..][0 .. self.active - index]);
    }

    fn clearResource(self: *Browser) void {
        while (self.active > 0) {
            if (builtin.os.tag == .macos and !fixture_transport) platform_cancel_request(self.resources[self.active - 1].request.id);
            self.removeResource(self.active - 1);
        }
    }

    fn navigate(self: *Browser, url: []const u8, action: nav.History.Action) void {
        self.beginNavigation(url, action, null, .browser);
    }

    fn finishGoogleQuery(self: *Browser) void {
        if (self.google_query) |query| allocator.free(query);
        self.google_query = null;
        self.google_startup_used = false;
        self.google_startup_deadline = 0;
    }

    fn endGoogleSearch(self: *Browser) void {
        if (self.google_query != null or self.verified_search_session) self.cookies.deinit(allocator);
        self.verified_search_session = false;
        self.finishGoogleQuery();
    }

    fn isGoogleSearch(self: *const Browser, url: []const u8) bool {
        const expected = self.google_query orelse return false;
        return google_images.matchesSearch(expected, url);
    }

    fn inGoogleSearchSession(self: *const Browser, url: []const u8) bool {
        return self.google_query != null and (self.isGoogleSearch(url) or google_images.verification(url));
    }

    fn finishIdleGoogleStartup(self: *Browser) void {
        if (!self.google_startup_used or self.pending != null) return;
        const page = self.page orelse return;
        if (!self.isGoogleSearch(page.url) or page.script_job != null or page.script_timer != null or
            page.script_fetches.items.len != 0 or (!page.script_failed and !page.scripts_ready)) return;
        self.commit(page.url, google_images.idle_page, .replace, .{ .search_notice = true });
        self.endGoogleSearch();
    }

    fn beginNavigation(self: *Browser, url: []const u8, action: nav.History.Action, body: ?[]const u8, source: NavigationSource) void {
        const copy = allocator.dupe(u8, url) catch {
            self.state("Could not allocate a navigation.");
            return;
        };
        defer allocator.free(copy);
        if (self.google_startup_used and self.page != null and self.page.?.scripts and
            (source != .script or !std.mem.eql(u8, nav.withoutFragment(copy), nav.withoutFragment(self.page.?.url)) or nav.fragment(copy) == null))
        {
            // A superseded startup must not write into the next search's session.
            platform_script_cancel();
            self.page.?.script_job = null;
            self.page.?.script_timer = null;
            self.page.?.script_failed = true;
        }
        const previous = self.history.current() orelse "";
        const continues_search = self.inGoogleSearchSession(copy) and
            (source == .script or (source != .image_search and google_images.verification(previous)));
        // Keep verified cookies dormant between explicit searches. Opening an
        // ordinary link, even to Google, ends this temporary session.
        if (source == .image_search and self.script_origin == null) {
            if (self.verified_search_session) self.finishGoogleQuery() else self.endGoogleSearch();
            if (google_images.searchQuery(copy)) |query| self.google_query = allocator.dupe(u8, query) catch null;
            if (self.google_query == null) self.endGoogleSearch();
        } else if (!continues_search) self.endGoogleSearch();
        self.clearPending();
        self.blurField();
        if (body == null and action != .reload and self.page != null and previous.len != 0 and
            std.mem.eql(u8, nav.withoutFragment(previous), nav.withoutFragment(copy)) and
            (nav.fragment(previous) != null or nav.fragment(copy) != null))
        {
            self.history.commit(allocator, copy, action) catch {
                self.state("Could not update navigation history.");
                return;
            };
            self.state("");
            platform_redraw(self.page.?.layout.width, self.page.?.layout.height, self.page.?.scrollTo(copy));
            return;
        }
        self.clearResource();
        self.metrics = .{ .start = ticks() };
        if (std.mem.eql(u8, copy, demo_url)) {
            self.commit(copy, demo_source, action, .{ .trusted = true });
            return;
        }
        self.pending = .{
            .url = allocator.dupe(u8, copy) catch {
                self.state("Could not allocate a navigation.");
                return;
            },
            .action = action,
            .first_party = self.cookieOrigin(copy) and (source == .browser or source == .image_search or self.cookieOrigin(previous)),
            .source = source,
            .request = .{ .id = self.nextId() },
        };
        if (body) |data| {
            self.pending.?.body = allocator.dupe(u8, data) catch {
                self.fail("Could not allocate the form submission.");
                return;
            };
        }
        self.state("");
        if (!self.send(self.pending.?.request.id, copy, nav.max_document, self.pending.?.body, self.pending.?.first_party)) self.fail("Could not start the HTTPS request.");
    }

    fn fail(self: *Browser, message: []const u8) void {
        self.clearPending();
        self.endGoogleSearch();
        // An interrupted load may have been waiting on styles when its
        // requests were superseded. Keep it usable if navigation fails.
        if (self.page) |page| {
            if (page.waiting_styles and self.active == 0) {
                page.waiting_styles = false;
                self.reflow(true);
            }
        }
        self.state(message);
        if (self.page) |page| self.pumpScriptFetch(page);
    }

    const CommitOptions = struct {
        trusted: bool = false,
        search_notice: bool = false,
        policy: ?page_scripts.Policy = null,
        csp: []const u8 = "",
    };

    fn commit(self: *Browser, url: []const u8, data: []const u8, action: nav.History.Action, options: CommitOptions) void {
        const trusted = options.trusted;
        const policy = options.policy;
        const search_notice = options.search_notice;
        const buffer: []u8 = if (policy != null and policy.?.scripts and url.len <= nav.max_url and data.len <= nav.max_document)
            allocator.alloc(u8, url.len + data.len + 8) catch &.{}
        else
            &.{};
        defer allocator.free(buffer);
        const script_page = if (buffer.len != 0) script_wire.encodePage(buffer, url, data) catch null else null;
        const page = Page.create(url, data, trusted or script_page != null) catch |err| {
            self.fail(switch (err) {
                error.InvalidUtf8 => "The page is not valid UTF-8 HTML.",
                else => "Could not read the document.",
            });
            return;
        };
        if (!trusted and policy == null) {
            restrictSiteResources(page, options.csp);
            page.doc.style_cache = &page.style_cache;
            page.resolveDocumentLinks(options.csp) catch {
                page.destroy();
                self.fail("Could not allocate document links.");
                return;
            };
        }
        page.google_search_notice = search_notice;
        page.verification_widget = google_images.verification(url) and google_images.hasVerificationWidget(&page.doc);
        page.policy = policy;
        if (self.google_startup_used and self.isGoogleSearch(url) and policy != null and policy.?.search_startup) {
            const authorized = for (page.doc.scripts.items) |node_id| {
                const script = page.doc.get(node_id);
                if (!script.has_script_src and script.text.len != 0 and policy.?.allowsInline(script.script_nonce)) break true;
            } else false;
            if (page.doc.meta_csp or !authorized) {
                page.destroy();
                self.commit(url, google_images.policy_page, action, .{ .search_notice = true });
                self.endGoogleSearch();
                return;
            }
        }
        if (policy != null) {
            if (page.doc.meta_csp) {
                page.policy = page_scripts.Policy.denied;
                if (page.scripts) {
                    page.destroy();
                    self.commit(url, data, action, .{ .search_notice = search_notice, .policy = page_scripts.Policy.denied });
                    return;
                }
            }
            for (page.doc.nodes.items) |*node| {
                node.inline_style = .{};
                if (node.tag == .style) node.sheet = .{};
            }
        }
        self.metrics.document_ms = ticks() - self.metrics.start;
        page.reload = action == .reload;
        // Start the stylesheet queue before spending time laying out an
        // unstyled tree. The final sheet (including failure) releases paint.
        if (page.static()) {
            page.waiting_styles = page.prepareStyles(self.width);
            for (page.doc.images.items) |id| {
                const node = &page.doc.nodes.items[id];
                node.image_pending = node.dimension("width") != null and node.dimension("height") != null;
            }
        }
        if (!page.waiting_styles) page.reflow(self.width) catch {
            page.destroy();
            self.fail("Could not lay out the document.");
            return;
        };
        self.history.commit(allocator, url, action) catch {
            page.destroy();
            self.fail("Could not update navigation history.");
            return;
        };
        self.clearPending();
        self.clearResource();
        self.blurField();
        platform_script_cancel();
        if (self.page) |old| old.destroy();
        self.page = page;
        self.page_generation += 1;
        self.state("");
        if (!page.waiting_styles) {
            self.metrics.styled_ms = ticks() - self.metrics.start;
            platform_redraw(page.layout.width, page.layout.height, page.scrollTo(page.url));
        }
        if (trusted) {
            self.requestScript(.load, 0);
        } else if (page.scripts) {
            self.sendScript(.load_page, 0, script_page.?);
        } else {
            self.nextResource();
        }
    }

    fn acceptDocument(self: *Browser, status: c_uint, location: []const u8, mime: []const u8, raw_data: []const u8, message: []const u8, csp: []const u8) void {
        const pending = &self.pending.?;
        if (message.len != 0) {
            self.fail(message);
            return;
        }
        if (nav.isRedirect(status)) {
            if (location.len == 0 or !pending.request.redirect(self.nextId())) {
                self.fail("The redirect is invalid or the page redirected too many times.");
                return;
            }
            const next = nav.resolveRedirect(allocator, pending.url, location) catch {
                self.fail("The redirect did not provide a valid HTTPS address.");
                return;
            };
            if (!self.inGoogleSearchSession(next)) self.endGoogleSearch();
            if (pending.source == .script and !nav.sameOrigin(pending.url, next)) {
                allocator.free(next);
                self.fail("A script navigation redirected outside its origin.");
                return;
            }
            allocator.free(pending.url);
            pending.url = next;
            pending.first_party = pending.first_party and self.cookieOrigin(next);
            if (status == 301 or status == 302 or status == 303) {
                if (pending.body) |body| allocator.free(body);
                pending.body = null;
            }
            self.state("");
            if (!self.send(pending.request.id, next, nav.max_document, pending.body, pending.first_party)) self.fail("Could not follow the HTTPS redirect.");
            return;
        }
        const verification = google_images.verification(pending.url);
        const verification_html = verification and status == 429 and raw_data.len != 0 and nav.mimeIs(mime, "text/html");
        if ((status < 200 or status >= 300) and !verification_html) {
            if (status == 429 and self.isGoogleSearch(pending.url)) {
                self.commit(pending.url, google_images.rate_limit_page, pending.action, .{ .search_notice = true });
                self.endGoogleSearch();
                return;
            }
            var buffer: [80]u8 = undefined;
            self.fail(std.fmt.bufPrint(&buffer, "The server returned HTTP {d}.", .{status}) catch "The server returned an error.");
            return;
        }
        if (raw_data.len > nav.max_document) {
            self.fail("The response exceeded the download limit.");
            return;
        }
        if (!nav.mimeIs(mime, "text/html")) {
            self.fail("Stardust can open HTML pages at this address.");
            return;
        }
        const data = html_encoding.decode(allocator, mime, raw_data) catch {
            self.fail("Could not allocate decoded HTML.");
            return;
        };
        defer allocator.free(data);
        if (verification) {
            const generation = self.page_generation;
            self.commit(pending.url, data, pending.action, .{ .csp = csp });
            if (self.page_generation != generation and self.page.?.verification_widget) {
                if (builtin.os.tag == .macos and browser_verification_generation() != 0)
                    self.state("Google requires verification to continue this search.")
                else
                    self.state("Google requires an interactive reCAPTCHA widget for this search.");
            }
            return;
        }
        const explicit_search = self.isGoogleSearch(pending.url);
        const search_notice = google_images.blocked(allocator, pending.url, data);
        if (search_notice and google_images.startup(data) and pending.first_party and self.isGoogleSearch(pending.url) and !self.google_startup_used) {
            if (page_scripts.Policy.searchStartup(csp)) |startup_policy| {
                self.google_startup_used = true;
                self.google_startup_deadline = session_cookies.now() + 10 * std.time.ns_per_s;
                self.commit(pending.url, data, pending.action, .{ .policy = startup_policy });
                self.finishIdleGoogleStartup();
                return;
            }
            self.commit(pending.url, google_images.policy_page, pending.action, .{ .search_notice = true });
            self.endGoogleSearch();
            return;
        }
        const policy = if (self.script_origin) |origin|
            if (nav.sameOrigin(origin, pending.url)) page_scripts.Policy.parse(csp) catch page_scripts.Policy.denied else null
        else
            null;
        const document = if (!search_notice)
            data
        else if (google_images.unsupported(data))
            google_images.unsupported_page
        else if (self.google_startup_used)
            google_images.repeated_startup_page
        else
            google_images.startup_page;
        const keep_session = self.verified_search_session and self.isGoogleSearch(pending.url) and !search_notice;
        const previous_generation = self.page_generation;
        self.commit(pending.url, document, pending.action, .{ .search_notice = search_notice, .policy = policy, .csp = csp });
        if (self.page_generation != previous_generation and explicit_search and !search_notice) {
            self.history.entries.items[self.history.cursor].image_search = true;
            if (builtin.os.tag == .macos) {
                const page = self.page.?;
                page.result_source = page.arena.allocator().dupe(u8, raw_data) catch null;
            }
        }
        if (keep_session) self.finishGoogleQuery() else self.endGoogleSearch();
    }

    fn startResource(self: *Browser, page: *Page, kind: @FieldType(Resource, "kind"), node: NodeId) bool {
        const element = page.doc.get(node);
        return self.startUrl(page, kind, node, null, if (kind == .css) element.href else element.src);
    }

    fn startUrl(self: *Browser, page: *Page, kind: @FieldType(Resource, "kind"), node: NodeId, background: ?*BackgroundImage, source: []const u8) bool {
        const static_css = kind == .css and page.static();
        if (static_css) {
            if (page.stylesheet_requests >= nav.max_style_requests or page.stylesheet_bytes >= nav.max_page_css) return false;
        } else if (page.resource_count >= nav.max_resources) return false;
        const base = if (background) |image| image.base else null;
        const url = nav.resolve(allocator, base orelse page.doc.base_url orelse page.url, source) catch return false;
        if (!resourceAllowed(page, kind, url)) {
            allocator.free(url);
            return false;
        }
        if (static_css) page.stylesheet_requests += 1 else page.resource_count += 1;
        const first_party = self.cookieOrigin(page.url) and nav.sameOrigin(page.url, url);
        var item = Resource{ .url = url, .kind = kind, .node = node, .request = .{ .id = 0 }, .first_party = first_party, .background = background };
        if (page.static() and !self.cookieOrigin(page.url)) {
            const key = http.key(page.url, url, @tagName(kind));
            item.key = key;
            for (self.resources[0..self.active]) |*other| {
                if (other.key != null and std.mem.eql(u8, &other.key.?, &key)) {
                    other.copies.append(page.arena.allocator(), .{ .node = node, .background = background }) catch {
                        item.deinit();
                        return false;
                    };
                    self.metrics.merged += 1;
                    item.deinit();
                    return false;
                }
            }
            item.sent = http.now();
            if (self.cache.lookup(allocator, key)) |entry| {
                if (!page.reload and entry.fresh(item.sent)) {
                    self.metrics.hits += 1;
                    installResource(page, &item, entry.mime, entry.bytes, entry);
                    item.deinit();
                    self.cache.trim();
                    return false;
                }
                if (entry.etag.len > 0 or entry.modified.len > 0) item.stale = entry.retain();
            }
        }
        item.request.id = self.nextId();
        if (!self.sendConditional(item.request.id, url, Resource.limit(kind), null, first_party, item.stale)) {
            item.deinit();
            return false;
        }
        self.resources[self.active] = item;
        self.active += 1;
        self.metrics.peak = @max(self.metrics.peak, self.active);
        return true;
    }

    fn nextResource(self: *Browser) void {
        const page = self.page orelse return;
        if (self.pending != null or page.script_job != null) return;
        // Script execution and credential-bearing requests retain their
        // sequential ordering. Only anonymous static pages pipeline loads.
        const parallel = page.static() and !self.cookieOrigin(page.url);
        if (!parallel and self.active != 0) return;
        const capacity: usize = if (parallel) self.resources.len else 1;
        if (page.policy) |policy| {
            while (page.scripts and !page.script_failed and page.next_script < page.doc.scripts.items.len) {
                const id = page.doc.scripts.items[page.next_script];
                page.next_script += 1;
                const script = page.doc.get(id);
                // The second pass runs classic deferred external scripts in source
                // order while readyState is interactive. Inline defer has no effect.
                const deferred = script.has_script_src and script.getAttribute("defer") != null;
                if (deferred != page.script_interactive_sent) continue;
                if (script.has_script_src) {
                    if (policy.external_scripts and script.src.len != 0 and self.startResource(page, .script, id)) return;
                } else if (policy.allowsInline(script.script_nonce) and script.text.len != 0 and
                    std.mem.indexOfScalar(u8, script.text, 0) == null)
                {
                    self.requestScript(.evaluate_inline, id);
                    return;
                }
            }
            if (page.scripts and !page.script_failed and !page.script_interactive_sent) {
                page.script_interactive_sent = true;
                page.next_script = 0;
                self.requestScript(.document_interactive, 0);
                return;
            }
            if (page.scripts and !page.script_failed and !page.script_ready_sent) {
                page.script_ready_sent = true;
                self.requestScript(.document_ready, 0);
                return;
            }
        }
        page.scripts_ready = true;
        if (page.policy == null or page.policy.?.styles) {
            while (self.active < capacity and page.next_style < page.doc.styles.items.len) {
                const id = page.doc.styles.items[page.next_style];
                page.next_style += 1;
                const sheet = &page.doc.nodes.items[id];
                if (sheet.tag != .link or !sheet.style_active or sheet.style_requested) continue;
                sheet.style_requested = true;
                _ = self.startResource(page, .css, id);
            }
        }
        if (!parallel and self.active != 0) return;
        if (page.policy == null or page.policy.?.images) {
            while (self.active < capacity and page.resource_count < nav.max_resources and page.next_image < page.doc.images.items.len) {
                const id = page.doc.images.items[page.next_image];
                page.next_image += 1;
                const img = &page.doc.nodes.items[id];
                if (img.getAttribute("srcset")) |set| {
                    img.src = image_source.srcset(set, self.width) orelse img.src;
                }
                const src = std.mem.trim(u8, img.src, " \t\r\n");
                if (src.len == 0) continue;
                if (std.ascii.startsWithIgnoreCase(src, "data:")) {
                    if (page.policy != null) continue;
                    page.resource_count += 1;
                    const bytes = image_source.inlineImage(allocator, src) catch continue;
                    defer allocator.free(bytes);
                    page.dirty = page.decodeImage(id, bytes) or page.dirty;
                    continue;
                }
                _ = self.startResource(page, .image, id);
            }
        }
        if (page.static() and self.active == 0) {
            // Restore fallback text for failed, disallowed or skipped images.
            for (page.doc.images.items) |id| {
                const node = &page.doc.nodes.items[id];
                if (node.image_pending) {
                    node.image_pending = false;
                    if (node.image == null and node.vector == null) page.dirty = true;
                }
            }
        }
        if (page.waiting_styles and page.next_style == page.doc.styles.items.len) {
            const blocked = for (self.resources[0..self.active]) |resource| {
                if (resource.kind == .css) break true;
            } else false;
            if (!blocked) {
                page.waiting_styles = false;
                self.reflow(true);
                self.state("");
            }
        }
        if (page.static() and !page.waiting_styles) {
            for (page.layout.backgrounds.items) |image| {
                if (self.active >= capacity) break;
                if (image.requested) continue;
                image.requested = true;
                _ = self.startUrl(page, .image, 0, image, image.url);
            }
        }

        if (page.dirty and !page.waiting_styles) {
            if (!parallel or self.active == 0 or ticks() - page.last_layout >= 16) {
                self.reflow(nav.fragment(self.history.current().?) != null);
            } else if (!page.frame_pending and !fixture_transport) {
                page.frame_pending = platform_schedule_frame(self.page_generation);
                if (!page.frame_pending) self.reflow(false);
            }
        }
        if (self.active != 0) return;
        if (page.policy != null and page.scripts and !page.script_failed and !page.script_load_sent) {
            page.script_load_sent = true;
            self.requestScript(.window_load, 0);
        }
    }

    fn acceptResource(self: *Browser, index: usize, status: c_uint, location: []const u8, mime: []const u8, data: []const u8, message: []const u8, headers: http.Headers, cookies: bool) void {
        const page = self.page orelse return;
        const resource = &self.resources[index];
        const limit = Resource.limit(resource.kind);
        if (message.len == 0 and nav.isRedirect(status) and location.len != 0 and resource.request.redirect(self.nextId())) {
            if (nav.resolve(allocator, resource.url, location)) |next| {
                defer allocator.free(next);
                if (resourceAllowed(page, resource.kind, next)) {
                    if (allocator.dupe(u8, next)) |copy| {
                        // Validators belong to the previous URL only.
                        if (resource.stale) |entry| entry.release();
                        resource.stale = null;
                        resource.key = null;
                        allocator.free(resource.url);
                        resource.url = copy;
                        resource.first_party = resource.first_party and nav.sameOrigin(page.url, copy);
                        if (self.send(resource.request.id, copy, limit, null, resource.first_party)) return;
                    } else |_| {}
                }
            } else |_| {}
        }
        if (message.len == 0 and status == 304 and resource.stale != null) {
            const previous = resource.stale.?;
            const tag_matches = headers.etag == null or previous.etag.len == 0 or std.mem.eql(u8, previous.etag, std.mem.span(headers.etag.?));
            if (!tag_matches) {
                self.cache.discard(previous.id);
                previous.release();
                resource.stale = null;
                resource.request.id = self.nextId();
                if (self.send(resource.request.id, resource.url, limit, null, false)) return;
            } else {
                self.metrics.validated += 1;
                // Keep cached bytes alive for this response, even if the
                // updated metadata requires eviction for future requests.
                if (cookies and !headers.isPublic()) {
                    self.cache.discard(previous.id);
                } else if (headers.control != null or headers.expires != null or headers.vary != null) {
                    var merged = headers;
                    if (merged.etag == null) merged.etag = previous.etag.ptr;
                    if (merged.modified == null) merged.modified = previous.modified.ptr;
                    _ = self.cache.store(allocator, previous.id, merged, resource.sent, http.now(), previous.mime, previous.bytes);
                }
                installResource(page, resource, previous.mime, previous.bytes, previous);
            }
        } else if (message.len == 0 and status >= 200 and status < 300 and data.len <= limit) {
            if (resource.kind == .script and page_scripts.javascriptMime(mime) and std.unicode.utf8ValidateSlice(data) and std.mem.indexOfScalar(u8, data, 0) == null) {
                const id = resource.node;
                self.removeResource(index);
                self.sendScript(.evaluate_script, id, data);
                return;
            }
            var entry: ?*http.Entry = null;
            if (resource.key) |id| {
                // Only anonymous subresources have keys. Never persist or
                // replay Set-Cookie, even on explicitly public responses.
                const valid = if (resource.kind == .css) nav.mimeIs(mime, "text/css") else nav.mimeIs(mime, "image/svg+xml") or image_source.validImage(mime, data);
                if (status == 200 and valid and (!cookies or headers.isPublic())) {
                    entry = self.cache.store(allocator, id, headers, resource.sent, http.now(), mime, data);
                } else self.cache.discard(id);
            }
            installResource(page, resource, mime, data, entry);
        }
        self.removeResource(index);
        self.cache.trim();
        if (!page.static() and page.dirty) self.reflow(nav.fragment(self.history.current().?) != null);
        self.nextResource();
    }

    fn installResource(page: *Page, resource: *const Resource, mime: []const u8, data: []const u8, entry: ?*http.Entry) void {
        if (data.len > Resource.limit(resource.kind)) return;
        for (0..resource.copies.items.len + 1) |i| {
            const target = if (i == 0) Target{ .node = resource.node, .background = resource.background } else resource.copies.items[i - 1];
            switch (resource.kind) {
                .script => {},
                .css => if (nav.mimeIs(mime, "text/css") and data.len <= nav.max_page_css - page.stylesheet_bytes) {
                    page.stylesheet_bytes += data.len;
                    page.installSheet(target.node, data, resource.url, entry) catch continue;
                    page.dirty = true;
                },
                .image => {
                    if (nav.mimeIs(mime, "image/svg+xml")) {
                        const vector = (html.vectorImage(page.arena.allocator(), data) catch null) orelse continue;
                        if (target.background) |bg| bg.vector = vector else page.doc.nodes.items[target.node].vector = vector;
                        page.dirty = true;
                    } else if (target.background == null and image_source.validImage(mime, data)) {
                        page.dirty = page.decodeImage(target.node, data) or page.dirty;
                    }
                },
            }
        }
    }

    fn reflow(self: *Browser, scroll_to_anchor: bool) void {
        const page = self.page orelse return;
        page.reflow(self.width) catch {
            self.state("Could not lay out the document.");
            return;
        };
        if (self.metrics.styled_ms == null) self.metrics.styled_ms = ticks() - self.metrics.start;
        const position = if (scroll_to_anchor) page.scrollTo(self.history.current().?) else -1;
        platform_redraw(page.layout.width, page.layout.height, position);
        if (self.focused_field) |id| {
            if (page.layout.fieldRect(id)) |rect| {
                platform_form_position(rect);
            } else {
                self.blurField();
            }
        }
    }

    fn blurField(self: *Browser) void {
        const id = self.focused_field orelse return;
        self.focused_field = null;
        if (self.page) |page| {
            if (page.doc.get(id).control.?.kind.editable()) platform_form_close();
            platform_redraw(page.layout.width, page.layout.height, -1);
        }
    }

    fn focusField(self: *Browser, id: NodeId, reveal: bool) void {
        const page = self.page orelse return;
        const rect = page.layout.fieldRect(id) orelse return;
        if (reveal) platform_form_reveal(rect);
        if (self.focused_field == id) return;
        self.blurField();
        self.focused_field = id;
        const field = page.doc.get(id).control.?;
        if (field.kind.editable()) {
            const value = allocator.dupeSentinel(u8, field.value(), 0) catch return;
            defer allocator.free(value);
            const hint = allocator.dupeSentinel(u8, field.placeholder, 0) catch return;
            defer allocator.free(hint);
            const kind: c_int = switch (field.kind) {
                .password => 2,
                .multiline => 3,
                else => 1,
            };
            platform_form_open(id, rect, kind, value, hint, field.read_only);
        } else {
            platform_form_page_focus();
        }
        platform_redraw(page.layout.width, page.layout.height, -1);
    }

    fn activateField(self: *Browser, id: NodeId, reveal: bool) void {
        const page = self.page orelse return;
        const field = page.doc.get(id).control.?;
        if (forms.disabled(&page.doc, id) or page.layout.fieldRect(id) == null) return;
        self.focusField(id, reveal);
        switch (field.kind) {
            .checkbox => field.checked = !field.checked,
            .radio => forms.setRadio(&page.doc, id),
            .select => self.chooseOption(page, id),
            .submit => if (forms.owner(&page.doc, id)) |form| self.submitForm(form, id),
            .reset => if (forms.owner(&page.doc, id)) |form| {
                forms.reset(&page.doc, allocator, form) catch self.state("Could not finish resetting the form.");
            },
            else => {},
        }
        if (self.page == page) platform_redraw(page.layout.width, page.layout.height, -1);
    }

    fn chooseOption(self: *Browser, page: *Page, id: NodeId) void {
        const rect = page.layout.fieldRect(id) orelse return;
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const storage = scratch.allocator();
        var choices: std.ArrayList(FormChoice) = .empty;
        var ids: std.ArrayList(NodeId) = .empty;
        var options = forms.optionsFor(&page.doc, id);
        while (options.next()) |option| {
            const label = forms.optionText(&page.doc, storage, option, .label) catch return;
            const title = storage.dupeSentinel(u8, label, 0) catch return;
            choices.append(storage, .{ .title = title, .disabled = forms.disabled(&page.doc, option) }) catch return;
            ids.append(storage, option) catch return;
        }
        if (ids.items.len == 0) return;
        const generation = self.page_generation;
        const choice = platform_form_choose(rect, choices.items.ptr, choices.items.len);
        if (self.page_generation != generation or choice == 0 or choice > ids.items.len) return;
        const option = ids.items[choice - 1];
        if (!forms.disabled(&page.doc, option)) page.doc.get(id).control.?.selection = option;
    }

    fn canonicalImageSearch(self: *Browser, url: []const u8, action: nav.History.Action) void {
        const address = google_images.retryAddress(allocator, url) catch {
            self.state("Could not prepare the Google Images search.");
            return;
        };
        defer allocator.free(address);
        self.beginNavigation(address, action, null, .image_search);
    }

    fn follow(self: *Browser, from: []const u8, url: []const u8, body: ?[]const u8) void {
        if (body == null and google_images.searchAction(from, url)) {
            if (nav.sameOrigin(url, "https://www.google.com"))
                self.beginNavigation(url, .visit, null, .image_search)
            else
                self.canonicalImageSearch(url, .visit);
        } else self.beginNavigation(url, .visit, body, .link);
    }

    fn submitForm(self: *Browser, form: NodeId, submitter: ?NodeId) void {
        const page = self.page orelse return;
        if (self.pending != null and self.pending.?.body != null) {
            self.state("A form submission is already in progress.");
            return;
        }
        if (forms.missingRequired(&page.doc, form, submitter)) |required| {
            self.focusField(required, true);
            self.state("Fill in the required field before submitting.");
            return;
        }
        const base = self.history.current() orelse page.url;
        const submission = forms.request(allocator, &page.doc, base, form, submitter) catch |err| {
            self.state(switch (err) {
                error.UnsupportedMethod => "This form uses an unsupported submission method.",
                error.UnsupportedEncoding => "This form requires an unsupported upload format.",
                error.FormTooLarge => "The form data exceeds Stardust’s submission size limit.",
                error.ExpectedHttpsUrl, error.InvalidUrl => "This form requires a valid HTTPS destination.",
                else => "Could not prepare the form submission.",
            });
            return;
        };
        defer submission.deinit(allocator);
        self.follow(page.url, submission.url, submission.body);
    }

    fn cookieOrigin(self: *const Browser, url: []const u8) bool {
        const origin = self.script_origin orelse return self.inGoogleSearchSession(url);
        return nav.sameOrigin(origin, url);
    }

    fn requestCookie(self: *const Browser, url: []const u8, first_party: bool) ?[:0]u8 {
        if (!first_party or !self.cookieOrigin(url)) return null;
        return self.cookies.header(allocator, url) catch null;
    }

    fn send(self: *Browser, id: u64, url: []const u8, limit: usize, body: ?[]const u8, first_party: bool) bool {
        return self.sendConditional(id, url, limit, body, first_party, null);
    }

    fn sendConditional(self: *Browser, id: u64, url: []const u8, limit: usize, body: ?[]const u8, first_party: bool, stale: ?*http.Entry) bool {
        self.metrics.requests += 1;
        if (fixture_transport) return true;
        const target = allocator.dupeSentinel(u8, nav.withoutFragment(url), 0) catch return false;
        defer allocator.free(target);
        const cookie = self.requestCookie(url, first_party);
        defer if (cookie) |value| allocator.free(value);
        return platform_request(id, target, limit, if (body) |data| data.ptr else null, if (body) |data| data.len else 0, if (cookie) |value| value.ptr else null, if (stale != null and stale.?.etag.len > 0) stale.?.etag.ptr else null, if (stale != null and stale.?.modified.len > 0) stale.?.modified.ptr else null);
    }

    fn receiveCookies(self: *Browser, url: []const u8, headers: []const [*:0]const u8) void {
        if (!self.cookieOrigin(url)) return;
        for (headers) |header| {
            var remaining: []const u8 = std.mem.span(header);
            if (builtin.os.tag == .macos and self.inGoogleSearchSession(url)) {
                while (session_cookies.nextResponseCookie(&remaining)) |field| {
                    self.cookies.accept(allocator, url, field) catch {};
                }
            } else self.cookies.accept(allocator, url, remaining) catch {};
        }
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

    fn pumpScriptFetch(self: *Browser, page: *Page) void {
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
            self.failScript(page, "Could not prepare the JavaScript fetch response.");
            return;
        };
        self.sendScript(.fetch_result, result.id, message);
    }

    fn acceptScriptFetch(self: *Browser, page: *Page, status: c_uint, location: []const u8, data: []const u8, diagnostic: []const u8) void {
        const fetch = &page.script_fetches.items[0];
        if (diagnostic.len == 0 and nav.isRedirect(status) and location.len != 0 and fetch.request.?.redirect(self.nextId())) {
            if (nav.resolveScriptNavigation(allocator, fetch.url.?, location)) |target| {
                allocator.free(fetch.url.?);
                fetch.url = target;
                if (self.send(fetch.request.?.id, target, script_wire.max_fetch_body, null, true)) return;
            } else |_| {}
        }
        fetch.request = null;
        fetch.response = .{};
        if (diagnostic.len == 0 and !nav.isRedirect(status) and status >= 200 and status <= 599 and
            data.len <= script_wire.max_fetch_body and std.unicode.utf8ValidateSlice(data))
        {
            if (allocator.dupe(u8, data)) |body| {
                fetch.response = .{ .status = status, .body = body };
            } else |_| {}
        }
        self.pumpScriptFetch(page);
    }

    fn scheduleScriptTimer(self: *Browser, page: *Page, delay: ?u32) void {
        page.script_timer = null;
        if (page.policy == null or !page.scripts_ready or page.script_failed or page.script_job != null) return;
        if (self.google_startup_used and delay != null and
            @as(u64, delay.?) * std.time.ns_per_ms >= self.google_startup_deadline -| session_cookies.now())
        {
            self.failScript(page, "Google Images startup exceeded its time limit.");
            return;
        }
        const token = if (delay != null) self.nextId() else 0;
        if (!platform_script_schedule(self.page_generation, token, delay orelse 0)) {
            self.failScript(page, "Could not schedule a JavaScript timer.");
            return;
        }
        if (token != 0) page.script_timer = token;
    }

    fn requestScript(self: *Browser, command: script_wire.Command, node: NodeId) void {
        self.sendScript(command, node, "");
    }

    fn sendScript(self: *Browser, command: script_wire.Command, node: NodeId, payload: []const u8) void {
        const page = self.page orelse return;
        if (!page.scripts or page.script_failed or page.script_job != null) return;
        if (self.google_startup_used and session_cookies.now() >= self.google_startup_deadline) {
            self.failScript(page, "Google Images startup exceeded its time limit.");
            return;
        }
        var buffer: [script_wire.max_message]u8 = undefined;
        const message = if (page.policy != null and command != .load_page) message: {
            const url = self.history.current() orelse page.url;
            const entries = self.cookies.scriptCookies(allocator, url) catch {
                self.failScript(page, "Could not prepare the page cookie state.");
                return;
            };
            defer allocator.free(entries);
            break :message script_wire.encodeTask(&buffer, url, payload, entries) catch {
                self.failScript(page, "The JavaScript task exceeded its message limit.");
                return;
            };
        } else payload;
        const request = self.nextId();
        page.script_job = request;
        if (replaying_scripts) {
            if (command == .evaluate_inline) {
                std.debug.print("Inline script {d} ({d} bytes)\n", .{ page.next_script, page.doc.get(node).text.len });
            } else std.debug.print("Worker task {s}\n", .{@tagName(command)});
        }
        if (!platform_script_send(self.page_generation, request, @backingInt(command), node, message.ptr, message.len))
            self.failScript(page, "Could not start the sandboxed JavaScript worker.");
    }

    fn failScript(self: *Browser, page: *Page, problem: []const u8) void {
        platform_script_cancel();
        page.script_timer = null;
        page.clearScriptFetches();
        page.script_job = null;
        page.script_failed = true;
        if (page.script_diagnostic) |old| allocator.free(old);
        page.script_diagnostic = allocator.dupe(u8, problem) catch null;
        page.script_clicks.clearRetainingCapacity();
        self.state(problem);
        self.nextResource();
    }

    fn applyScript(self: *Browser, page: *Page, data: []const u8) !void {
        var temporary = std.heap.ArenaAllocator.init(allocator);
        defer temporary.deinit();
        const snapshot = try script_wire.decode(temporary.allocator(), data, page.script_node_count);
        if (replaying_scripts and snapshot.diagnostic.len != 0 and
            !std.mem.eql(u8, page.script_diagnostic orelse "", snapshot.diagnostic))
        {
            const brief = snapshot.diagnostic[0..@min(320, snapshot.diagnostic.len)];
            std.debug.print("Script exception: {f}\n", .{std.zig.fmtString(brief)});
        }
        if (snapshot.fetches.len > 0) {
            if (page.policy == null or !self.cookieOrigin(page.url)) return error.UnexpectedScriptFetch;
            try self.queueScriptFetches(page, snapshot.fetches);
        }
        const handlers = try allocator.dupe(u32, snapshot.handlers);
        errdefer allocator.free(handlers);
        const diagnosis = if (snapshot.diagnostic.len > 0) try allocator.dupe(u8, snapshot.diagnostic) else null;
        errdefer if (diagnosis) |message| allocator.free(message);
        const replacements = try temporary.allocator().alloc([]u8, snapshot.changes.len);
        var copied: usize = 0;
        errdefer for (replacements[0..copied]) |text| allocator.free(text);
        for (snapshot.changes, replacements) |change, *replacement| {
            replacement.* = try allocator.dupe(u8, change.text);
            copied += 1;
        }
        const previous = try temporary.allocator().alloc(?[]const u8, replacements.len);
        for (snapshot.changes, replacements, previous) |change, replacement, *old| {
            const node = &page.doc.nodes.items[change.node];
            old.* = node.replacement;
            node.replacement = replacement;
        }
        const first_new_node = page.doc.nodes.items.len;
        const first_new_image = page.doc.images.items.len;
        errdefer {
            var i = page.doc.nodes.items.len;
            while (i > first_new_node) {
                i -= 1;
                const parent = &page.doc.nodes.items[page.doc.nodes.items[i].parent.?];
                var previous_sibling: ?NodeId = null;
                var child = parent.first;
                while (child != null and child.? != i) : (child = page.doc.get(child.?).next) {
                    previous_sibling = child;
                }
                parent.last = previous_sibling;
                if (previous_sibling) |id| page.doc.nodes.items[id].next = null else parent.first = null;
            }
            page.doc.nodes.shrinkRetainingCapacity(first_new_node);
            page.doc.images.shrinkRetainingCapacity(first_new_image);
            i = previous.len;
            while (i > 0) {
                i -= 1;
                page.doc.nodes.items[snapshot.changes[i].node].replacement = previous[i];
            }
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
                const id = try page.doc.append(image.parent, .{
                    .tag = .img,
                    .name = "img",
                    .src = try storage.dupe(u8, url),
                    .alt = try storage.dupe(u8, image.alt),
                });
                try page.doc.images.append(storage, id);
            }
        }
        if (replacements.len != 0 or page.doc.nodes.items.len != first_new_node) {
            try page.reflow(self.width);
            for (previous) |text| if (text) |old| allocator.free(old);
            platform_redraw(page.layout.width, page.layout.height, -1);
        }
        allocator.free(page.script_handlers);
        page.script_handlers = handlers;
        if (page.script_diagnostic) |message| allocator.free(message);
        page.script_diagnostic = diagnosis;
        if (diagnosis) |message| self.state(message);
        if (page.policy != null and self.cookieOrigin(page.url)) {
            const url = self.history.current() orelse page.url;
            for (snapshot.cookie_writes) |write| self.cookies.acceptScriptAt(allocator, url, write.field, write.written_at) catch {};
            if (snapshot.navigation) |intent| {
                if (self.pending == null) {
                    if (nav.resolveScriptNavigation(allocator, url, intent.url)) |target| {
                        defer allocator.free(target);
                        if (!self.google_startup_used or self.isGoogleSearch(target))
                            self.beginNavigation(target, if (intent.replace) .replace else .visit, null, .script);
                    } else |_| {}
                }
            }
        }
        if (page.script_clicks.items.len > 0) self.requestScript(.click, page.script_clicks.orderedRemove(0));
        self.nextResource();
        self.pumpScriptFetch(page);
        self.scheduleScriptTimer(page, snapshot.timer_delay_ms);
    }

    fn targetAt(self: *const Browser, x: f32, y: f32) ?NodeId {
        const page = self.page orelse return null;
        const id = page.layout.hit(x, y) orelse return null;
        if (page.doc.get(id).control != null and !forms.disabled(&page.doc, id)) return id;
        if (forms.labeledControl(&page.doc, id)) |field| {
            if (!forms.disabled(&page.doc, field) and page.layout.fieldRect(field) != null) return id;
        }
        if (page.doc.get(id).tag == .a and page.doc.get(id).getAttribute("href") != null) return id;
        if (page.scripts and (page.policy == null or page.scripts_ready) and !page.script_failed and std.mem.indexOfScalar(u32, page.script_handlers, id) != null) return id;
        return null;
    }
};

var browser: Browser = .{};
var fixture_transport = false;
var replaying_scripts = false;

export fn browser_verification_generation() u64 {
    const page = browser.page orelse return 0;
    if (browser.pending != null or browser.google_query == null or !page.verification_widget) return 0;
    return browser.page_generation;
}

export fn browser_verification_target(generation: u64, address: [*:0]const u8, result: bool) bool {
    if (generation == 0 or generation != browser_verification_generation()) return false;
    const url = std.mem.span(address);
    return if (result) browser.isGoogleSearch(url) else google_images.verification(url);
}

export fn browser_verification_cookies(generation: u64, context: *anyopaque) void {
    if (builtin.os.tag != .macos or generation == 0 or generation != browser_verification_generation()) return;
    const current = session_cookies.now();
    for (browser.cookies.cookies.items) |cookie| {
        const remaining = if (cookie.expires_at) |deadline| (deadline -| current) / std.time.ns_per_s else 0;
        if (cookie.expires_at != null and remaining == 0) continue;
        var expiry: [48]u8 = undefined;
        const age = if (remaining != 0) std.fmt.bufPrint(&expiry, "; Max-Age={d}", .{remaining}) catch continue else "";
        const field = std.fmt.allocPrintSentinel(allocator, "{s}={s}; Secure; Path={s}{s}{s}", .{
            cookie.name, cookie.value, cookie.path, if (cookie.http_only) "; HttpOnly" else "", age,
        }, 0) catch continue;
        defer allocator.free(field);
        platform_verification_cookie(context, field.ptr);
    }
}

// Only the final HTML for this search enters the regular Zig renderer.
export fn browser_verification_result(generation: u64, address: [*:0]const u8, bytes: [*]const u8, length: usize, content_type: ?[*:0]const u8, csp: ?[*:0]const u8, cookies: ?[*]const [*:0]const u8, cookie_count: usize) void {
    if (!browser_verification_target(generation, address, true)) return;
    if (length == 0 or length > nav.max_document) {
        browser.state("Google returned an empty or oversized search document.");
        return;
    }
    const url = std.mem.span(address);
    const source = bytes[0..length];
    browser.pending = .{
        .url = allocator.dupe(u8, url) catch {
            browser.state("Could not allocate the search results.");
            return;
        },
        .first_party = true,
        .source = .browser,
        .action = .replace,
        .request = .{ .id = browser.nextId() },
    };
    // WebKit's isolated store is authoritative, including cookie deletions.
    // Validate fields independently through the normal HTTP cookie parser.
    browser.cookies.deinit(allocator);
    if (cookies) |fields| {
        for (fields[0..@min(cookie_count, 32)]) |field| {
            browser.cookies.accept(allocator, url, std.mem.span(field)) catch {};
        }
    }
    browser.verified_search_session = true;
    // The response after a user-completed challenge may itself need startup.
    // Give it the same single, policy-checked attempt as a fresh image search.
    browser.google_startup_used = false;
    browser.google_startup_deadline = 0;
    browser.acceptDocument(200, "", if (content_type) |header| std.mem.span(header) else "text/html", source, "", if (csp) |header| std.mem.span(header) else "");
}

fn measure(text: []const u8, font: Font) f32 {
    return platform_measure(text.ptr, text.len, NativeFont.from(font));
}

export fn browser_cache_path(path: [*:0]const u8) void {
    browser.cache.open(std.mem.span(path));
}

export fn browser_report() void {
    const m = browser.metrics;
    std.debug.print("document={d}ms styled={?d}ms first_paint={?d}ms elapsed={d}ms layout={d}ms layouts={d} requests={d} peak={d} cache_hits={d} revalidated={d} merged={d} received={d}B\n", .{
        m.document_ms, m.styled_ms, m.paint_ms, ticks() - m.start, m.layout_ms, m.layouts, m.requests, m.peak, m.hits, m.validated, m.merged, m.bytes,
    });
}

export fn browser_start() void {
    browser.navigate(demo_url, .visit);
}

export fn browser_shutdown() void {
    platform_script_cancel();
    browser.blurField();
    browser.clearPending();
    browser.clearResource();
    browser.cache.deinit(allocator);
    if (browser.page) |page| page.destroy();
    if (browser.script_origin) |origin| allocator.free(origin);
    browser.endGoogleSearch();
    browser.cookies.deinit(allocator);
    browser.history.deinit(allocator);
    browser = .{};
}

export fn browser_demo() void {
    browser.navigate(demo_url, .visit);
}

export fn browser_script_timer(generation: u64, token: u64) void {
    const page = browser.page orelse return;
    if (generation != browser.page_generation or page.script_timer != token) return;
    page.script_timer = null;
    if (page.scripts_ready and page.script_job == null) browser.requestScript(.timer_tick, 0);
}

export fn browser_script_reply(generation: u64, request: u64, bytes: ?[*]const u8, length: usize, problem: ?[*:0]const u8) void {
    const page = browser.page orelse return;
    if (generation != browser.page_generation or page.script_job != request) return;
    defer browser.finishIdleGoogleStartup();
    page.script_job = null;
    if (problem) |message| {
        browser.failScript(page, std.mem.span(message));
        return;
    }
    if (length > script_wire.max_message) {
        browser.failScript(page, "The JavaScript worker exceeded its message limit.");
        return;
    }
    const data = bytes orelse {
        browser.failScript(page, "The JavaScript worker returned no data.");
        return;
    };
    browser.applyScript(page, data[0..length]) catch browser.failScript(page, "The JavaScript worker returned invalid data.");
}

fn waitForScript(page: *const Page) bool {
    for (0..1800) |_| {
        if (page.script_job == null) return true;
        platform_script_pump();
    }
    return false;
}

export fn browser_check_jsc() bool {
    defer browser_shutdown();
    checkSandboxedScript() catch |err| {
        const diagnostic = if (browser.page) |page| page.script_diagnostic orelse "" else "";
        std.debug.print("Sandboxed JavaScript smoke test: {s} {s}\n", .{ @errorName(err), diagnostic });
        return false;
    };
    return true;
}

export fn browser_check_controlled_script() bool {
    checkControlledScript() catch |err| {
        const diagnostic = if (browser.page) |page| page.script_diagnostic orelse "" else "";
        std.debug.print("Controlled JavaScript smoke test: {s} {s}\n", .{ @errorName(err), diagnostic });
        return false;
    };
    checkGoogleSearchStartup() catch |err| {
        std.debug.print("Google Images startup smoke test: {s}\n", .{@errorName(err)});
        return false;
    };
    return true;
}

fn checkGoogleSearchStartup() !void {
    fixture_transport = true;
    defer fixture_transport = false;
    defer browser_shutdown();
    const csp = "script-src 'nonce-image' 'strict-dynamic' 'unsafe-eval'";
    const source = "<noscript><a href='/httpservice/retry/enablejs?test'>Enable JavaScript</a></noscript>" ++
        "<script nonce=image>document.cookie='startup=ready; Secure; Path=/';" ++
        "location.replace('/search?q=cats&tbm=isch&step=2')</script>";
    const url = "https://www.google.com/search?udm=2&q=cats";
    browser_address(url);
    browser_response_with_policy(browser.pending.?.request.id, 200, null, "text/html", source, source.len, null, csp);
    if (browser.page.?.scripts or !browser.page.?.google_search_notice) return error.UnrequestedPublicScript;

    try clickImageTab();
    browser_response_with_policy(browser.pending.?.request.id, 200, null, "text/html", source, source.len, null, csp);
    if (!browser.page.?.scripts or !waitForScript(browser.page.?)) return error.NoSearchStartup;
    const next = browser.pending orelse return error.NoGoogleFollowup;
    if (!std.mem.eql(u8, next.url, "https://www.google.com/search?q=cats&tbm=isch&step=2") or !next.first_party)
        return error.WrongGoogleFollowup;
    const cookie = browser.requestCookie(next.url, true) orelse return error.NoStartupCookie;
    defer allocator.free(cookie);
    if (!std.mem.eql(u8, cookie, "startup=ready") or browser.cookieOrigin("https://www.google.com/account")) return error.SearchCookieScope;
    // A successful result document may retain its noscript warning.
    complete(200, "text/html", "<title>cats - Google Images</title>" ++ source ++
        "<a href='/imgres?imgrefurl=https%3A%2F%2Fexample.org'><img src='https://encrypted-tbn0.gstatic.com/images?q=tbn:sample'></a>");
    if (browser.page.?.scripts or browser.page.?.google_search_notice or browser.google_query != null or
        browser.cookies.cookies.items.len != 0) return error.SearchSessionSurvivedResults;
    const image = browser.firstResource() orelse return error.NoSearchThumbnail;
    const png = @embedFile("fixtures/script-page/preview.png");
    browser_response(image.request.id, 200, null, "image/png", png, png.len, null);
    if (browser_probe_image_count() != 1) return error.NoSearchResultImage;

    browser_address("images cats");
    complete(200, "text/html", source);
    if (!browser.page.?.scripts or !waitForScript(browser.page.?) or browser.pending == null)
        return error.NoStartupWithoutPolicy;
    const check_url = "https://www.google.com/sorry/index?continue=fixture";
    browser_response(browser.pending.?.request.id, 302, check_url, null, null, 0, null);
    const verification = browser.pending orelse return error.VerificationRedirectDropped;
    if (!verification.first_party or !std.mem.eql(u8, verification.url, check_url)) return error.VerificationUrlChanged;
    const session = browser.requestCookie(verification.url, verification.first_party) orelse return error.VerificationSessionLost;
    defer allocator.free(session);
    if (!std.mem.eql(u8, session, "startup=ready")) return error.VerificationCookieChanged;
    complete(429, "text/html", "<title>Verification fixture</title><p>Continue your search</p>" ++
        "<script nonce=image>location.replace('/unexpected')</script>" ++
        "<form action='/sorry/continue' method=post><button id=next>Continue</button></form>");
    const page = browser.page orelse return error.VerificationPageMissing;
    if (page.scripts or page.google_search_notice or !std.mem.eql(u8, page.doc.title, "Verification fixture") or
        !std.mem.eql(u8, page.url, check_url)) return error.VerificationPageChanged;
    const button = page.doc.find("next") orelse return error.VerificationFormMissing;
    const rect = page.layout.fieldRect(button) orelse return error.VerificationFormHidden;
    browser_click(rect.x + 1, rect.y + 1);
    const submission = browser.pending orelse return error.VerificationFormNotSubmitted;
    if (!submission.first_party or submission.body == null or
        !std.mem.eql(u8, submission.url, "https://www.google.com/sorry/continue")) return error.VerificationFormChanged;
    browser_response(submission.request.id, 303, url, null, null, 0, null);
    const resumed = browser.pending orelse return error.NoResumedSearch;
    if (!resumed.first_party or resumed.body != null or !std.mem.eql(u8, resumed.url, url)) return error.WrongResumedSearch;
    complete(200, "text/html", "<title>Results</title><img src='https://encrypted-tbn0.gstatic.com/images?q=tbn:sample'>");
    const thumbnail = browser.firstResource() orelse return error.MissingResumedThumbnail;
    browser_response(thumbnail.request.id, 200, null, "image/png", png, png.len, null);
    if (browser_probe_image_count() != 1 or browser.google_query != null or browser.cookies.cookies.items.len != 0)
        return error.ResumedSearchDidNotFinish;

    // A user-verified response can contain a new startup with a different CSP.
    // It may use the new session but must not see an HttpOnly cookie.
    browser_address("images cats");
    browser_response(browser.pending.?.request.id, 302, "/sorry/index", null, null, 0, null);
    complete(429, "text/html", "<div class=g-recaptcha></div>");
    const verified = "<noscript><a href='/httpservice/retry/enablejs?x'></a></noscript>" ++
        "<script nonce=image>location.replace('/search?q=cats&udm=2&wrong=1')</script>" ++
        "<script nonce=fresh>if (document.cookie === 'visible=yes') location.replace('/search?q=cats&udm=2&ok=1')</script>";
    browser_verification_result(browser_verification_generation(), url, verified, verified.len, null, "script-src 'nonce-fresh' 'strict-dynamic' 'unsafe-eval'", &.{
        "visible=yes; Path=/; Secure", "session=protected; Path=/; Secure; HttpOnly",
    }, 2);
    if (!browser.page.?.scripts or !waitForScript(browser.page.?)) return error.MissingPostVerificationStartup;
    const followup = browser.pending orelse return error.NoPostVerificationRequest;
    if (!std.mem.endsWith(u8, followup.url, "&ok=1")) return error.WrongPostVerificationPolicy;
    const header = browser.requestCookie(followup.url, followup.first_party) orelse return error.NoVerifiedCookie;
    defer allocator.free(header);
    if (std.mem.indexOf(u8, header, "session=protected") == null) return error.LostVerifiedCookie;
    complete(200, "text/html", verified);
    if (browser.page.?.scripts or !browser.page.?.google_search_notice) return error.VerificationStartupRepeated;
}

export fn browser_replay_scripts(path: [*:0]const u8, data: [*]const u8, length: usize, csp: [*:0]const u8) bool {
    if (length == 0 or length > nav.max_document) return false;
    fixture_transport = true;
    replaying_scripts = true;
    defer {
        browser_shutdown();
        fixture_transport = false;
        replaying_scripts = false;
    }
    const origin = "https://127.0.0.1:8443";
    if (!browser_set_script_origin(origin)) return false;
    const url = nav.resolveScriptNavigation(allocator, origin ++ "/", std.mem.span(path)) catch {
        std.debug.print("Invalid path for the loopback fixture origin.\n", .{});
        return false;
    };
    defer allocator.free(url);
    browser.navigate(url, .visit);
    const initial = browser.pending orelse return false;
    browser_response_with_policy(initial.request.id, 200, null, "text/html", data, length, null, csp);
    const page = browser.page orelse return false;
    if (!page.scripts) {
        std.debug.print("Document policy disabled script execution.\n", .{});
        return false;
    }
    const clock = std.Io.Clock.awake;
    const io = std.Io.Threaded.global_single_threaded.io();
    const deadline = clock.now(io).nanoseconds + 10 * std.time.ns_per_s;
    while (clock.now(io).nanoseconds < deadline) {
        if (page.script_failed) {
            std.debug.print("Worker failed: {s}\n", .{page.script_diagnostic orelse "unknown error"});
            return false;
        }
        if (browser.pending != null or browser.firstResource() != null or
            (page.script_fetches.items.len > 0 and page.script_fetches.items[0].request != null))
        {
            const target, const kind: []const u8 = if (browser.pending) |pending|
                .{ pending.url, "navigation" }
            else if (browser.firstResource()) |resource|
                .{ resource.url, @tagName(resource.kind) }
            else
                .{ page.script_fetches.items[0].url.?, "fetch" };
            const request_uri = nav.checked(target) catch return false;
            std.debug.print("Offline replay stopped at an outbound {s} request for path {f}.\n", .{
                kind, std.zig.fmtString(request_uri.path.percent_encoded),
            });
            return false;
        }
        if (page.scripts_ready and page.script_job == null and page.script_timer == null) {
            std.debug.print("Offline document is idle.\n", .{});
            return page.script_diagnostic == null;
        }
        platform_script_pump();
    }
    std.debug.print("Offline replay reached its time limit.\n", .{});
    return false;
}

fn checkControlledScript() !void {
    fixture_transport = true;
    defer fixture_transport = false;
    defer browser_shutdown();

    const origin = "https://127.0.0.1:8443";
    const document_url = origin ++ "/index.html?q=cats#preview";
    const fixture = @embedFile("fixtures/script-page/index.html");
    const head_start = comptime std.mem.indexOf(u8, fixture, "<head>").? + "<head>".len;
    const head_end = comptime std.mem.indexOf(u8, fixture, "</head>").?;
    const body_end = comptime blk: {
        @setEvalBranchQuota(4096);
        break :blk std.mem.indexOf(u8, fixture, "</body>").?;
    };
    const padding: [96 * 1024]u8 = @splat(' ');
    const source = fixture[0..head_start] ++
        "<script nonce='fixtureNonce'>/*" ++ padding ++ "*/" ++
        "if (document.currentScript !== document.querySelector('script[nonce]')) throw Error('Incorrect inline script');" ++
        "if (document.readyState !== 'loading') throw Error('Wrong initial ready state');" ++
        "if (window !== self || window.location !== document.location || location.href !== '" ++ document_url ++ "' || " ++
        "document.URL !== location.href || location.origin !== '" ++ origin ++ "' || location.host !== '127.0.0.1:8443' || " ++
        "location.hostname !== '127.0.0.1' || location.port !== '8443' || location.protocol !== 'https:' || " ++
        "location.pathname !== '/index.html' || location.search !== '?q=cats' || location.hash !== '#preview') " ++
        "throw Error('Wrong document location');" ++
        "if (document.cookie !== 'visible=old') throw Error('Wrong initial script cookie');" ++
        "document.cookie = 'visible=local; Secure; Path=/';" ++
        "document.cookie = 'sid=overwrite; Secure; Path=/';" ++
        "document.cookie = 'forged=value; HttpOnly; Path=/';" ++
        "if (document.cookie !== 'visible=local') throw Error('Wrong immediate script cookie');" ++
        "globalThis.startup = 'authorized'; globalThis.lifecycle = [];" ++
        "const removed = () => { throw Error('Removed listener ran'); };" ++
        "document.addEventListener('DOMContentLoaded', removed); document.removeEventListener('DOMContentLoaded', removed);" ++
        "document.addEventListener('readystatechange', () => lifecycle.push(document.readyState));" ++
        "document.addEventListener('DOMContentLoaded', (event) => {" ++
        " if (event.type !== 'DOMContentLoaded' || event.target !== document) throw Error('Wrong document event');" ++
        " lifecycle.push(event.type); document.getElementById('status').textContent = startup + ' | ' + lifecycle.join(','); });" ++
        "</script>" ++
        "<script defer src='/deferred.js' type='application/javascript'></script>" ++
        "<script async defer src='/async-unsupported.js'></script>" ++
        fixture[head_start..head_end] ++
        "<link rel=stylesheet href='/compat.css'>" ++
        "<script src='/leave-origin.js'></script><script src='/not-js'></script>" ++
        "<script nonce='invalidNonce'>startup = 'wrong nonce';</script>" ++
        "<script nonce='fixtureNonce' src=''>startup = 'empty src ran inline';</script>" ++
        "<script>startup = 'missing nonce';</script>" ++ fixture[head_end..body_end] ++
        "<p id=timer-result>Waiting for timer.</p>" ++
        "<section><button type=button id=nav-fragment>Fragment</button>" ++
        "<button type=button id=nav-external>External</button>" ++
        "<button type=button id=nav-replace>Replace</button>" ++
        "<p id=compat></p><p id=interval></p><p id=fetch-result></p><p id=fetch-denied></p><p id=fetch-redirect></p></section>" ++ fixture[body_end..];
    if (!browser_set_script_origin(origin)) return error.BadFixtureOrigin;

    browser_address(document_url);
    browser_response_with_policy(browser.pending.?.request.id, 200, null, "text/html", source, source.len, null, "script-src 'none'; style-src 'none'");
    if (browser.page.?.scripts or browser.firstResource() != null) return error.CspAllowedScript;
    browser_address(origin ++ "/meta.html");
    const meta = "<meta http-equiv='Content&#45;Security-Policy' content=\"script-src 'none'\">" ++ source;
    complete(200, "text/html", meta);
    if (browser.page.?.scripts or browser.firstResource() != null) return error.MetaCspAllowedScript;

    browser_address(document_url);
    browser_response_with_headers(browser.pending.?.request.id, 200, null, "text/html", source, source.len, null, "default-src 'none'; script-src 'self' 'nonce-fixtureNonce'; style-src 'self'; img-src 'self'; connect-src 'self'; base-uri 'none'", &.{ "visible=old; Secure; Path=/", "sid=protected; Secure; HttpOnly; Path=/" }, 2);
    const page = browser.page orelse return error.NoControlledPage;
    if (!page.scripts or page.script_job == null or !waitForScript(page) or page.script_failed) return error.PageLoadFailed;
    const status = page.doc.find("status") orelse return error.NoStatus;
    if (page.doc.get(status).replacement != null) return error.InlineScriptRan;
    const script = browser.firstResource() orelse return error.NoScriptRequest;
    if (script.kind != .script or !std.mem.eql(u8, script.url, origin ++ "/app.js")) return error.IncorrectScriptRequest;
    browser_response(script.request.id, 302, "/scripts/app.js", null, null, 0, null);
    const redirected = browser.firstResource() orelse return error.NoRedirectedScript;
    if (!std.mem.eql(u8, redirected.url, origin ++ "/scripts/app.js")) return error.ScriptRedirectWrong;
    const code = "if (document.currentScript !== document.querySelector('script[src=\"app.js\"]')) throw Error('Incorrect external script');" ++
        "if (globalThis.startup !== 'authorized') throw new Error('Incorrect inline script order');" ++
        "globalThis.startup += ' before external script';" ++ @embedFile("fixtures/script-page/app.js") ++
        @embedFile("fixtures/script-page/compat.js") ++
        "if (document.cookie !== 'visible=local') throw Error('Script cookie was not synchronized');" ++
        "document.addEventListener('DOMContentLoaded', () => {" ++
        "  const result = document.getElementById('fetch-result');" ++
        "  fetch('/api/cats', {method:'GET'}).then(async response => {" ++
        "    if (response.ok || response.status !== 404 || response.bodyUsed || " ++
        "        response.url !== '" ++ origin ++ "/api/result') throw Error('wrong fetch metadata');" ++
        "    const data = await response.json();" ++
        "    let consumed = false; try { await response.text(); } catch (_) { consumed = true; }" ++
        "    if (!response.bodyUsed || !consumed) throw Error('fetch body was reusable');" ++
        "    result.textContent = data.name;" ++
        "  }).catch(error => { result.textContent = String(error); });" ++
        "  fetch('https://example.org/forbidden').then(" ++
        "    () => { document.getElementById('fetch-denied').textContent = 'unexpected response'; }," ++
        "    error => { document.getElementById('fetch-denied').textContent = error.name; });" ++
        "  fetch('/api/redirect').then(" ++
        "    () => { document.getElementById('fetch-redirect').textContent = 'unexpected response'; }," ++
        "    error => { document.getElementById('fetch-redirect').textContent = error.name; });" ++
        "});" ++
        "document.getElementById('nav-fragment').addEventListener('click', () => { window.location = '#timer-result'; });" ++
        "document.getElementById('nav-external').addEventListener('click', () => { location.assign('https://example.org/outside'); });" ++
        "document.getElementById('nav-replace').addEventListener('click', () => {" ++
        "  if (location.hash !== '#timer-result') throw Error('Location fragment was not synchronized');" ++
        "  document.cookie = 'nav=applied; Path=/; Secure';" ++
        "  location.replace('/second?q=next');" ++
        "});" ++
        "if (document.nodeType !== 9 || document.title !== 'Stardust image fixture' || " ++
        "document.documentElement.localName !== 'html' || document.head.tagName !== 'HEAD' || " ++
        "button.parentNode !== document.body || button.ownerDocument !== document || " ++
        "button.getAttribute('TYPE') !== 'button' || button.getAttribute('missing') !== null || !button.hasAttribute('id') || " ++
        "button.nextElementSibling !== document.getElementById('status') || " ++
        "document.getElementById('status').previousElementSibling !== button || " ++
        "button.firstChild.nodeType !== 3 || document.body.children.length !== 7) throw Error('DOM bridge mismatch');" ++
        "const inlineScript = document.head.children[0];" ++
        "if (inlineScript.getAttribute('nonce') !== '') throw Error('Nonce exposed');" ++
        "const cancelled = setTimeout(() => { throw Error('Cancelled timer ran'); }, 0);" ++
        "clearTimeout(cancelled);" ++
        "const timerTrace = [];" ++
        "setTimeout(() => { timerTrace.push('first'); }, 0);" ++
        "setTimeout(function(value) { if (this !== window) throw Error('Wrong timer receiver'); timerTrace.push(value);" ++
        "  setTimeout(() => { document.getElementById('timer-result').textContent = timerTrace.join(','); }, 0);" ++
        "}, 250, 'second');" ++
        "const rejected = document.createElement('img');" ++
        "rejected.src = 'https://example.org/x.png'; preview.appendChild(rejected);";
    browser_response(redirected.request.id, 200, null, "text/javascript; charset=UTF-8", code, code.len, null);
    if (page.script_job == null or !waitForScript(page) or page.script_failed) return error.ScriptExecutionFailed;

    const outbound = browser.firstResource() orelse return error.NoCrossOriginScriptFixture;
    browser_response(outbound.request.id, 302, "https://example.org/elsewhere.js", null, null, 0, null);
    const non_script = browser.firstResource() orelse return error.NoMimeFixture;
    if (!std.mem.eql(u8, non_script.url, origin ++ "/not-js")) return error.CrossOriginRedirectFollowed;
    const unexpected = "document.getElementById('status').textContent='Wrong MIME ran';";
    browser_response(non_script.request.id, 200, null, "text/plain", unexpected, unexpected.len, null);
    if (!waitForScript(page) or page.scripts_ready or page.script_failed or page.script_diagnostic != null)
        return error.IncorrectDeferredSequence;
    const deferred = browser.firstResource() orelse return error.NoDeferredScript;
    if (deferred.kind != .script or !std.mem.eql(u8, deferred.url, origin ++ "/deferred.js")) return error.WrongDeferredScript;
    const deferred_code =
        "if (document.readyState !== 'interactive' || lifecycle.join(',') !== 'interactive' || " ++
        "document.currentScript !== document.querySelector('script[defer]')) throw Error('Incorrect deferred state');" ++
        "lifecycle.push('deferred');";
    browser_response(deferred.request.id, 200, null, "application/javascript", deferred_code, deferred_code.len, null);
    if (page.script_job == null or !waitForScript(page) or !page.scripts_ready or page.script_failed or page.script_diagnostic != null)
        return error.ScriptSequenceFailed;
    if (!std.mem.eql(u8, page.doc.get(status).replacement orelse "", "authorized before external script | interactive,deferred,DOMContentLoaded"))
        return error.IncorrectDocumentLifecycle;
    const compat = page.doc.find("compat") orelse return error.MissingCompatibilityFixture;
    const style = browser.firstResource() orelse return error.NoPendingStylesheet;
    if (style.kind != .css or page.script_load_sent or !std.mem.eql(u8, page.doc.get(compat).replacement orelse "", "interactive"))
        return error.LoadBeforeStylesheet;
    const sheet = "section { display: block }";
    browser_response(style.request.id, 200, null, "text/css", sheet, sheet.len, null);
    if (!page.script_load_sent or !waitForScript(page) or page.script_failed or page.script_diagnostic != null or
        !std.mem.eql(u8, page.doc.get(compat).replacement orelse "", "loaded")) return error.IncorrectWindowLoad;

    try checkControlledFetch(page, origin);

    if (page.script_timer) |timer| {
        browser_script_timer(browser.page_generation - 1, timer);
        browser_script_timer(browser.page_generation, timer + 1);
        if (page.script_timer != timer or page.script_job != null) return error.StaleTimerDispatched;
    }
    const interval_result = page.doc.find("interval") orelse return error.NoIntervalResult;
    const timer_result = page.doc.find("timer-result") orelse return error.NoTimerResult;
    for (0..1800) |_| {
        if (page.script_failed or page.script_diagnostic != null) return error.TimerFailed;
        if (std.mem.eql(u8, page.doc.get(timer_result).replacement orelse "", "first,second") and
            std.mem.eql(u8, page.doc.get(interval_result).replacement orelse "", "interval complete")) break;
        platform_script_pump();
    } else return error.TimersDidNotRun;
    if (page.script_timer != null or page.script_job != null) return error.TimerQueueNotCleared;

    try clickControlledButton(page, "show-image");
    if (!std.mem.eql(u8, page.doc.get(compat).replacement orelse "", "click bubbled")) return error.ClickDidNotBubble;
    if (!std.mem.eql(u8, page.doc.get(status).replacement orelse "", "Image added.")) return error.NoClickMutation;
    const preview = page.doc.find("preview") orelse return error.NoPreview;
    if (page.doc.images.items.len != 1 or page.doc.get(preview).first != page.doc.images.items[0]) return error.IncorrectImageMutation;
    const image_request = browser.firstResource() orelse return error.NoImageRequest;
    if (image_request.kind != .image or !std.mem.eql(u8, image_request.url, origin ++ "/preview.png")) return error.ImageRequestWrong;
    const png = @embedFile("fixtures/script-page/preview.png");
    browser_response(image_request.request.id, 200, null, "image/png", png, png.len, null);
    const image = page.doc.get(page.doc.images.items[0]).image orelse return error.NoDecodedImage;
    if (image.width != 160 or image.height != 96) return error.WrongImageSize;
    for (page.layout.commands.items) |command| {
        if (command.content == .image and command.content.image == image.handle) break;
    } else return error.NoImagePaintCommand;

    const cookie = browser.requestCookie(document_url, true) orelse return error.NoHostCookie;
    defer allocator.free(cookie);
    if (!std.mem.eql(u8, cookie, "visible=local; sid=protected")) return error.HostCookieStateWrong;

    try clickControlledButton(page, "nav-external");
    if (browser.pending != null or browser.page != page) return error.ExternalScriptNavigationStarted;

    try clickControlledButton(page, "nav-fragment");
    if (browser.pending != null or browser.page != page or
        !std.mem.eql(u8, browser.history.current().?, origin ++ "/index.html?q=cats#timer-result"))
        return error.FragmentScriptNavigationWrong;

    const history_size = browser.history.entries.items.len;
    const previous = browser.history.step(false) orelse return error.PreviousFixtureEntryMissing;
    try clickControlledButton(page, "nav-replace");
    const attempted = browser.pending orelse return error.NoScriptNavigation;
    if (attempted.action != .replace or attempted.source != .script or
        !std.mem.eql(u8, attempted.url, origin ++ "/second?q=next")) return error.WrongScriptNavigation;
    const outgoing = browser.requestCookie(attempted.url, attempted.first_party) orelse return error.NoNavigationCookie;
    defer allocator.free(outgoing);
    if (!std.mem.eql(u8, outgoing, "visible=local; sid=protected; nav=applied")) return error.CookieWriteAfterNavigation;
    browser_response(attempted.request.id, 302, "https://example.org/outside", null, null, 0, null);
    if (browser.pending != null or browser.page != page) return error.ScriptNavigationFollowedExternalRedirect;

    try clickControlledButton(page, "nav-replace");
    const final =
        "<!doctype html><html><head><title>Same-origin destination</title>" ++
        "<script nonce='startup'>" ++
        "if (window.navigator !== navigator || navigator.cookieEnabled !== true) throw Error('Navigator unavailable');" ++
        "const start = performance.now();" ++
        "if (!Number.isFinite(start) || start < 0 || window.btoa('cats') !== 'Y2F0cw==' || " ++
        "    window.btoa('\\xff') !== '/w==' || window.btoa('') !== '') throw Error('Startup API mismatch');" ++
        "let rejected = false; try { window.btoa('\\u0100'); } catch (error) { rejected = error.name === 'InvalidCharacterError'; }" ++
        "if (!rejected) throw Error('btoa accepted a non-Latin-1 value');" ++
        "document.cookie = 'startup=cat; Max-Age=60; Path=/; Secure';" ++
        "if (!document.cookie.includes('startup=cat')) throw Error('Max-Age cookie missing');" ++
        "document.addEventListener('DOMContentLoaded', () => {" ++
        "  if (performance.now() < start || globalThis.unexpected) throw Error('Invalid startup state');" ++
        "  if (!document.cookie.includes('startup=cat')) throw Error('Max-Age cookie projection missing');" ++
        "  setTimeout(() => { if (performance.now() <= start) throw Error('Clock did not advance');" ++
        "    document.getElementById('result').textContent = 'Startup complete'; }, 20); });" ++
        "</script><script>globalThis.unexpected = true;</script><script src='/unexpected.js'></script>" ++
        "</head><body><p id='result'>Waiting for startup.</p></body></html>";
    browser_response_with_policy(browser.pending.?.request.id, 200, null, "text/html", final, final.len, null, "object-src 'none'; base-uri 'self'; script-src 'nonce-startup' 'strict-dynamic' 'report-sample' " ++
        "'unsafe-eval' 'unsafe-inline' https: http:; report-uri https://example.org/report");
    if (browser.pending != null or browser.page == page or browser.history.entries.items.len != history_size or
        browser.history.step(false) != previous or !std.mem.eql(u8, browser.history.current().?, origin ++ "/second?q=next"))
        return error.ScriptReplacementHistoryWrong;

    const startup = browser.page orelse return error.NoStrictDynamicPage;
    if (!startup.scripts or !waitForScript(startup) or startup.script_failed or startup.script_diagnostic != null or
        !startup.scripts_ready or browser.firstResource() != null)
        return error.StrictDynamicStartupFailed;
    const result = startup.doc.find("result") orelse return error.NoStartupResult;
    for (0..1800) |_| {
        if (startup.script_failed or startup.script_diagnostic != null) return error.StrictDynamicTimerFailed;
        if (std.mem.eql(u8, startup.doc.get(result).replacement orelse "", "Startup complete")) break;
        platform_script_pump();
    } else return error.NoStartupCompletion;
}

fn checkControlledFetch(page: *const Page, comptime origin: []const u8) !void {
    if (page.script_fetches.items.len == 0) return error.NoBrokeredFetch;
    const first = page.script_fetches.items[0];
    if (first.request == null or !std.mem.eql(u8, first.url orelse "", origin ++ "/api/cats"))
        return error.BrokeredFetchNotStarted;
    browser_response(first.request.?.id, 302, "/api/result", null, null, 0, null);
    const redirected = page.script_fetches.items[0];
    if (redirected.request == null or !std.mem.eql(u8, redirected.url orelse "", origin ++ "/api/result"))
        return error.BrokeredFetchRedirectMissing;
    const body = "{\"name\":\"cats\"}";
    browser_response(redirected.request.?.id, 404, null, "application/json", body, body.len, null);

    for (0..1800) |_| {
        if (page.script_failed or page.script_diagnostic != null) return error.BrokeredFetchFailed;
        if (page.script_fetches.items.len > 0) {
            const fetch = page.script_fetches.items[0];
            if (fetch.request) |request| {
                if (!std.mem.eql(u8, fetch.url orelse "", origin ++ "/api/redirect"))
                    return error.BrokeredFetchFetchedForeignOrigin;
                browser_response(request.id, 302, "https://example.org/forbidden", null, null, 0, null);
                break;
            }
        }
        platform_script_pump();
    } else return error.BrokeredFetchRedirectNotStarted;
    const result = page.doc.find("fetch-result") orelse return error.NoFetchResultNode;
    const denied = page.doc.find("fetch-denied") orelse return error.NoFetchDeniedNode;
    const redirect = page.doc.find("fetch-redirect") orelse return error.NoFetchRedirectNode;
    for (0..1800) |_| {
        if (page.script_failed or page.script_diagnostic != null) return error.BrokeredFetchFailed;
        if (page.script_fetches.items.len == 0 and page.script_job == null) break;
        platform_script_pump();
    } else return error.BrokeredFetchDidNotSettle;
    if (!std.mem.eql(u8, page.doc.get(result).replacement orelse "", "cats") or
        !std.mem.eql(u8, page.doc.get(denied).replacement orelse "", "TypeError") or
        !std.mem.eql(u8, page.doc.get(redirect).replacement orelse "", "TypeError"))
        return error.BrokeredFetchPromiseWrong;
}

fn clickControlledButton(page: *const Page, name: []const u8) !void {
    const id = page.doc.find(name) orelse return error.NoFixtureButton;
    const rect = page.layout.fieldRect(id) orelse return error.NoFixtureButtonLayout;
    browser_click(rect.x + 1, rect.y + 1);
    if (page.script_job == null or !waitForScript(page) or page.script_failed or page.script_diagnostic != null)
        return error.FixtureClickFailed;
}

fn checkSandboxedScript() !void {
    browser_start();
    const page = browser.page orelse return error.NoDemo;
    if (!waitForScript(page)) return error.NoLoadReply;
    if (page.script_failed or page.script_diagnostic != null) return error.WorkerStartFailed;
    const button = page.doc.find("change") orelse return error.NoDemoButton;
    const result = page.doc.find("result") orelse return error.NoDemoResult;
    if (std.mem.indexOfScalar(u32, page.script_handlers, button) == null) return error.NoClickHandler;
    browser.requestScript(.click, button);
    if (!waitForScript(page) or page.script_failed) return error.ClickFailed;
    const text = page.doc.get(result).replacement orelse return error.NoDomUpdate;
    if (!std.mem.eql(u8, text, "JavaScriptCore updated this text (1).")) return error.IncorrectDomUpdate;
    browser.requestScript(.smoke_exception, 0);
    if (!waitForScript(page) or page.script_failed) return error.ExceptionReplyFailed;
    if (std.mem.indexOf(u8, page.script_diagnostic orelse "", "stardust smoke test") == null) return error.MissingException;
    const old_generation = browser.page_generation;
    browser.requestScript(.smoke_timeout, 0);
    if (!waitForScript(page) or !page.script_failed) return error.HungWorkerNotStopped;
    browser_demo();
    const fresh = browser.page orelse return error.NoReloadedDemo;
    const new_request = fresh.script_job orelse return error.NoRestartRequest;
    browser_script_reply(old_generation, new_request, null, 0, "Reply from the previous document.");
    if (fresh.script_job != new_request or fresh.script_failed) return error.StaleScriptReplyApplied;
    if (!waitForScript(fresh) or fresh.script_failed or
        std.mem.indexOfScalar(u32, fresh.script_handlers, button) == null) return error.WorkerDidNotRecover;
}

export fn browser_address(input: [*:0]const u8) void {
    const image_search = google_images.searchAddress(allocator, std.mem.span(input)) catch {
        browser.state("Enter a shorter Google Images query.");
        return;
    };
    if (image_search) |address| {
        defer allocator.free(address);
        browser.beginNavigation(address, .visit, null, .image_search);
        return;
    }
    const url = nav.address(allocator, std.mem.span(input)) catch {
        browser.state("Enter a valid HTTPS address.");
        return;
    };
    defer allocator.free(url);
    browser.navigate(url, .visit);
}

export fn browser_step(forward: bool) void {
    const index = browser.history.step(forward) orelse return;
    const entry = browser.history.entries.items[index];
    browser.beginNavigation(entry.url, .{ .traverse = index }, null, if (entry.image_search) .image_search else .browser);
}

fn sequenceTarget(forward: bool) ?[]const u8 {
    if (browser.pending != null) return null;
    const page = browser.page orelse return null;
    return if (forward) page.next_page else page.previous_page;
}

export fn browser_has_page_link(forward: bool) bool {
    return sequenceTarget(forward) != null;
}

export fn browser_follow_page_link(forward: bool) void {
    const url = sequenceTarget(forward) orelse return;
    browser.follow(browser.page.?.url, url, null);
}

export fn browser_reload() void {
    if (browser.pending != null and browser.pending.?.body != null) {
        browser.state("A form submission is already in progress.");
        return;
    }
    const url = if (browser.pending) |pending| pending.url else browser.history.current() orelse return;
    const action = if (browser.pending) |pending| pending.action else .reload;
    const search = if (browser.pending) |pending| pending.source == .image_search else browser.history.entries.items[browser.history.cursor].image_search;
    browser.beginNavigation(url, action, null, if (search) .image_search else .browser);
}

export fn browser_resize(width: f32) void {
    if (!std.math.isFinite(width) or width < 1 or @abs(browser.width - width) < 0.5) return;
    browser.width = width;
    if (browser.page) |page| {
        if (page.static()) {
            _ = page.prepareStyles(width);
            if (page.waiting_styles) {
                browser.nextResource();
                return;
            }
        }
    }
    browser.reflow(false);
    if (browser.page) |page| if (!page.scripts and page.policy == null) browser.nextResource();
}

export fn browser_interactive(x: f32, y: f32) bool {
    return browser.targetAt(x, y) != null;
}

// Copied by the native status view before the next pointer event.
var preview_buffer: [nav.max_url + 1]u8 = undefined;

export fn browser_link_at(x: f32, y: f32) ?[*:0]const u8 {
    const id = browser.targetAt(x, y) orelse return null;
    const page = browser.page.?;
    const node = page.doc.get(id);
    if (node.tag != .a or node.getAttribute("href") == null) return null;
    const base = page.doc.base_url orelse browser.history.current() orelse page.url;
    const target = if (std.mem.eql(u8, base, demo_url)) absolute: {
        _ = nav.checked(node.href) catch return null;
        break :absolute node.href;
    } else nav.resolve(allocator, base, node.href) catch return null;
    defer if (!std.mem.eql(u8, base, demo_url)) allocator.free(target);
    return (std.fmt.bufPrintSentinel(&preview_buffer, "{s}", .{target}, 0) catch return null).ptr;
}

export fn browser_click(x: f32, y: f32) void {
    const id = browser.targetAt(x, y) orelse {
        browser.blurField();
        return;
    };
    const page = browser.page.?;
    if (page.scripts and (page.policy == null or page.scripts_ready) and !page.script_failed and std.mem.indexOfScalar(u32, page.script_handlers, id) != null) {
        if (page.script_job == null) {
            browser.requestScript(.click, id);
        } else if (page.script_clicks.items.len < 32) {
            page.script_clicks.append(allocator, id) catch {};
        }
    }
    const node = page.doc.get(id);
    if (node.control != null) {
        browser.activateField(id, false);
        return;
    }
    if (forms.labeledControl(&page.doc, id)) |field| {
        browser.activateField(field, true);
        return;
    }
    browser.blurField();
    if (node.tag != .a or node.getAttribute("href") == null) return;
    if (page.google_search_notice and std.mem.eql(u8, node.href, google_images.retry_link)) {
        browser.canonicalImageSearch(page.url, .replace);
        return;
    }
    if (page.google_search_notice and std.mem.eql(u8, node.href, commons_images.fallback_link)) {
        const query = google_images.searchQuery(page.url) orelse return;
        const address = commons_images.address(allocator, query) catch {
            browser.state("Could not prepare the Wikimedia Commons search.");
            return;
        };
        defer allocator.free(address);
        browser.navigate(address, .visit);
        return;
    }
    const base = if (browser.history.current()) |current| current else page.url;
    const url = navigate: {
        if (std.mem.eql(u8, base, demo_url)) {
            if (nav.checked(node.href)) |_| break :navigate allocator.dupe(u8, node.href) catch return else |_| {}
            browser.state("This link requires an HTTPS address.");
            return;
        }
        break :navigate nav.resolve(allocator, page.doc.base_url orelse base, node.href) catch {
            browser.state("This link requires an HTTPS address.");
            return;
        };
    };
    defer allocator.free(url);
    browser.follow(page.url, url, null);
}

export fn browser_form_edit(id: u32, text: [*:0]const u8) void {
    if (browser.focused_field != id) return;
    const page = browser.page orelse return;
    const control = page.doc.get(id).control.?;
    forms.edit(control, allocator, std.mem.span(text)) catch browser.state("Could not store the form input.");
}

export fn browser_form_end(id: u32) void {
    if (browser.focused_field == id) browser.blurField();
}

export fn browser_form_key(key: c_int) bool {
    const page = browser.page orelse return false;
    const fields = page.layout.fields.items;
    if (key == 1 or key == 2) {
        if (fields.len == 0) return false;
        if (browser.focused_field) |id| {
            for (fields, 0..) |field, index| {
                if (field.node != id) continue;
                if ((key == 1 and index + 1 == fields.len) or (key == 2 and index == 0)) {
                    browser.blurField();
                    return false;
                }
                browser.focusField(fields[if (key == 1) index + 1 else index - 1].node, true);
                return true;
            }
        }
        browser.focusField(fields[if (key == 1) 0 else fields.len - 1].node, true);
        return true;
    }
    const id = browser.focused_field orelse return false;
    const field = page.doc.get(id).control.?;
    switch (key) {
        4 => {
            browser.blurField();
            platform_form_page_focus();
        },
        3 => if (field.kind.editable() and field.kind != .multiline) {
            const form = forms.owner(&page.doc, id) orelse return false;
            const submitter = forms.implicitSubmitter(&page.doc, form) catch return true;
            browser.submitForm(form, submitter);
        } else if (field.kind != .multiline) {
            browser.activateField(id, true);
        } else return false,
        5 => if (!field.kind.editable()) browser.activateField(id, true) else return false,
        else => return false,
    }
    return true;
}

fn drawField(canvas: ?*anyopaque, page: *const Page, rect: Rect, id: NodeId, font: Font, enabled: bool) void {
    const field = page.doc.get(id).control.?;
    const style = page.doc.cascade(id, browser.width);
    const focused = browser.focused_field == id;
    const outline: u32 = if (focused) 0xff2563eb else style.border_color orelse 0xffaab2be;
    const button = field.kind == .submit or field.kind == .reset or field.kind == .button;
    const background: u32 = if (!enabled) 0xffeaeef2 else style.background orelse if (button) @as(u32, 0xfff3f5f8) else 0xffffffff;
    const radius = if (style.radius) |r| r.resolve(font.size, rect.width) else if (field.kind == .radio) rect.width / 2 else 5;
    const thickness: f32 = if (focused) 2 else if (style.border_width) |b| b.resolve(font.size, rect.width) else 1;
    platform_box(canvas, rect, background, outline, thickness, radius);
    if (rect.width < 12) return;

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const storage = scratch.allocator();
    var hint = false;
    var mask: [128]u8 = @splat('*');
    const value: []const u8 = switch (field.kind) {
        .checkbox, .radio => if (!field.checked) "" else if (field.kind == .radio) "●" else "✓",
        .select => if (forms.selected(&page.doc, id)) |choice|
            forms.optionText(&page.doc, storage, choice, .label) catch ""
        else
            "",
        .button, .submit, .reset => forms.buttonText(&page.doc, storage, id, browser.width) catch "",
        .unsupported => "Unsupported control",
        .password => if (field.value().len != 0)
            mask[0..@min(mask.len, std.unicode.utf8CountCodepoints(field.value()) catch 0)]
        else hint_value: {
            hint = true;
            break :hint_value field.placeholder;
        },
        else => if (field.value().len != 0) field.value() else hint_value: {
            hint = true;
            break :hint_value field.placeholder;
        },
    };
    const color: u32 = if (hint or !enabled) 0xff616975 else if (style.inherit_color == true) font.color else style.color orelse 0xff20242a;
    const indicator: f32 = if (field.kind == .select) 18 else 0;
    const toggle = field.kind == .checkbox or field.kind == .radio;
    const padding: f32 = if (toggle) 2 else if (button) (rect.width - rendering.buttonLabelWidth(style, font, rect.width)) / 2 else 7;
    var line_start: usize = 0;
    var y = rect.y + (if (field.kind == .multiline) @as(f32, 3) else @max(0, (rect.height - font.size * 1.35) / 2));
    const line_height = font.size * 1.35;
    if (page.doc.get(id).tag == .button and font.wrap_text) {
        const label_space = rect.width - padding * 2;
        var lines = rendering.ButtonLines{ .remaining = value };
        var count: f32 = 0;
        while (lines.next(measure, font, label_space) != null) count += 1;
        y = rect.y + @max(0, (rect.height - count * line_height) / 2);
        lines.remaining = value;
        while (lines.next(measure, font, label_space)) |line| {
            if (y + line_height > rect.y + rect.height + 0.5) break;
            const width = measure(line, font);
            const x = rect.x + (rect.width - width) / 2;
            platform_text(canvas, .{ .x = x, .y = y, .width = width, .height = line_height }, line.ptr, line.len, NativeFont.from(font), color);
            y += line_height;
        }
        return;
    }
    while (line_start < value.len and y + line_height <= rect.y + rect.height + 0.5) {
        var end = @min(value.len, line_start + 256);
        if (field.kind == .multiline) {
            end = @min(end, std.mem.indexOfAnyPos(u8, value, line_start, "\r\n") orelse value.len);
        }
        const next_line = std.mem.indexOfScalarPos(u8, value, line_start, '\n') orelse value.len;
        while (end < value.len and end > line_start and value[end] & 0xc0 == 0x80) end -= 1;
        const available = rect.width - 2 * padding - indicator;
        while (end > line_start and measure(value[line_start..end], font) > available) {
            end -= 1;
            while (end > line_start and value[end] & 0xc0 == 0x80) end -= 1;
        }
        if (end > line_start) {
            const text = value[line_start..end];
            const width = measure(text, font);
            const x = if (button or toggle) rect.x + @max(padding, (rect.width - width) / 2) else rect.x + padding;
            platform_text(canvas, .{ .x = x, .y = y, .width = width, .height = line_height }, text.ptr, text.len, NativeFont.from(font), color);
        }
        if (field.kind != .multiline or next_line >= value.len) break;
        line_start = next_line + 1;
        y += line_height;
    }
    if (indicator > 0) {
        const marker = "▾";
        platform_text(canvas, .{ .x = rect.x + rect.width - 15, .y = y, .width = 12, .height = line_height }, marker, marker.len, NativeFont.from(font), color);
    }
}

export fn browser_paint(canvas: ?*anyopaque, top: f32, height: f32) void {
    const page = browser.page orelse return;
    if (page.waiting_styles) return;
    defer if (browser.metrics.paint_ms == null and browser.metrics.styled_ms != null and browser.pending == null) {
        browser.metrics.paint_ms = ticks() - browser.metrics.start;
    };
    if (page.layout.canvas != 0)
        platform_fill(canvas, .{ .x = 0, .y = top, .width = page.layout.width, .height = height }, page.layout.canvas);
    for (page.layout.commands.items) |command| {
        const rect = command.rect;
        if (rect.y + rect.height < top or rect.y > top + height) continue;
        const clip = command.needsClip();
        if (clip) platform_push_clip(canvas, command.visibleRect());
        defer if (clip) platform_pop_clip(canvas);
        switch (command.content) {
            .path => |path| platform_path(canvas, rect, path.segments.ptr, path.segments.len, path.fill),
            .box => |box| platform_box(canvas, rect, box.background, box.border, box.thickness, box.radius),
            .text => |run| {
                var ink = rect;
                ink.y += (rect.height - run.font.size * 1.2) / 2;
                platform_text(canvas, ink, run.value.ptr, run.value.len, NativeFont.from(run.font), run.font.color);
                if (run.font.underline)
                    platform_fill(canvas, .{ .x = rect.x, .y = ink.y + run.font.size + 1, .width = rect.width, .height = 1 }, run.font.color);
            },
            .image => |image| platform_image_draw(canvas, rect, image),
            .field => |field| drawField(canvas, page, rect, field.id, field.font, field.enabled),
        }
    }
}

export fn browser_set_script_origin(input: [*:0]const u8) bool {
    const origin = std.mem.span(input);
    page_scripts.checkOrigin(origin) catch return false;
    if (browser.script_origin != null) return false;
    browser.script_origin = allocator.dupe(u8, origin) catch return false;
    return true;
}

export fn browser_response(id: u64, status: c_uint, location: ?[*:0]const u8, mime: ?[*:0]const u8, data: ?[*]const u8, length: usize, message: ?[*:0]const u8) void {
    browser_response_with_policy(id, status, location, mime, data, length, message, null);
}

fn browser_response_with_policy(id: u64, status: c_uint, location: ?[*:0]const u8, mime: ?[*:0]const u8, data: ?[*]const u8, length: usize, message: ?[*:0]const u8, csp: ?[*:0]const u8) void {
    browser_response_with_headers(id, status, location, mime, data, length, message, csp, null, 0);
}

export fn browser_response_with_headers(id: u64, status: c_uint, location: ?[*:0]const u8, mime: ?[*:0]const u8, data: ?[*]const u8, length: usize, message: ?[*:0]const u8, csp: ?[*:0]const u8, set_cookies: ?[*]const [*:0]const u8, cookie_count: usize) void {
    browser_network_response(id, status, location, mime, data, length, message, csp, set_cookies, cookie_count, null);
}

export fn browser_network_response(id: u64, status: c_uint, location: ?[*:0]const u8, mime: ?[*:0]const u8, data: ?[*]const u8, length: usize, message: ?[*:0]const u8, csp: ?[*:0]const u8, set_cookies: ?[*]const [*:0]const u8, cookie_count: usize, cache_headers: ?*const http.Headers) void {
    const redirect = if (location) |pointer| std.mem.span(pointer) else "";
    const content_type = if (mime) |pointer| std.mem.span(pointer) else "";
    const bytes = if (data) |pointer| pointer[0..length] else "";
    const diagnostic = if (message) |pointer| std.mem.span(pointer) else "";
    const headers: []const [*:0]const u8 = if (set_cookies) |list|
        if (diagnostic.len == 0 and status >= 200 and status < 600 and cookie_count <= 32) list[0..cookie_count] else &.{}
    else
        &.{};
    if (browser.pending) |pending| {
        if (pending.request.matches(id)) {
            browser.metrics.bytes += bytes.len;
            if (pending.first_party) browser.receiveCookies(pending.url, headers);
            browser.acceptDocument(status, redirect, content_type, bytes, diagnostic, if (csp) |value| std.mem.span(value) else "");
            return;
        }
    }
    for (browser.resources[0..browser.active], 0..) |resource, index| {
        if (resource.request.matches(id)) {
            browser.metrics.bytes += bytes.len;
            if (resource.first_party) browser.receiveCookies(resource.url, headers);
            browser.acceptResource(index, status, redirect, content_type, bytes, diagnostic, if (cache_headers) |h| h.* else .{}, cookie_count != 0);
            return;
        }
    }
    if (browser.page) |page| {
        if (page.script_fetches.items.len == 0) return;
        const fetch = page.script_fetches.items[0];
        const request = fetch.request orelse return;
        if (request.matches(id)) {
            browser.receiveCookies(fetch.url.?, headers);
            browser.acceptScriptFetch(page, status, redirect, bytes, diagnostic);
        }
    }
}

// The native save panel copies this buffer synchronously before opening.
export fn browser_image_result_html(length: *usize) ?[*]const u8 {
    if (browser.pending != null) return null;
    const page = browser.page orelse return null;
    const source = page.result_source orelse return null;
    length.* = source.len;
    return source.ptr;
}

// Parse a saved result without running scripts or sending network requests.
// Never substitute fixture pixels for an unavailable remote image.
export fn browser_replay_images(address: [*:0]const u8, bytes: [*]const u8, length: usize) bool {
    if (length == 0 or length > nav.max_document) return false;
    const url = (google_images.searchAddress(allocator, std.mem.span(address)) catch return false) orelse return false;
    defer allocator.free(url);
    const decoded = html_encoding.decode(allocator, "text/html", bytes[0..length]) catch return false;
    defer allocator.free(decoded);
    fixture_transport = true;
    defer fixture_transport = false;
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

export fn browser_probe_image_count() c_int {
    if (browser.pending != null or browser.firstResource() != null) return -1;
    const page = browser.page orelse return 0;
    if (page.script_job != null or page.script_timer != null or page.script_fetches.items.len != 0) return -1;
    // A verification page can contain logos or illustrations of its own.
    if (google_images.verification(page.url)) return 0;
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

export fn browser_check_navigation() bool {
    checkAllNavigation() catch |err| {
        std.debug.print("Browser fixture failed: {s}\n", .{@errorName(err)});
        return false;
    };
    return true;
}

fn checkAllNavigation() !void {
    try checkNavigation();
    try checkStaticResources();
    try checkStylesheetBatch();
    try checkResourcePipeline();
    try checkCachedValidators();
    try checkVectorResources();
    try checkFormNavigation();
    try checkIconSubmit();
    try checkGoogleImages();
    try checkImageSources();
    try checkPagedImages(false);
    try checkPagedImages(true);
    try checkGoogleSearchActions();
    try checkCookieNavigation();
}

fn checkResourcePipeline() !void {
    fixture_transport = true;
    defer fixture_transport = false;
    defer browser_shutdown();
    const address = "https://example.org/story";
    const markup =
        \\<link rel=stylesheet href=/print.css media=print>
        \\<link rel=stylesheet href=/off.css disabled>
        \\<link rel=stylesheet href=/a.css><link rel=stylesheet href=/b.css>
        \\<link rel=stylesheet media="(max-width:500px)" href=/small.css>
        \\<div id=panel>Menu</div><img width=160 height=96 src=/pic.png>
        \\<img width=160 height=96 src=/pic.png><div id=end>End</div>
    ;
    browser_address(address);
    complete(200, "text/html", markup);
    if (browser.active != 3 or browser.metrics.merged != 1 or browser.metrics.layouts != 0) return error.PipelineStart;
    const first = browser.resources[0].request.id;
    const second = browser.resources[1].request.id;
    const image = browser.resources[2].request.id;
    // Reverse completion order must not change the cascade.
    const hide = "#panel{display:none}";
    const show = "#panel{display:block}";
    const headers = http.Headers{ .control = "public,max-age=3600", .etag = "\"fresh\"" };
    browser_network_response(second, 200, null, "text/css", hide, hide.len, null, null, &.{"ignored=x"}, 1, &headers);
    if (!browser.page.?.waiting_styles or browser.metrics.layouts != 0) return error.UnstyledPaint;
    browser_network_response(first, 200, null, "text/css", show, show.len, null, null, null, 0, &headers);
    const page = browser.page.?;
    if (page.waiting_styles or browser.metrics.layouts != 1 or page.layout.anchors.contains(page.doc.find("panel").?)) return error.StyleOrder;
    const end = page.doc.find("end").?;
    const before = page.layout.anchors.get(end) orelse return error.MissingAnchor;
    if (before < 96) return error.MissingReservedSize;
    const png = @embedFile("fixtures/script-page/preview.png");
    browser_network_response(image, 200, null, "image/png", png, png.len, null, null, null, 0, &headers);
    if (browser_probe_image_count() != 2 or page.layout.anchors.get(end).? != before) return error.ImageLayoutShift;
    browser_address("https://example.org/next");
    complete(200, "text/html", markup);
    if (browser.active != 0 or browser.metrics.hits != 4 or browser_probe_image_count() != 2 or browser.metrics.requests != 1) return error.WarmResources;
    browser_resize(390);
    const small = browser.firstResource() orelse return error.MissingMediaRequest;
    if (browser.active != 1 or !std.mem.endsWith(u8, small.url, "/small.css")) return error.UnexpectedMediaRequest;
    browser_response(small.request.id, 200, null, "text/css", show, show.len, null);
    if (!browser.page.?.layout.anchors.contains(browser.page.?.doc.find("panel").?)) return error.InactiveSmallSheet;
    browser_resize(960);
    if (browser.page.?.layout.anchors.contains(browser.page.?.doc.find("panel").?)) return error.ActiveSmallSheet;

    browser_reload();
    complete(200, "text/html", markup);
    if (browser.active != 3 or browser.resources[0].stale == null) return error.ReloadSkippedValidation;
    const old = browser.resources[1].request.id;
    browser_address("https://example.org/new");
    complete(200, "text/html", "<p id=safe>New</p>");
    browser_response(old, 200, null, "text/css", hide, hide.len, null);
    if (browser.active != 0 or browser.page.?.doc.find("safe") == null or browser.metrics.layouts != 1) return error.SupersededResource;
}

fn checkCachedValidators() !void {
    fixture_transport = true;
    defer fixture_transport = false;
    defer browser_shutdown();
    const markup = "<link rel=stylesheet href=/theme.css><p id=panel>Menu</p>";
    const hide = "#panel{display:none}";
    browser_address("https://example.org/first");
    complete(200, "text/html", markup);
    const request = browser.firstResource() orelse return error.MissingStyle;
    browser_network_response(request.request.id, 200, null, "text/css", hide, hide.len, null, null, null, 0, &.{
        .control = "no-cache",
        .etag = "\"v1\"",
        .modified = "Wed, 21 Oct 2015 07:28:00 GMT",
    });
    browser_address("https://example.org/second");
    complete(200, "text/html", markup);
    const validation = browser.firstResource() orelse return error.SkippedRevalidation;
    const stale = validation.stale orelse return error.LostValidator;
    if (!std.mem.eql(u8, stale.etag, "\"v1\"") or stale.modified.len == 0) return error.BadValidators;
    browser_network_response(validation.request.id, 304, null, null, null, 0, null, null, null, 0, &.{ .control = "max-age=300" });
    if (browser.metrics.validated != 1 or browser.page.?.layout.anchors.contains(browser.page.?.doc.find("panel").?)) return error.LostCachedStyle;
    browser_address("https://example.org/third");
    complete(200, "text/html", markup);
    if (browser.active != 0 or browser.metrics.hits != 1) return error.LostFreshness;
    browser_reload();
    complete(200, "text/html", markup);
    browser_response(browser.firstResource().?.request.id, 302, "/another.css", null, null, 0, null);
    const redirected = browser.firstResource() orelse return error.ExpectedRedirect;
    if (redirected.stale != null or redirected.key != null) return error.ForwardedValidators;
}

fn checkStylesheetBatch() !void {
    fixture_transport = true;
    defer fixture_transport = false;
    defer browser_shutdown();
    var markup: std.ArrayList(u8) = .empty;
    defer markup.deinit(allocator);
    const count = nav.max_resources + 2;
    for (0..count) |index| try markup.print(allocator, "<link rel=stylesheet href='/{d}.css'>", .{index});
    try markup.appendSlice(allocator, "<div id=drawer>Menu</div><img src='/photo.png'>");
    browser_address("https://example.org/story");
    complete(200, "text/html", markup.items);
    const page = browser.page orelse return error.ArticleMissing;
    if (browser.active != browser.resources.len) return error.SerialStyles;
    for (0..count) |index| {
        const pending = browser.firstResource() orelse return error.MissingStyle;
        if (pending.kind != .css) return error.MissingStyle;
        const rule: []const u8 = if (index + 1 == count) "#drawer{display:none}" else "#drawer{display:block}";
        browser_response(pending.request.id, 200, null, "text/css", rule.ptr, rule.len, null);
    }
    if (page.layout.anchors.contains(page.doc.find("drawer").?)) return error.ExternalRuleIgnored;
    const image = browser.firstResource() orelse return error.MissingArticleImage;
    if (image.kind != .image) return error.MissingArticleImage;
}

fn checkStaticResources() !void {
    fixture_transport = true;
    defer fixture_transport = false;
    defer browser_shutdown();
    const url = "https://www.library.co.uk/article";
    const cdn = "https://static.library.co.uk";
    const markup = "<link rel=stylesheet href='" ++ cdn ++ "/theme.css'>" ++
        "<script src='" ++ cdn ++ "/ignore.js'></script>" ++
        "<nav id=drawer>Menu</nav><img src='" ++ cdn ++ "/picture.png'>" ++
        "<img src='" ++ cdn ++ "/redirect.png'>";
    browser_address(url);
    complete(200, "text/html", markup);
    const page = browser.page orelse return error.ArticleMissing;
    const style = browser.firstResource() orelse return error.MissingStyle;
    if (style.first_party or style.kind != .css or resourceAllowed(page, .script, cdn ++ "/app.js"))
        return error.StaticResourcePermissions;
    const css_bytes = try allocator.alloc(u8, 300 * 1024);
    defer allocator.free(css_bytes);
    @memset(css_bytes, ' ');
    const rule = "#drawer { display: none }";
    @memcpy(css_bytes[css_bytes.len - rule.len ..], rule);
    browser_response(style.request.id, 200, null, "text/css", css_bytes.ptr, css_bytes.len, null);
    if (page.layout.anchors.contains(page.doc.find("drawer").?)) return error.ExternalRuleIgnored;
    const image = browser.firstResource() orelse return error.MissingArticleImage;
    if (image.first_party or !std.mem.eql(u8, image.url, cdn ++ "/picture.png")) return error.UnexpectedImage;
    const png = @embedFile("fixtures/script-page/preview.png");
    browser_response(image.request.id, 200, null, "image/png", png, png.len, null);
    const redirect = browser.firstResource() orelse return error.MissingStaticRedirect;
    browser_response(redirect.request.id, 302, "https://www.library.co.uk/image", null, null, 0, null);
    const returned = browser.firstResource() orelse return error.StaticRedirectFailed;
    if (returned.first_party) return error.StaticRedirectGainedCookies;
    browser_response(returned.request.id, 302, "https://another.co.uk/image", null, null, 0, null);
    if (browser.firstResource() != null or browser_probe_image_count() != 1) return error.UnexpectedStaticResources;

    browser_reload();
    browser_response_with_policy(browser.pending.?.request.id, 200, null, "text/html", markup, markup.len, null, "default-src 'self'");
    if (browser.firstResource() != null) return error.ExpandedCspOrigins;
    browser_reload();
    complete(200, "text/html", "<meta http-equiv=Content-Security-Policy content=\"img-src 'self'\">" ++ markup);
    if (browser.firstResource() != null) return error.ExpandedMetaCspOrigins;
}

fn checkVectorResources() !void {
    fixture_transport = true;
    defer fixture_transport = false;
    defer browser_shutdown();
    browser_address("https://example.org/stories/list");
    complete(200, "text/html",
        \\<link rel="stylesheet" href="/theme.css"><img src="/badge.svg" width="18" height="18">
        \\<a id="first" href="/one"><div class="icon"></div></a>
        \\<a id="second" href="/two"><div class="icon"></div></a>
    );
    const theme = browser.firstResource() orelse return error.ExpectedTheme;
    browser_response(theme.request.id, 302, "/assets/style.css", null, null, 0, null);
    const redirected = browser.firstResource() orelse return error.ExpectedThemeRedirect;
    const rule = ".icon{background:url('icon.svg'),linear-gradient(transparent,transparent);background-size:10px;width:10px;height:10px}";
    browser_response(redirected.request.id, 200, null, "text/css", rule, rule.len, null);
    const vector = "<svg viewBox='0 0 8 8'><path fill='#999' d='M0 8L4 0L8 8Z'/></svg>";
    const badge = browser.firstResource() orelse return error.MissingBadge;
    if (!std.mem.eql(u8, badge.url, "https://example.org/badge.svg")) return error.WrongBadge;
    browser_response(badge.request.id, 200, null, "image/svg+xml", vector, vector.len, null);
    const icon = browser.firstResource() orelse return error.MissingBackground;
    if (!std.mem.eql(u8, icon.url, "https://example.org/assets/icon.svg")) return error.WrongStylesheetBase;
    browser_response(icon.request.id, 200, null, "image/svg+xml", vector, vector.len, null);
    const page = browser.page orelse return error.ExpectedVectorPage;
    const layout = &page.layout;
    if (browser.firstResource() != null or layout.commands.items.len != 3) return error.VectorResourceCount;
    for (layout.commands.items, 0..) |command, i| {
        if (command.content != .path or command.rect.width != @as(f32, if (i == 0) 18 else 10)) return error.VectorDimensions;
        if (i == 0) continue;
        const expected = page.doc.find(if (i == 1) "first" else "second") orelse return error.MissingVectorLink;
        if (layout.hit(command.rect.x + 5, command.rect.y + 5) != expected) return error.VectorLinkMismatch;
    }
}

fn checkCookieNavigation() !void {
    fixture_transport = true;
    defer fixture_transport = false;
    defer browser_shutdown();
    const origin = "https://127.0.0.1:8443";
    if (!browser_set_script_origin(origin)) return error.CookieOriginSetupFailed;

    browser_address(origin ++ "/app/start");
    const initial = browser.pending.?.request.id;
    browser_response_with_headers(initial, 302, "/app/next", null, null, 0, null, null, &.{"sid=local; Secure; HttpOnly; SameSite=Strict; Path=/app"}, 1);
    const next = browser.pending orelse return error.CookieRedirectMissing;
    const cookie = browser.requestCookie(next.url, next.first_party) orelse return error.CookieRedirectHeaderMissing;
    defer allocator.free(cookie);
    if (!std.mem.eql(u8, cookie, "sid=local")) return error.CookieRedirectHeaderWrong;
    if (browser.requestCookie(origin ++ "/elsewhere", true) != null) return error.CookiePathScopeLost;
    if (browser.requestCookie("https://127.0.0.1:9443/app/next", true) != null) return error.CookieOriginScopeLost;
    browser_response_with_headers(initial, 200, null, "text/html", null, 0, null, null, &.{"sid=stale; Path=/app"}, 1);
    browser_response(next.request.id, 302, "https://example.org/bounce", null, null, 0, null);
    const external = browser.pending orelse return error.CrossSiteRedirectMissing;
    browser_response(external.request.id, 302, origin ++ "/app/final", null, null, 0, null);
    const returned = browser.pending orelse return error.ReturnRedirectMissing;
    if (returned.first_party or browser.requestCookie(returned.url, returned.first_party) != null)
        return error.CrossSiteRedirectCookieLeak;
    const html_bytes = "<title>Cookie fixture</title><a href='/app/final'>Back</a>";
    browser_response_with_headers(returned.request.id, 200, null, "text/html", html_bytes, html_bytes.len, null, "script-src 'none'", &.{"sid=cross-site; Path=/app"}, 1);
    const remaining = browser.requestCookie(origin ++ "/app/final", true) orelse return error.CookieUnexpectedlyRemoved;
    defer allocator.free(remaining);
    if (!std.mem.eql(u8, remaining, "sid=local")) return error.UnrelatedResponseStoredCookie;

    browser_address(origin ++ "/app/final");
    browser_response_with_headers(browser.pending.?.request.id, 200, null, "text/html", html_bytes, html_bytes.len, null, "script-src 'none'", &.{"sid=; Path=/app; Max-Age=0"}, 1);
    if (browser.requestCookie(origin ++ "/app/final", true) != null) return error.CookieDeletionFailed;
}

fn checkGoogleImages() !void {
    fixture_transport = true;
    defer fixture_transport = false;
    defer browser_shutdown();

    browser_address("images cats");
    browser_response_with_headers(browser.pending.?.request.id, 302, "/sorry/index", null, null, 0, null, null, &.{"sid=local; Expires=Thu, 01-Jan-2099 00:00:00 GMT; Domain=.google.com; Secure; HttpOnly; Path=/"}, 1);
    const verification = browser.pending orelse return error.NoVerificationRequest;
    const cookie = browser.requestCookie(verification.url, verification.first_party) orelse return error.NoVerificationCookie;
    defer allocator.free(cookie);
    if (!std.mem.eql(u8, cookie, "sid=local")) return error.WrongVerificationCookie;
    const widget = "<title>Check</title><div class=g-recaptcha></div><a href='https://example.org/'>Leave</a>";
    complete(429, "text/html", widget);
    const generation = browser_verification_generation();
    if (generation == 0 or !browser_verification_target(generation, "https://www.google.com/sorry/index", false) or
        browser_verification_target(generation, "https://www.google.com/account", false) or
        browser_verification_target(generation, "https://www.google.com/search?q=dogs&udm=2", true))
        return error.VerificationScopeWrong;
    const leave = browser.page.?.layout.hits.items[0];
    browser_click(leave.rect.x + 1, leave.rect.y + 1);
    const away = browser.pending orelse return error.NoNavigationFromVerification;
    if (away.first_party or browser.google_query != null or browser.cookies.cookies.items.len != 0)
        return error.SearchSessionSurvivedNavigation;
    complete(429, "text/html", "<title>Other site</title>");
    if (!std.mem.eql(u8, browser.page.?.doc.title, "Check")) return error.UnrelatedErrorPageCommitted;

    const returned_url = "https://www.google.com/search?q=cats&tbm=isch";
    const returned_html = "<title>Resumed</title><script>throw Error('unexpected script')</script><p>Search results</p>";
    browser_address("images cats");
    browser_response(browser.pending.?.request.id, 302, "/sorry/index", null, null, 0, null);
    complete(429, "text/html", widget);
    const active = browser_verification_generation();
    if (active == 0 or active == generation) return error.VerificationSessionNotRenewed;
    browser_verification_result(generation, returned_url, returned_html, returned_html.len, null, null, null, 0);
    if (browser_verification_generation() != active) return error.StaleVerificationAccepted;
    const history_size = browser.history.entries.items.len;
    browser_verification_result(active, returned_url, returned_html, returned_html.len, null, null, &.{
        "verified=session; Secure; Path=/; HttpOnly",
        "bad=value; Domain=elsewhere.example; Path=/",
    }, 2);
    if (browser_verification_generation() != 0 or browser.google_query != null or browser.page.?.scripts or
        browser.history.entries.items.len != history_size or !std.mem.eql(u8, browser.history.current().?, returned_url) or
        !std.mem.eql(u8, browser.page.?.doc.title, "Resumed")) return error.VerificationResultLost;
    if (browser.cookieOrigin(returned_url) or !browser.verified_search_session) return error.VerifiedSessionNotDormant;
    browser_reload();
    const reload_cookie = browser.requestCookie(returned_url, true) orelse return error.VerifiedReloadMissingCookie;
    defer allocator.free(reload_cookie);
    if (!std.mem.eql(u8, reload_cookie, "verified=session") or
        browser.cookieOrigin("https://www.google.com/search?q=other&udm=2") or
        browser.cookieOrigin("https://www.google.com/account")) return error.VerifiedSessionScope;
    complete(200, "text/html; charset=ISO-8859-1", "<title>Cat\x92s caf\xe9</title>");
    if (!std.mem.eql(u8, browser.page.?.doc.title, "Cat’s café")) return error.WrongResultEncoding;
    browser_address("images kittens");
    const second = browser.pending orelse return error.NoSecondSearch;
    const second_cookie = browser.requestCookie(second.url, second.first_party) orelse return error.NoSecondSearchCookie;
    defer allocator.free(second_cookie);
    if (!std.mem.eql(u8, second_cookie, "verified=session")) return error.VerifiedSessionChanged;
    complete(200, "text/html", returned_html);
    browser_address(returned_url);
    if (browser.verified_search_session or browser.cookies.cookies.items.len != 0 or browser.pending.?.first_party)
        return error.VerifiedSessionLeaked;

    browser_address("images cats");
    const pending = browser.pending orelse return error.ImagesQueryDidNotNavigate;
    if (!std.mem.eql(u8, pending.url, "https://www.google.com/search?udm=2&q=cats"))
        return error.IncorrectImagesQuery;
    complete(200, "text/html", "<html><noscript><meta content='0;url=/httpservice/retry/enablejs?sei=test'></noscript></html>");
    const page = browser.page orelse return error.NoSearchNotice;
    if (!page.google_search_notice or page.scripts or !std.mem.endsWith(u8, page.doc.title, "startup policy unsupported"))
        return error.NoSearchNotice;
    browser_reload();
    const google_cdn = "https://encrypted-tbn0.gstatic.com/images?q=tbn:sample";
    const inline_png = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAIAAAB7QOjdAAAAD0lEQVR4nGP4z8DA8J8BAAf/Af8Bf4mnAAAAAElFTkSuQmCC";
    complete(200, "text/html", "<title>Image Results</title><h1>Results supplied by Google</h1>" ++
        "<a href='/imgres?imgrefurl=https%3A%2F%2Fexample.org%2Fcat'><img src='" ++ inline_png ++ "'></a>" ++
        "<img src='https://wrong.example/images?q=tbn:sample'><img src='" ++ google_cdn ++ "'>" ++
        "<img src='" ++ google_cdn ++ "&amp;test=redirect'>");
    if (browser.page.?.google_search_notice or !std.mem.eql(u8, browser.page.?.doc.title, "Image Results"))
        return error.GoogleResultsReplacedByNotice;
    const results = browser.page.?;
    if (results.doc.images.items.len != 4 or results.doc.get(results.doc.images.items[0]).image == null)
        return error.InlineResultNotRendered;
    const cdn_request = browser.firstResource() orelse return error.GoogleThumbnailNotRequested;
    if (!std.mem.eql(u8, cdn_request.url, google_cdn)) return error.WrongGoogleThumbnail;
    const png = @embedFile("fixtures/script-page/preview.png");
    browser_response(cdn_request.request.id, 200, null, "image/png", png, png.len, null);
    const redirect = browser.firstResource() orelse return error.GoogleThumbnailRedirectMissing;
    browser_response(redirect.request.id, 302, "https://other.example/image.png", null, null, 0, null);
    if (browser.firstResource() != null) return error.GoogleThumbnailRedirectAllowed;
    if (browser_probe_image_count() != 2) return error.GoogleThumbnailNotRendered;

    browser_reload();
    complete(200, "text/html", "<noscript><meta content='/httpservice/retry/enablejs?sei=test'></noscript>");
    const gallery_link = for (browser.page.?.layout.hits.items) |hit| {
        if (std.mem.eql(u8, browser.page.?.doc.get(hit.node).href, commons_images.fallback_link)) break hit;
    } else return error.CommonsLinkMissing;
    browser_click(gallery_link.rect.x + 1, gallery_link.rect.y + 1);
    const search = browser.pending orelse return error.CommonsSearchNotStarted;
    if (!std.mem.eql(u8, search.url, "https://commons.wikimedia.org/wiki/Special:MediaSearch?type=image&search=cats"))
        return error.CommonsSearchQueryChanged;
    const cdn = "https://thumb.wikimedia.org/wikipedia/commons/thumb/a/ab/Cat.png/240px-Cat.png";
    complete(200, "text/html", "<title>Collection</title><a href='/wiki/File:Cat.png'><img alt='Cat &amp; kitten' src='" ++ cdn ++ "'></a>" ++
        "<a href='/wiki/File:Other.png'><img src='https://example.org/wikipedia/commons/thumb/other.png'></a>");
    const gallery = browser.page orelse return error.NoCommonsGallery;
    if (!std.mem.eql(u8, gallery.doc.title, "Collection") or gallery.scripts or gallery.doc.images.items.len != 2) return error.IncorrectCommonsGallery;
    const thumbnail = browser.firstResource() orelse return error.CommonsThumbnailNotRequested;
    if (!std.mem.eql(u8, thumbnail.url, cdn)) return error.WrongCommonsThumbnail;
    browser_response(thumbnail.request.id, 200, null, "image/png", png, png.len, null);
    if (browser_probe_image_count() != 1) return error.CommonsThumbnailNotRendered;
}

const imageTabPath = "/search?q=cats&btnG=&source=hp&sca_esv=sample&ie=UTF-8&tbm=isch";

fn clickImageTab() !void {
    browser_address("https://www.google.com/search?q=cats&btnG=&source=hp");
    complete(200, "text/html", "<a href='/search?q=cats&amp;btnG=&amp;source=hp&amp;sca_esv=sample&amp;ie=UTF-8&amp;tbm=isch'>Images</a>");
    const tab = browser.page.?.layout.hits.items[0].rect;
    browser_click(tab.x + 1, tab.y + 1);
    const request = browser.pending orelse return error.ImagesTabNotFollowed;
    if (!request.first_party or !browser.isGoogleSearch(request.url) or
        !std.mem.eql(u8, request.url, "https://www.google.com" ++ imageTabPath)) return error.ImagesTabLostSearch;
}

fn checkGoogleSearchActions() !void {
    fixture_transport = true;
    defer fixture_transport = false;
    defer browser_shutdown();
    const form = "<form action='/search'><input name=q id=query><input type=submit name=btnG value=''>" ++
        "<input type=hidden name=source value=hp><input type=hidden name=sca_esv value=sample>" ++
        "<input type=hidden name=ie value=UTF-8><input type=hidden name=tbm value=isch></form>";
    browser_address("https://www.google.com/imghp");
    complete(200, "text/html", form);
    const page = browser.page.?;
    const input = page.doc.find("query") orelse return error.NoGoogleField;
    const field = page.layout.fieldRect(input) orelse return error.NoGoogleFieldLayout;
    browser_click(field.x + 1, field.y + 1);
    browser_form_edit(input, "cats");
    if (!browser_form_key(3)) return error.NoGoogleSubmission;
    const request = browser.pending orelse return error.NoGoogleRequest;
    if (!request.first_party or !browser.isGoogleSearch(request.url) or
        !std.mem.eql(u8, request.url, "https://www.google.com" ++ imageTabPath)) return error.FormSearchNotRecognized;
    const results = "<img src='https://encrypted-tbn0.gstatic.com/images?q=tbn:fixture'>";
    complete(200, "text/html", results);
    if (browser.page.?.doc.images.items.len != 1 or browser.page.?.scripts) return error.MissingFormResults;
    browser_reload();
    if (!browser.pending.?.first_party) return error.ImageSearchReloadFailed;
    complete(200, "text/html", results);
    browser_address("https://example.org/");
    complete(200, "text/html", "<a href='https://www.google.com" ++ imageTabPath ++ "'>External</a>");
    browser_step(false);
    if (!browser.pending.?.first_party) return error.GalleryHistoryLost;
    complete(200, "text/html", results);
    browser_step(true);
    if (browser.pending.?.first_party) return error.CrossSiteHistoryEscalation;
    complete(200, "text/html", "<a href='https://www.google.com" ++ imageTabPath ++ "'>External</a>");
    const link = browser.page.?.layout.hits.items[0].rect;
    browser_click(link.x + 1, link.y + 1);
    if (browser.pending.?.first_party or browser.google_query != null) return error.ForeignLinkStartedSearch;
    complete(200, "text/html", "<noscript><a href='/httpservice/retry/enablejs?x'></a></noscript>");
    const notice = browser.page.?;
    if (!notice.google_search_notice or notice.scripts) return error.UnrequestedPublicScript;
    const retry = for (notice.layout.hits.items) |hit| {
        if (std.mem.eql(u8, notice.doc.get(hit.node).href, google_images.retry_link)) break hit.rect;
    } else return error.NoGoogleRetry;
    browser_click(retry.x + 1, retry.y + 1);
    const resumed = browser.pending orelse return error.RetryDidNotNavigate;
    if (!resumed.first_party or resumed.action != .replace or
        !std.mem.eql(u8, resumed.url, "https://www.google.com" ++ imageTabPath)) return error.WrongGoogleRetry;
    browser_response(resumed.request.id, 302, "/sorry/index", null, null, 0, null);
    complete(429, "text/html", "<div class=g-recaptcha></div>");
    if (browser_verification_generation() == 0) return error.NoRetryVerification;
}

// Exercise the legacy response shape without assigning any special meaning
// to data-* attributes or filtering its links, logo or duplicate images.
fn checkImageSources() !void {
    fixture_transport = true;
    defer fixture_transport = false;
    defer browser_shutdown();
    browser_address("images cats");
    complete(200, "text/html", @embedFile("fixtures/image-results.html"));
    const page = browser.page orelse return error.NoImageDocument;
    if (page.scripts or page.google_search_notice or !std.mem.eql(u8, page.doc.title, "Image result fixture"))
        return error.ImageDocumentReplaced;
    const png = @embedFile("fixtures/script-page/preview.png");
    var remote: usize = 0;
    while (browser.firstResource()) |resource| {
        if (resource.kind != .image or browser.cookieOrigin(resource.url)) return error.UnexpectedImageRequest;
        if (remote == 0) {
            if (!std.mem.eql(u8, resource.url, "https://www.google.com/logo.png")) return error.MissingLogo;
        } else if (!google_images.allowsImage(page.url, resource.url)) return error.UnexpectedImageOrigin;
        remote += 1;
        browser_response(resource.request.id, 200, null, "image/png", png, png.len, null);
    }
    if (remote != 10 or browser_probe_image_count() != 10) return error.IncorrectImageSourceSelection;
}

fn clickDocumentLink(id: []const u8) !void {
    const page = browser.page orelse return error.NoLinkDocument;
    const node = page.doc.find(id) orelse return error.MissingLink;
    for (page.layout.hits.items) |hit| {
        if (hit.node != node) continue;
        browser_click(hit.rect.x + 1, hit.rect.y + 1);
        return;
    }
    return error.LinkNotPainted;
}

// Use exactly the same authored document for an ordinary HTTPS visit and
// a verified search. Only request credentials should differ.
fn checkPagedImages(comptime verified: bool) !void {
    fixture_transport = true;
    defer fixture_transport = false;
    defer browser_shutdown();
    const origin = if (verified) "https://www.google.com" else "https://archive.example";
    const first = origin ++ "/search?udm=2&q=cats";
    const second = first ++ "&cursor=A%2BB%3D";
    const markup = @embedFile("fixtures/paged-images.html");
    if (verified) {
        browser_address("images cats");
        browser_response(browser.pending.?.request.id, 302, "/sorry/index", null, null, 0, null);
        complete(429, "text/html", "<div class=g-recaptcha></div>");
        const generation = browser_verification_generation();
        if (generation == 0) return error.NoCheck;
        browser_verification_result(generation, first, markup, markup.len, null, null, &.{"sid=verified; HttpOnly; Secure; Path=/"}, 1);
    } else {
        browser_address(first);
        complete(200, "text/html", markup);
    }
    const page = browser.page orelse return error.NoPagedDocument;
    if (page.scripts or page.doc.images.items.len != 20 or !std.mem.eql(u8, page.doc.title, "Photo archive")) return error.MissingGallery;
    const stylesheet = browser.firstResource() orelse return error.NoArchiveStylesheet;
    if (!std.mem.eql(u8, stylesheet.url, origin ++ "/collection/theme.css")) return error.WrongStylesheetBase;
    browser_response(stylesheet.request.id, 200, null, "text/css", "", 0, null);
    const labels = try page.doc.textContent(allocator, 0);
    defer allocator.free(labels);
    if (std.mem.indexOf(u8, labels, "Orange tabby") == null) return error.MissingGalleryCaption;
    const png = @embedFile("fixtures/script-page/preview.png");
    var fetched: usize = 0;
    while (browser.firstResource()) |resource| {
        fetched += 1;
        var buffer: [128]u8 = undefined;
        const expected = try std.fmt.bufPrint(&buffer, origin ++ "/collection/cat{d}.jpg", .{fetched});
        if (resource.kind != .image or !std.mem.eql(u8, resource.url, expected) or browser.cookieOrigin(resource.url))
            return error.UnexpectedThumbnailRequest;
        browser_response(resource.request.id, 200, null, "image/png", png, png.len, null);
    }
    if (fetched != 20 or browser_probe_image_count() != 20) return error.GalleryMissingImages;
    var previous: ?Rect = null;
    var columns: usize = 0;
    for (page.layout.commands.items) |command| {
        if (command.content != .image) continue;
        if (previous) |rect| {
            if (command.rect.y == rect.y) {
                if (command.rect.x < rect.x + rect.width - 0.1) return error.GalleryOverlap;
                columns += 1;
            } else if (command.rect.y < rect.y + rect.height - 0.1) return error.GalleryOverlap;
        }
        previous = command.rect;
    }
    if (columns == 0 or page.layout.hits.items.len < 20) return error.GalleryNotLinkedGrid;
    const wide_height = page.layout.height;
    browser_resize(340);
    if (page.layout.height <= wide_height or browser_probe_image_count() != 20) return error.GalleryNotResponsive;
    for (page.layout.commands.items) |command| {
        if (command.content == .image and (command.rect.x < 0 or command.rect.x + command.rect.width > 340))
            return error.GalleryOutsideWindow;
    }
    if (browser_has_page_link(false) or !browser_has_page_link(true)) return error.WrongPageRelations;
    try clickDocumentLink("more");
    const next = browser.pending orelse return error.NoNextRequest;
    if (next.first_party != verified or !std.mem.eql(u8, next.url, second)) return error.WrongNextRequest;
    const last = "<title>Last page</title><link rel='Previous' href='?udm=2&amp;q=cats'>" ++
        "<a id=older href='?udm=2&amp;q=cats'>Earlier</a>";
    complete(200, "text/html", last);
    if (browser.page.?.layout.hits.items.len != 1 or browser_has_page_link(true) or !browser_has_page_link(false))
        return error.WrongLastPageLinks;
    browser_follow_page_link(true);
    if (browser.pending != null) return error.InventedNextPage;
    if (verified) try clickDocumentLink("older") else browser_follow_page_link(false);
    if (!std.mem.eql(u8, browser.pending.?.url, first)) return error.WrongPreviousRequest;
    complete(200, "text/html", markup);
    browser_step(false);
    if (!std.mem.eql(u8, browser.pending.?.url, second)) return error.WrongPageHistory;
    complete(200, "text/html", last);
    browser_step(true);
    if (!std.mem.eql(u8, browser.pending.?.url, first)) return error.WrongPageHistory;
    complete(200, "text/html", markup);
    const restored = browser.page.?;
    const restored_style = browser.firstResource() orelse return error.NoArchiveStylesheet;
    browser_response(restored_style.request.id, 200, null, "text/css", "", 0, null);
    const input = restored.doc.find("query") orelse return error.MissingGalleryQuery;
    const rect = restored.layout.fieldRect(input) orelse return error.MissingGalleryField;
    browser_click(rect.x + 1, rect.y + 1);
    browser_form_edit(input, "orange cats");
    if (!browser_form_key(3)) return error.GalleryEnterFailed;
    const request = browser.pending orelse return error.NoGallerySubmission;
    if (request.first_party != verified or !std.mem.eql(u8, request.url, origin ++ "/search?udm=2&q=orange+cats"))
        return error.GalleryQueryLost;
    if (!verified) return;
    const header = browser.requestCookie(request.url, request.first_party) orelse return error.MissingGalleryCookie;
    defer allocator.free(header);
    if (!std.mem.eql(u8, header, "sid=verified")) return error.WrongGalleryCookie;
}

fn checkIconSubmit() !void {
    fixture_transport = true;
    defer fixture_transport = false;
    defer browser_shutdown();

    browser_address("https://fixture.example/books");
    complete(200, "text/html",
        \\<style>
        \\form{position:relative;margin:8px} .space{padding-right:38px}
        \\.entry{height:35px;border:1px solid #888} input{height:100%;width:100%}
        \\button{position:absolute;right:0;top:0;height:37px;width:38px;background:blue}
        \\.icon svg{fill:white;width:20px;height:20px}
        \\</style><body style="margin:0"><form action="/lookup">
        \\<div class=space><div class=entry><input id=q name=term></div></div>
        \\<button id=go aria-label="Find" type=submit name=action value=""><span class=icon>
        \\<svg aria-hidden="true" viewBox="0 0 24 24"><path d="M4 12H20L12 4Z"/><path d="M4 14H20L12 22Z"/></svg>
        \\</span></button></form>
    );
    const page = browser.page orelse return error.MissingButtonPage;
    const query = page.doc.find("q").?;
    const submit = page.doc.find("go").?;
    for ([_]f32{ 1000, 390 }) |width| {
        browser_resize(width);
        const input = page.layout.fieldRect(query) orelse return error.MissingSearchField;
        const button = page.layout.fieldRect(submit) orelse return error.MissingSubmit;
        if (button.x != width - 46 or button.width != 38 or button.height != 37 or
            input.y != button.y + 1 or input.height != 35 or input.x + input.width + 1 != button.x)
            return error.MisplacedSubmit;
        var paths: usize = 0;
        for (page.layout.commands.items) |command| {
            if (command.content != .path) continue;
            const rect = command.rect;
            if (rect.width != 20 or rect.height != 20 or rect.x != button.x + 9 or rect.y != button.y + 8.5 or
                command.content.path.fill != 0xffffffff) return error.IncorrectButtonIcon;
            paths += 1;
        }
        if (paths != 2 or page.layout.hit(button.x + 19, button.y + 18) != submit) return error.UnclickableButtonIcon;
    }
    const input = page.layout.fieldRect(query).?;
    const button = page.layout.fieldRect(submit).?;
    browser_click(input.x + 2, input.y + 2);
    browser_form_edit(query, "tabby cats");
    browser_click(button.x + 19, button.y + 18);
    const request = browser.pending orelse return error.IconClickFailed;
    if (!std.mem.eql(u8, request.url, "https://fixture.example/lookup?term=tabby+cats&action="))
        return error.IncorrectIconSubmission;
}

fn checkFormNavigation() !void {
    fixture_transport = true;
    defer fixture_transport = false;
    defer browser_shutdown();

    browser_address("https://fixture.example/home");
    complete(200, "text/html", "<style>.search{width:496px}</style><form action=/search><table><tr><td>" ++
        "<input type=hidden name=language value=en><input id=query name=q class=search required>" ++
        "</td><td><input id=search type=submit name=go value=Search></td></tr></table></form>" ++
        "<form method=post action=/submit><label>Save a note <input id=note name=note></label>" ++
        "<button id=save>Save</button></form>");
    const page = browser.page orelse return error.FormPageDidNotLoad;
    const query = page.doc.find("query") orelse return error.NoFormField;
    const query_rect = page.layout.fieldRect(query) orelse return error.NoFormInputLayout;
    if (query_rect.width < 200) return error.SearchInputTooNarrow;
    browser_click(query_rect.x + 1, query_rect.y + 1);
    if (browser.focused_field != query) return error.FormInputDidNotFocus;
    if (!browser_form_key(3) or browser.pending != null) return error.EmptyRequiredFormSubmitted;
    browser_form_edit(query, "Zig & macOS");
    if (!browser_form_key(3)) return error.EnterDidNotSubmit;
    const get = browser.pending orelse return error.FormGetNotSent;
    if (!std.mem.eql(u8, get.url, "https://fixture.example/search?language=en&q=Zig+%26+macOS&go=Search") or get.body != null)
        return error.IncorrectGetSubmission;

    const note = page.doc.find("note").?;
    const note_rect = page.layout.fieldRect(note).?;
    browser_click(note_rect.x + 1, note_rect.y + 1);
    browser_form_edit(note, "A note");
    const save = page.layout.fieldRect(page.doc.find("save").?).?;
    browser_click(save.x + 1, save.y + 1);
    const post = browser.pending orelse return error.FormPostNotSent;
    if (!std.mem.eql(u8, post.url, "https://fixture.example/submit") or
        !std.mem.eql(u8, post.body orelse return error.MissingPostBody, "note=A+note")) return error.IncorrectPostSubmission;
    browser_response(post.request.id, 307, "/again", null, null, 0, null);
    const redirected_post = browser.pending orelse return error.FormRedirectLost;
    if (!std.mem.eql(u8, redirected_post.url, "https://fixture.example/again") or
        !std.mem.eql(u8, redirected_post.body orelse return error.MissingPostBody, "note=A+note")) return error.PostRedirectChangedMethod;
    browser_response(redirected_post.request.id, 303, "/thanks", null, null, 0, null);
    const redirected_get = browser.pending orelse return error.FormRedirectLost;
    if (!std.mem.eql(u8, redirected_get.url, "https://fixture.example/thanks") or redirected_get.body != null)
        return error.SeeOtherDidNotBecomeGet;
    complete(200, "text/html", "<title>Thanks</title><p>Saved");
    if (browser.page == null or !std.mem.eql(u8, browser.page.?.doc.title, "Thanks")) return error.FormResponseDidNotCommit;
}

fn checkNavigation() !void {
    fixture_transport = true;
    defer fixture_transport = false;
    defer browser_shutdown();
    browser_start();
    if (browser.page == null or browser.page.?.layout.commands.items.len == 0) return error.NoInitialLayout;
    if (measure(" ", .{}) <= 0) return error.NativeFontLostSpace;
    browser_address("fixture.example/a");
    const stale = browser.pending.?.request.id;
    browser_address("https://fixture.example/b");
    const initial = browser.pending.?.request.id;
    const simple = "<title>Old response</title><h1>Old content</h1>";
    browser_response(stale, 200, null, "text/html", simple, simple.len, null);
    if (browser.pending.?.request.id != initial) return error.StaleResponseCommitted;
    browser_response(initial, 302, "/reading/", null, null, 0, null);
    if (!std.mem.eql(u8, browser.pending.?.url, "https://fixture.example/reading/"))
        return error.RedirectDestinationWrong;
    const remote =
        "<title>Remote document</title><link rel=stylesheet href=site.css>" ++
        "<link rel=stylesheet href='https://elsewhere.example/cross.css'>" ++
        "<p id=content>Hello from a network fixture</p><p><a href='#content'>Jump to content</a></p>" ++
        "<a href=next>Next</a><img id=dot src=dot.png alt='Preview unavailable'>" ++
        "<script>document.getElementById('content').textContent='wrong'</script>";
    complete(200, "text/html; charset=utf-8", remote);
    const page = browser.page.?;
    if (page.scripts or page.doc.scripts.items.len != 0) return error.NetworkDocumentEnabledScripts;
    const content = page.doc.find("content") orelse return error.MissingDocumentNode;
    const contents = try page.doc.textContent(allocator, content);
    defer allocator.free(contents);
    if (!std.mem.eql(u8, contents, "Hello from a network fixture")) return error.NetworkDocumentChanged;
    const resource = browser.firstResource() orelse return error.NoStylesheetRequest;
    if (!std.mem.eql(u8, resource.url, "https://fixture.example/reading/site.css"))
        return error.StylesheetDestinationWrong;
    const css = "p { color: #abc; font-size: 20px }";
    browser_response(resource.request.id, 200, null, "text/css", css, css.len, null);
    const png_request = browser.firstResource() orelse return error.NoImageRequest;
    if (!std.mem.eql(u8, png_request.url, "https://fixture.example/reading/dot.png"))
        return error.UnexpectedSubresourceRequest;
    const png =
        "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52\x00\x00\x00\x02\x00\x00\x00\x01" ++
        "\x08\x02\x00\x00\x00\x7b\x40\xe8\xdd\x00\x00\x00\x0f\x49\x44\x41\x54\x78\x9c\x63\xf8\xcf\xc0\xc0" ++
        "\xf0\x9f\x01\x00\x07\xff\x01\xff\x01\x7f\x89\xa7\x00\x00\x00\x00\x49\x45\x4e\x44\xae\x42\x60\x82";
    browser_response(png_request.request.id, 200, null, "image/png", png, png.len, null);
    if (browser.firstResource() != null) return error.UnexpectedSubresourceRequest;
    const image_node = page.doc.find("dot") orelse return error.MissingImageNode;
    const image = page.doc.get(image_node).image orelse return error.NativePngDecodeFailed;
    if (image.width != 2 or image.height != 1) return error.IncorrectImageDimensions;
    var styled = false;
    var anchor: ?rendering.Hit = null;
    var link: ?rendering.Hit = null;
    for (page.layout.commands.items) |command| {
        if (command.content != .text) continue;
        const text = command.content.text;
        if (std.mem.eql(u8, text.value, "Hello")) styled = text.font.color == 0xffaabbcc and text.font.size == 20;
    }
    if (!styled) return error.StylesheetDidNotAffectLayout;
    for (page.layout.hits.items) |hit| {
        const href = page.doc.get(hit.node).href;
        if (std.mem.eql(u8, href, "#content")) anchor = hit;
        if (std.mem.eql(u8, href, "next")) link = hit;
    }
    const jump = anchor orelse return error.AnchorNotInteractive;
    browser_click(jump.rect.x + 1, jump.rect.y + 1);
    if (browser.page != page or browser.pending != null or
        !std.mem.eql(u8, browser.history.current().?, "https://fixture.example/reading/#content"))
        return error.AnchorRefetchedDocument;
    const next = link orelse return error.LinkNotInteractive;
    const preview = browser_link_at(next.rect.x + 1, next.rect.y + 1) orelse return error.LinkPreviewMissing;
    if (!std.mem.eql(u8, std.mem.span(preview), "https://fixture.example/reading/next") or browser.pending != null)
        return error.WrongLinkPreview;
    browser_click(next.rect.x + 1, next.rect.y + 1);
    if (!std.mem.eql(u8, browser.pending.?.url, "https://fixture.example/reading/next"))
        return error.LinkDestinationWrong;

    complete(404, "text/html", "");
    if (browser.page != page or browser.pending != null) return error.FailureReplacedCurrentPage;
    browser_address("https://fixture.example/loop");
    for (0..nav.max_redirects + 1) |_| {
        browser_response(browser.pending.?.request.id, 302, "/loop", null, null, 0, null);
    }
    if (browser.pending != null or browser.page != page) return error.RedirectLoopContinued;

    browser_address("https://fixture.example/oversized");
    const oversized = try allocator.alloc(u8, nav.max_document + 1);
    defer allocator.free(oversized);
    @memset(oversized, ' ');
    complete(200, "text/html", oversized);
    if (browser.pending != null or browser.page != page) return error.OversizeDocumentCommitted;

    browser_step(false);
    if (browser.pending != null or browser.page != page or nav.fragment(browser.history.current().?) != null)
        return error.AnchorBackRefetchedDocument;
    browser_step(false);
    if (!std.mem.eql(u8, browser.history.current().?, demo_url)) return error.BackDidNotReturnToDemo;
    browser_step(true);
    complete(200, "text/html", remote);
    if (!std.mem.eql(u8, browser.history.current().?, "https://fixture.example/reading/"))
        return error.ForwardDidNotReturnToPage;
    browser_reload();
    complete(200, "text/html", remote);
    if (browser.history.entries.items.len != 3) return error.ReloadChangedHistoryLength;
    browser_resize(460);
    const waiting = browser.firstResource() orelse return error.MissingStyle;
    if (!browser.page.?.waiting_styles or browser.metrics.layouts != 0) return error.PrematureLayout;
    browser_response(waiting.request.id, 503, null, null, null, 0, null);
    if (browser.page.?.layout.width != 460 or browser.metrics.layouts != 1) return error.DeferredResize;
    if (browser.width != 460 or browser.page.?.layout.height <= 0) return error.ResizeDidNotReflow;
}

fn complete(status: c_uint, mime: [*:0]const u8, html_bytes: []const u8) void {
    browser_response(browser.pending.?.request.id, status, null, mime, html_bytes.ptr, html_bytes.len, null);
}
