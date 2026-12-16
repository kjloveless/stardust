const std = @import("std");
const builtin = @import("builtin");
const html = @import("document.zig");
const html_encoding = @import("html_encoding.zig");
const nav = @import("navigation.zig");
const BackgroundImage = @import("css.zig").BackgroundImage;
const script_wire = @import("script_wire.zig");
const page_scripts = @import("page_scripts.zig");
const forms = @import("forms.zig");
const session_cookies = @import("session_cookies.zig");
const subresource = @import("resource.zig");
const Resource = subresource.Resource;
const image_source = @import("thumbnail.zig");
const http = @import("resource_cache.zig");
const allocator = std.heap.c_allocator;
const Rect = @import("layout.zig").Rect;
const Page = @import("page.zig").Page;
const paint = @import("paint.zig");
const Metrics = @import("metrics.zig").Metrics;
const ticks = @import("metrics.zig").ticks;
const NodeId = html.NodeId;
pub const demo_url = "stardust:demo";
const demo_source = @embedFile("demo.html");

extern fn platform_schedule_frame(u64) bool;
extern fn platform_cancel_request(u64) void;

extern fn platform_script_send(u64, u64, u32, u32, [*]const u8, usize) bool;
extern fn platform_script_cancel() void;
extern fn platform_script_schedule(u64, u64, u32) bool;
extern fn platform_state([*:0]const u8, [*:0]const u8, bool, bool, bool, [*:0]const u8) void;
extern fn platform_redraw(f32, f32, f32) void;
extern fn platform_request(u64, [*:0]const u8, usize, ?[*]const u8, usize, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8) bool;
extern fn platform_form_open(u32, paint.Editor, c_int, [*:0]const u8, [*:0]const u8, bool) void;
extern fn platform_form_position(paint.Editor) void;
extern fn platform_form_close() void;
extern fn platform_form_page_focus() void;
extern fn platform_form_reveal(Rect) void;
extern fn platform_form_choose(Rect, [*]const FormChoice, usize) u32;
const FormChoice = extern struct { title: [*:0]const u8, disabled: bool };

const NavigationSource = enum { browser, link, script };

const Pending = struct {
    url: []const u8,
    body: ?[]u8 = null,
    first_party: bool,
    source: NavigationSource,
    action: nav.History.Action,
    request: nav.Request,
};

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
    cookies: session_cookies.Jar = .{},
    focused_field: ?NodeId = null,

    fn nextId(self: *Browser) u64 {
        self.sequence += 1;
        return self.sequence;
    }

    fn httpError(buffer: []u8, status: c_uint) []const u8 {
        return std.fmt.bufPrint(buffer, "The server returned HTTP {d}.", .{status}) catch "The server returned an error.";
    }

    fn state(self: *const Browser, message: []const u8) void {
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
        platform_state(title_z, url_z, self.history.step(false) != null, self.history.step(true) != null, self.pending != null or (self.page != null and self.page.?.waiting_styles), message_z);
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

    pub fn navigate(self: *Browser, url: []const u8, action: nav.History.Action) void {
        self.beginNavigation(url, action, null, .browser);
    }

    fn beginNavigation(self: *Browser, url: []const u8, action: nav.History.Action, body: ?[]const u8, source: NavigationSource) void {
        const copy = allocator.dupe(u8, url) catch {
            self.state("Could not allocate a navigation.");
            return;
        };
        defer allocator.free(copy);
        const previous = self.history.current() orelse "";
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
            self.commit(copy, demo_source, action, .{ .mode = .scripted_html });
            return;
        }
        self.pending = .{
            .url = allocator.dupe(u8, copy) catch {
                self.state("Could not allocate a navigation.");
                return;
            },
            .action = action,
            .first_party = self.cookieOrigin(copy) and (source == .browser or self.cookieOrigin(previous)),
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
        mode: Page.Mode = .html,
        status: c_uint = 0,
        policy: ?page_scripts.Policy = null,
        csp: []const u8 = "",
    };

    fn commit(self: *Browser, url: []const u8, data: []const u8, action: nav.History.Action, options: CommitOptions) void {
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
        const html_document = nav.mimeIs(mime, "text/html");
        const text_document = nav.isTextDocument(mime);
        const error_document = status >= 400 and status < 600 and (html_document or text_document) and raw_data.len != 0;
        if ((status < 200 or status >= 300) and !error_document) {
            var buffer: [80]u8 = undefined;
            self.fail(httpError(&buffer, status));
            return;
        }
        if (raw_data.len > nav.max_document) {
            self.fail("The response exceeded the download limit.");
            return;
        }
        if (!html_document and !text_document) {
            self.fail("Stardust can open HTML, plain text, and JSON documents.");
            return;
        }
        const data = html_encoding.decode(allocator, mime, raw_data) catch {
            self.fail("Could not allocate the decoded document.");
            return;
        };
        defer allocator.free(data);
        if (text_document) {
            self.commit(pending.url, data, pending.action, .{ .status = status, .mode = .text });
            return;
        }
        const policy = if (self.script_origin) |origin|
            if (nav.sameOrigin(origin, pending.url)) page_scripts.Policy.parse(csp) catch page_scripts.Policy.denied else null
        else
            null;
        self.commit(pending.url, data, pending.action, .{ .status = status, .policy = policy, .csp = csp });
    }

    fn startResource(self: *Browser, page: *Page, kind: subresource.Kind, node: NodeId) bool {
        const element = page.doc.get(node);
        return self.startUrl(page, kind, node, null, if (kind == .css) element.href else element.src);
    }

    fn startUrl(self: *Browser, page: *Page, kind: subresource.Kind, node: NodeId, background: ?*BackgroundImage, source: []const u8) bool {
        const static_css = kind == .css and page.static();
        if (static_css) {
            if (page.stylesheet_requests >= nav.max_style_requests or page.stylesheet_bytes >= nav.max_page_css) return false;
        } else if (page.resource_count >= nav.max_resources) return false;
        const base = if (background) |image| image.base else null;
        const url = nav.resolve(allocator, base orelse page.doc.base_url orelse page.url, source) catch return false;
        if (!subresource.allowed(page, kind, url)) {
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
                    subresource.install(page, &item, entry.mime, entry.bytes, entry);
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

    fn advanceScripts(self: *Browser, page: *Page) bool {
        const policy = page.policy orelse return false;
        if (!page.scripts or page.script_failed) return false;
        while (page.next_script < page.doc.scripts.items.len) {
            const id = page.doc.scripts.items[page.next_script];
            page.next_script += 1;
            const script = page.doc.get(id);
            // The second pass runs classic deferred external scripts in source
            // order while readyState is interactive. Inline defer has no effect.
            const deferred = script.has_script_src and script.getAttribute("defer") != null;
            if (deferred != page.script_interactive_sent) continue;
            if (script.has_script_src) {
                if (policy.external_scripts and script.src.len != 0 and self.startResource(page, .script, id)) return true;
            } else if (policy.allowsInline(script.script_nonce) and script.text.len != 0 and
                std.mem.indexOfScalar(u8, script.text, 0) == null)
            {
                self.requestScript(.evaluate_inline, id);
                return true;
            }
        }
        if (!page.script_interactive_sent) {
            page.script_interactive_sent = true;
            page.next_script = 0;
            self.requestScript(.document_interactive, 0);
            return true;
        }
        if (!page.script_ready_sent) {
            page.script_ready_sent = true;
            self.requestScript(.document_ready, 0);
            return true;
        }
        return false;
    }

    fn loadImages(self: *Browser, page: *Page, capacity: usize) void {
        if (page.policy) |policy| if (!policy.images) return;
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

    fn nextResource(self: *Browser) void {
        const page = self.page orelse return;
        if (self.pending != null or page.script_job != null) return;
        // Script execution and credential-bearing requests retain their
        // sequential ordering. Only anonymous static pages pipeline loads.
        const parallel = page.static() and !self.cookieOrigin(page.url);
        if (!parallel and self.active != 0) return;
        const capacity: usize = if (parallel) self.resources.len else 1;
        if (self.advanceScripts(page)) return;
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
        self.loadImages(page, capacity);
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
                if (subresource.allowed(page, resource.kind, next)) {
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
                subresource.install(page, resource, previous.mime, previous.bytes, previous);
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
            subresource.install(page, resource, mime, data, entry);
        }
        self.removeResource(index);
        self.cache.trim();
        if (!page.static() and page.dirty) self.reflow(nav.fragment(self.history.current().?) != null);
        self.nextResource();
    }

    fn reflow(self: *Browser, scroll_to_anchor: bool) void {
        const page = self.page orelse return;
        page.reflow(self.width, &self.metrics) catch {
            self.state("Could not lay out the document.");
            return;
        };
        if (self.metrics.styled_ms == null) self.metrics.styled_ms = ticks() - self.metrics.start;
        const position = if (scroll_to_anchor) page.scrollTo(self.history.current().?) else -1;
        platform_redraw(page.layout.width, page.layout.height, position);
        if (self.focused_field) |id| {
            if (paint.editor(&page.layout, &page.doc, self.width, id)) |editor| {
                platform_form_position(editor);
            } else if (page.layout.fieldRect(id) == null) {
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
            const editor = paint.editor(&page.layout, &page.doc, self.width, id) orelse return;
            self.focused_field = id;
            platform_form_open(id, editor, kind, value, hint, field.read_only);
        } else {
            self.focused_field = id;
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
        self.beginNavigation(submission.url, .visit, submission.body, .link);
    }

    pub fn cookieOrigin(self: *const Browser, url: []const u8) bool {
        const origin = self.script_origin orelse return false;
        return nav.sameOrigin(origin, url);
    }

    pub fn requestCookie(self: *const Browser, url: []const u8, first_party: bool) ?[:0]u8 {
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
        if (!self.cookieOrigin(url)) return;
        for (headers) |header| self.cookies.accept(allocator, url, std.mem.span(header)) catch {};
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
        const token = if (delay != null) self.nextId() else 0;
        if (!platform_script_schedule(self.page_generation, token, delay orelse 0)) {
            self.failScript(page, "Could not schedule a JavaScript timer.");
            return;
        }
        if (token != 0) page.script_timer = token;
    }

    pub fn requestScript(self: *Browser, command: script_wire.Command, node: NodeId) void {
        self.sendScript(command, node, "");
    }

    fn sendScript(self: *Browser, command: script_wire.Command, node: NodeId, payload: []const u8) void {
        const page = self.page orelse return;
        if (!page.scripts or page.script_failed or page.script_job != null) return;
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
            try page.reflow(self.width, &self.metrics);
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

    fn resolveLink(self: *const Browser, page: *const Page, href: []const u8) ![]const u8 {
        const base = self.history.current() orelse page.url;
        if (std.mem.eql(u8, base, demo_url)) {
            _ = try nav.checked(href);
            return allocator.dupe(u8, href);
        }
        return nav.resolve(allocator, page.doc.base_url orelse base, href);
    }

    fn targetAt(self: *const Browser, x: f32, y: f32) ?NodeId {
        const page = self.page orelse return null;
        const id = page.layout.hit(x, y) orelse return null;
        if (page.doc.get(id).control != null and !forms.disabled(&page.doc, id)) return id;
        if (forms.labeledControl(&page.doc, id)) |field| {
            if (!forms.disabled(&page.doc, field) and page.layout.fieldRect(field) != null) return id;
        }
        if (page.doc.get(id).tag == .a and page.doc.get(id).getAttribute("href") != null) return id;
        if (page.handlesClick(id)) return id;
        return null;
    }
};

pub var browser: Browser = .{};
pub var fixture_transport = false;
pub var replaying_scripts = false;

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
    platform_script_cancel();
    browser.blurField();
    browser.clearPending();
    browser.clearResource();
    browser.cache.deinit(allocator);
    if (browser.page) |page| page.destroy();
    if (browser.script_origin) |origin| allocator.free(origin);
    browser.cookies.deinit(allocator);
    browser.history.deinit(allocator);
    browser = .{};
}

pub export fn browser_demo() void {
    browser_start();
}

pub export fn browser_script_timer(generation: u64, token: u64) void {
    const page = browser.page orelse return;
    if (generation != browser.page_generation or page.script_timer != token) return;
    page.script_timer = null;
    if (page.scripts_ready and page.script_job == null) browser.requestScript(.timer_tick, 0);
}

pub export fn browser_script_reply(generation: u64, request: u64, bytes: ?[*]const u8, length: usize, problem: ?[*:0]const u8) void {
    const page = browser.page orelse return;
    if (generation != browser.page_generation or page.script_job != request) return;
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

pub export fn browser_address(input: [*:0]const u8) void {
    const url = nav.address(allocator, std.mem.span(input)) catch {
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

pub export fn browser_link_at(x: f32, y: f32) ?[*:0]const u8 {
    const id = browser.targetAt(x, y) orelse return null;
    const page = browser.page.?;
    const node = page.doc.get(id);
    if (node.tag != .a or node.getAttribute("href") == null) return null;
    const target = browser.resolveLink(page, node.href) catch return null;
    defer allocator.free(target);
    return (std.fmt.bufPrintSentinel(&preview_buffer, "{s}", .{target}, 0) catch return null).ptr;
}

pub export fn browser_click(x: f32, y: f32) void {
    const id = browser.targetAt(x, y) orelse {
        browser.blurField();
        return;
    };
    const page = browser.page.?;
    if (page.handlesClick(id)) {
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
    const url = browser.resolveLink(page, node.href) catch {
        browser.state("This link requires an HTTPS address.");
        return;
    };
    defer allocator.free(url);
    browser.beginNavigation(url, .visit, null, .link);
}

pub export fn browser_form_edit(id: u32, text: [*:0]const u8) void {
    if (browser.focused_field != id) return;
    const page = browser.page orelse return;
    const control = page.doc.get(id).control.?;
    forms.edit(control, allocator, std.mem.span(text)) catch browser.state("Could not store the form input.");
}

export fn browser_form_end(id: u32) void {
    if (browser.focused_field == id) browser.blurField();
}

pub export fn browser_form_key(key: c_int) bool {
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

export fn browser_paint(canvas: ?*anyopaque, top: f32, height: f32) void {
    const page = browser.page orelse return;
    if (page.waiting_styles) return;
    defer if (browser.metrics.paint_ms == null and browser.metrics.styled_ms != null and browser.pending == null) {
        browser.metrics.paint_ms = ticks() - browser.metrics.start;
    };
    paint.draw(canvas, &page.layout, &page.doc, browser.width, browser.focused_field, top, height);
}

pub export fn browser_set_script_origin(input: [*:0]const u8) bool {
    const origin = std.mem.span(input);
    page_scripts.checkOrigin(origin) catch return false;
    if (browser.script_origin != null) return false;
    browser.script_origin = allocator.dupe(u8, origin) catch return false;
    return true;
}

pub export fn browser_response(id: u64, status: c_uint, location: ?[*:0]const u8, mime: ?[*:0]const u8, data: ?[*]const u8, length: usize, message: ?[*:0]const u8) void {
    browser_response_with_headers(id, status, location, mime, data, length, message, null, null, 0);
}

pub export fn browser_response_with_headers(id: u64, status: c_uint, location: ?[*:0]const u8, mime: ?[*:0]const u8, data: ?[*]const u8, length: usize, message: ?[*:0]const u8, csp: ?[*:0]const u8, set_cookies: ?[*]const [*:0]const u8, cookie_count: usize) void {
    browser_network_response(id, status, location, mime, data, length, message, csp, set_cookies, cookie_count, null);
}

fn span(value: ?[*:0]const u8) []const u8 {
    return if (value) |text| std.mem.span(text) else "";
}

pub export fn browser_network_response(id: u64, status: c_uint, location: ?[*:0]const u8, mime: ?[*:0]const u8, data: ?[*]const u8, length: usize, message: ?[*:0]const u8, csp: ?[*:0]const u8, set_cookies: ?[*]const [*:0]const u8, cookie_count: usize, cache_headers: ?*const http.Headers) void {
    const redirect = span(location);
    const content_type = span(mime);
    const bytes = if (data) |pointer| pointer[0..length] else "";
    const diagnostic = span(message);
    const headers: []const [*:0]const u8 = if (set_cookies) |list|
        if (diagnostic.len == 0 and status >= 200 and status < 600 and cookie_count <= 32) list[0..cookie_count] else &.{}
    else
        &.{};
    if (browser.pending) |pending| {
        if (pending.request.matches(id)) {
            browser.metrics.bytes += bytes.len;
            if (pending.first_party) browser.receiveCookies(pending.url, headers);
            browser.acceptDocument(status, redirect, content_type, bytes, diagnostic, span(csp));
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

// Parse a saved result without running scripts or sending network requests.
// Never substitute fixture pixels for an unavailable remote image.
export fn browser_replay_images(address: [*:0]const u8, bytes: [*]const u8, length: usize) bool {
    if (length == 0 or length > nav.max_document) return false;
    const url = nav.address(allocator, std.mem.span(address)) catch return false;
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
