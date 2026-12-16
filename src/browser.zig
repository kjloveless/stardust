const std = @import("std");
const html = @import("document.zig");
const html_encoding = @import("html_encoding.zig");
const nav = @import("navigation.zig");
const script_wire = @import("script_wire.zig");
const page_scripts = @import("page_scripts.zig");
const session_cookies = @import("session_cookies.zig");
const subresource = @import("resource.zig");
const Resource = subresource.Resource;
const http = @import("resource_cache.zig");
const allocator = std.heap.c_allocator;
const Page = @import("page.zig").Page;
const Metrics = @import("metrics.zig").Metrics;
const ticks = @import("metrics.zig").ticks;
const NodeId = html.NodeId;
pub const demo_url = "stardust:demo";
const demo_source = @embedFile("demo.html");

extern fn platform_state([*:0]const u8, [*:0]const u8, bool, bool, bool, [*:0]const u8) void;
extern fn platform_redraw(f32, f32, f32) void;
extern fn platform_request(u64, [*:0]const u8, usize, ?[*]const u8, usize, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8) bool;

const loader = @import("browser/loader.zig");
const scripts = @import("browser/scripts.zig");
const input = @import("browser/input.zig");

// All slices borrow the platform callback's storage until receive returns.
pub const Response = struct {
    status: c_uint,
    location: []const u8,
    mime: []const u8,
    body: []const u8,
    message: []const u8,
    csp: []const u8,
    cookies: []const [*:0]const u8,
    // Even rejected Set-Cookie fields affect whether a response may be cached.
    has_set_cookie: bool,
    cache: http.Headers,
};

const NavigationSource = enum { browser, link, script };

const Pending = struct {
    url: []const u8,
    body: ?[]u8 = null,
    first_party: bool,
    source: NavigationSource,
    action: nav.History.Action,
    request: nav.Request,
};

pub const Browser = struct {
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
    cookies: session_cookies.Jar = .{},
    focused_field: ?NodeId = null,

    // Smoke tests run a sequence of sessions without a live transport.
    fixture_transport: bool = false,
    replaying_scripts: bool = false,

    pub fn nextId(self: *Browser) u64 {
        self.sequence += 1;
        return self.sequence;
    }

    fn httpError(buffer: []u8, status: c_uint) []const u8 {
        return std.fmt.bufPrint(buffer, "The server returned HTTP {d}.", .{status}) catch "The server returned an error.";
    }

    pub fn state(self: *const Browser, message: []const u8) void {
        const title = if (self.page) |page| page.doc.title else "";
        const title_z = allocator.dupeSentinel(u8, if (title.len == 0) "Stardust" else title, 0) catch return;
        defer allocator.free(title_z);
        const current = self.history.current() orelse demo_url;
        const url = if (self.pending) |pending| pending.url else current;
        const url_z = allocator.dupeSentinel(u8, if (std.mem.eql(u8, url, demo_url)) "" else url, 0) catch return;
        defer allocator.free(url_z);
        var buffer: [80]u8 = undefined;
        const status = if (self.page) |page| page.http_status else 0;
        const notice = if (message.len == 0 and self.pending == null and status >= 400)
            httpError(&buffer, status)
        else
            message;
        const message_z = allocator.dupeSentinel(u8, notice, 0) catch return;
        defer allocator.free(message_z);
        const loading = self.pending != null or (self.page != null and self.page.?.waiting_styles);
        platform_state(title_z, url_z, self.history.step(false) != null, self.history.step(true) != null, loading, message_z);
    }

    fn clearPending(self: *Browser) void {
        if (self.pending) |item| {
            allocator.free(item.url);
            if (item.body) |body| allocator.free(body);
        }
        self.pending = null;
    }

    pub fn firstResource(self: *const Browser) ?Resource {
        return if (self.active > 0) self.resources[0] else null;
    }

    pub fn navigate(self: *Browser, url: []const u8, action: nav.History.Action) void {
        self.beginNavigation(url, action, null, .browser);
    }

    pub fn beginNavigation(self: *Browser, url: []const u8, action: nav.History.Action, body: ?[]const u8, source: NavigationSource) void {
        // Reload may borrow pending.url. Copy it before clearing the old request.
        const copy = allocator.dupe(u8, url) catch {
            self.state("Could not allocate a navigation.");
            return;
        };
        const previous = self.history.current() orelse "";
        self.clearPending();
        input.blurField(self);
        if (body == null and action != .reload and self.page != null and previous.len != 0 and
            std.mem.eql(u8, nav.withoutFragment(previous), nav.withoutFragment(copy)) and
            (nav.fragment(previous) != null or nav.fragment(copy) != null))
        {
            defer allocator.free(copy);
            self.history.commit(allocator, copy, action) catch {
                self.state("Could not update navigation history.");
                return;
            };
            self.state("");
            self.redraw(self.page.?.scrollTo(copy));
            return;
        }
        loader.cancelAll(self);
        self.metrics = .{ .start = ticks() };
        if (std.mem.eql(u8, copy, demo_url)) {
            defer allocator.free(copy);
            self.commit(copy, demo_source, action, .{ .mode = .scripted_html });
            return;
        }
        self.pending = .{
            .url = copy,
            .action = action,
            .first_party = self.isScriptOrigin(copy) and (source == .browser or self.isScriptOrigin(previous)),
            .source = source,
            .request = .{ .id = self.nextId() },
        };
        if (body) |data| {
            self.pending.?.body = allocator.dupe(u8, data) catch {
                self.fail("Could not allocate the form submission.");
                return;
            };
        }
        self.sendDocument("Could not start the HTTPS request.");
    }

    fn sendDocument(self: *Browser, failure: []const u8) void {
        const pending = &self.pending.?;
        self.state("");
        if (!self.send(pending.request.id, pending.url, nav.max_document, pending.body, pending.first_party))
            self.fail(failure);
    }

    fn fail(self: *Browser, message: []const u8) void {
        self.clearPending();
        // An interrupted load may have been waiting on styles when its
        // requests were superseded. Keep it usable if navigation fails.
        if (self.page) |page| {
            if (page.waiting_styles and self.active == 0) {
                page.waiting_styles = false;
                self.reflow(true);
            }
        }
        self.state(message);
        if (self.page) |page| scripts.pumpFetch(self, page);
    }

    const CommitOptions = struct {
        mode: Page.Mode = .html,
        status: c_uint = 0,
        policy: ?page_scripts.Policy = null,
        csp: []const u8 = "",
    };

    pub fn commit(self: *Browser, url: []const u8, data: []const u8, action: nav.History.Action, options: CommitOptions) void {
        const trusted = options.mode == .scripted_html;
        const policy = options.policy;
        const buffer: []u8 = if (policy != null and policy.?.scripts and url.len <= nav.max_url and data.len <= nav.max_document)
            allocator.alloc(u8, url.len + data.len + 8) catch &.{}
        else
            &.{};
        defer allocator.free(buffer);
        const script_page = if (buffer.len != 0) script_wire.encodePage(buffer, url, data) catch null else null;
        const mode: Page.Mode = if (script_page != null) .scripted_html else options.mode;
        const page = Page.create(url, data, mode) catch |err| {
            self.fail(switch (err) {
                error.InvalidUtf8 => "The page is not valid UTF-8 HTML.",
                else => "Could not read the document.",
            });
            return;
        };
        if (!trusted and policy == null) {
            subresource.restrictSiteResources(page, options.csp);
            page.doc.style_cache = &page.style_cache;
            page.resolveDocumentLinks(options.csp) catch {
                page.destroy();
                self.fail("Could not allocate document links.");
                return;
            };
        }
        page.http_status = options.status;
        page.policy = policy;
        if (policy != null) {
            if (page.doc.meta_csp) {
                page.policy = page_scripts.Policy.denied;
                if (page.scripts) {
                    page.destroy();
                    self.commit(url, data, action, .{ .policy = page_scripts.Policy.denied, .status = options.status });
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
        if (!page.waiting_styles) page.reflow(self.width, &self.metrics) catch {
            page.destroy();
            self.fail("Could not lay out the document.");
            return;
        };
        self.history.commit(allocator, url, action) catch {
            page.destroy();
            self.fail("Could not update navigation history.");
            return;
        };
        self.installPage(page);
        if (trusted) {
            scripts.dispatch(self, .load, 0);
        } else if (page.scripts) {
            scripts.send(self, .load_page, 0, script_page.?);
        } else {
            loader.pump(self);
        }
    }

    // Retire the old page only after layout preparation and history commit succeed.
    fn installPage(self: *Browser, page: *Page) void {
        self.clearPending();
        loader.cancelAll(self);
        input.blurField(self);
        scripts.cancel();
        if (self.page) |old| old.destroy();
        self.page = page;
        self.page_generation += 1;
        self.state("");
        if (!page.waiting_styles) {
            self.metrics.styled_ms = ticks() - self.metrics.start;
            self.redraw(page.scrollTo(page.url));
        }
    }

    // Ignore stale callbacks before accounting for bytes or accepting cookies.
    pub fn receive(self: *Browser, id: u64, response: Response) void {
        if (self.pending) |pending| {
            if (pending.request.matches(id)) {
                self.metrics.bytes += response.body.len;
                if (pending.first_party) self.receiveCookies(pending.url, response.cookies);
                return self.acceptDocument(response);
            }
        }
        for (self.resources[0..self.active], 0..) |resource, index| {
            if (!resource.request.matches(id)) continue;
            self.metrics.bytes += response.body.len;
            if (resource.first_party) self.receiveCookies(resource.url, response.cookies);
            return loader.accept(self, index, response);
        }
        const page = self.page orelse return;
        if (page.script_fetches.items.len == 0) return;
        const fetch = page.script_fetches.items[0];
        const request = fetch.request orelse return;
        if (!request.matches(id)) return;
        self.receiveCookies(fetch.url.?, response.cookies);
        scripts.acceptFetch(self, page, response);
    }

    fn redirect(self: *Browser, status: c_uint, location: []const u8) void {
        const pending = &self.pending.?;
        if (location.len == 0 or !pending.request.redirect(self.nextId())) {
            self.fail("The redirect is invalid or the page redirected too many times.");
            return;
        }
        const next = nav.resolveRedirect(allocator, pending.url, location) catch {
            self.fail("The redirect did not provide a valid HTTPS address.");
            return;
        };
        if (pending.source == .script and !nav.sameOrigin(pending.url, next)) {
            allocator.free(next);
            self.fail("A script navigation redirected outside its origin.");
            return;
        }
        allocator.free(pending.url);
        pending.url = next;
        pending.first_party = pending.first_party and self.isScriptOrigin(next);
        if (status == 301 or status == 302 or status == 303) {
            if (pending.body) |body| allocator.free(body);
            pending.body = null;
        }
        self.sendDocument("Could not follow the HTTPS redirect.");
    }

    fn acceptDocument(self: *Browser, response: Response) void {
        if (response.message.len != 0) return self.fail(response.message);
        const status = response.status;
        if (nav.isRedirect(status)) return self.redirect(status, response.location);
        const pending = &self.pending.?;
        const html_document = nav.mimeIs(response.mime, "text/html");
        const text_document = nav.isTextDocument(response.mime);
        const error_document = status >= 400 and status < 600 and (html_document or text_document) and response.body.len != 0;
        if ((status < 200 or status >= 300) and !error_document) {
            var buffer: [80]u8 = undefined;
            self.fail(httpError(&buffer, status));
            return;
        }
        if (response.body.len > nav.max_document) {
            self.fail("The response exceeded the download limit.");
            return;
        }
        if (!html_document and !text_document) {
            self.fail("Stardust can open HTML, plain text, and JSON documents.");
            return;
        }
        const data = html_encoding.decode(allocator, response.mime, response.body) catch {
            self.fail("Could not allocate the decoded document.");
            return;
        };
        defer allocator.free(data);
        if (text_document) {
            self.commit(pending.url, data, pending.action, .{ .status = status, .mode = .text });
            return;
        }
        const policy = if (self.isScriptOrigin(pending.url))
            page_scripts.Policy.parse(response.csp) catch page_scripts.Policy.denied
        else
            null;
        self.commit(pending.url, data, pending.action, .{ .status = status, .policy = policy, .csp = response.csp });
    }

    pub fn redraw(self: *const Browser, position: f32) void {
        const page = self.page orelse return;
        platform_redraw(page.layout.width, page.layout.height, position);
    }

    pub fn reflow(self: *Browser, scroll_to_anchor: bool) void {
        const page = self.page orelse return;
        page.reflow(self.width, &self.metrics) catch {
            self.state("Could not lay out the document.");
            return;
        };
        if (self.metrics.styled_ms == null) self.metrics.styled_ms = ticks() - self.metrics.start;
        const position = if (scroll_to_anchor) page.scrollTo(self.history.current().?) else -1;
        self.redraw(position);
        input.reposition(self, page);
    }

    pub fn isScriptOrigin(self: *const Browser, url: []const u8) bool {
        const origin = self.script_origin orelse return false;
        return nav.sameOrigin(origin, url);
    }

    pub fn requestCookie(self: *const Browser, url: []const u8, first_party: bool) ?[:0]u8 {
        if (!first_party or !self.isScriptOrigin(url)) return null;
        return self.cookies.header(allocator, url) catch null;
    }

    pub fn send(self: *Browser, id: u64, url: []const u8, limit: usize, body: ?[]const u8, first_party: bool) bool {
        return self.sendConditional(id, url, limit, body, first_party, null);
    }

    pub fn sendConditional(self: *Browser, id: u64, url: []const u8, limit: usize, body: ?[]const u8, first_party: bool, stale: ?*http.Entry) bool {
        self.metrics.requests += 1;
        if (self.fixture_transport) return true;
        const target = allocator.dupeSentinel(u8, nav.withoutFragment(url), 0) catch return false;
        defer allocator.free(target);
        const cookie = self.requestCookie(url, first_party);
        defer if (cookie) |value| allocator.free(value);
        const etag = if (stale) |entry| entry.etag else "";
        const modified = if (stale) |entry| entry.modified else "";
        return platform_request(
            id,
            target,
            limit,
            if (body) |data| data.ptr else null,
            if (body) |data| data.len else 0,
            if (cookie) |value| value.ptr else null,
            if (etag.len > 0) etag.ptr else null,
            if (modified.len > 0) modified.ptr else null,
        );
    }

    fn receiveCookies(self: *Browser, url: []const u8, headers: []const [*:0]const u8) void {
        if (!self.isScriptOrigin(url)) return;
        for (headers) |header| self.cookies.accept(allocator, url, std.mem.span(header)) catch {};
    }

    pub fn shutdown(self: *Browser) void {
        scripts.cancel();
        input.blurField(self);
        self.clearPending();
        loader.cancelAll(self);
        self.cache.deinit(allocator);
        if (self.page) |page| page.destroy();
        if (self.script_origin) |origin| allocator.free(origin);
        self.cookies.deinit(allocator);
        self.history.deinit(allocator);
        self.* = .{ .fixture_transport = self.fixture_transport, .replaying_scripts = self.replaying_scripts };
    }
};
