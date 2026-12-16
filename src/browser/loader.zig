const std = @import("std");
const builtin = @import("builtin");
const html = @import("../document.zig");
const nav = @import("../navigation.zig");
const BackgroundImage = @import("../css.zig").BackgroundImage;
const page_scripts = @import("../page_scripts.zig");
const subresource = @import("../resource.zig");
const Resource = subresource.Resource;
const image_source = @import("../thumbnail.zig");
const http = @import("../resource_cache.zig");
const allocator = std.heap.c_allocator;
const Page = @import("../page.zig").Page;
const ticks = @import("../metrics.zig").ticks;
const NodeId = html.NodeId;
const Response = @import("../browser.zig").Response;
const Browser = @import("../browser.zig").Browser;
const scripts = @import("scripts.zig");

extern fn platform_schedule_frame(u64) bool;
extern fn platform_cancel_request(u64) void;

fn removeResource(self: *Browser, index: usize) void {
    self.resources[index].deinit();
    self.active -= 1;
    std.mem.copyForwards(Resource, self.resources[index..self.active], self.resources[index + 1 ..][0 .. self.active - index]);
}

pub fn cancelAll(self: *Browser) void {
    while (self.active > 0) {
        if (builtin.os.tag == .macos and !self.fixture_transport) platform_cancel_request(self.resources[self.active - 1].request.id);
        removeResource(self, self.active - 1);
    }
}

fn startResource(self: *Browser, page: *Page, kind: subresource.Kind, node: NodeId) bool {
    const element = page.doc.get(node);
    return startUrl(self, page, kind, node, null, if (kind == .css) element.href else element.src);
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
    const first_party = self.isScriptOrigin(page.url) and nav.sameOrigin(page.url, url);
    var item = Resource{ .url = url, .kind = kind, .node = node, .request = .{ .id = 0 }, .first_party = first_party, .background = background };
    if (page.static() and !self.isScriptOrigin(page.url)) {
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
            if (policy.external_scripts and script.src.len != 0 and startResource(self, page, .script, id)) return true;
        } else if (policy.allowsInline(script.script_nonce) and script.text.len != 0 and
            std.mem.indexOfScalar(u8, script.text, 0) == null)
        {
            scripts.dispatch(self, .evaluate_inline, id);
            return true;
        }
    }
    if (!page.script_interactive_sent) {
        page.script_interactive_sent = true;
        page.next_script = 0;
        scripts.dispatch(self, .document_interactive, 0);
        return true;
    }
    if (!page.script_ready_sent) {
        page.script_ready_sent = true;
        scripts.dispatch(self, .document_ready, 0);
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
        _ = startResource(self, page, .image, id);
    }
}

fn loadStyles(self: *Browser, page: *Page, capacity: usize) void {
    if (page.policy) |policy| if (!policy.styles) return;
    while (self.active < capacity and page.next_style < page.doc.styles.items.len) {
        const id = page.doc.styles.items[page.next_style];
        page.next_style += 1;
        const sheet = &page.doc.nodes.items[id];
        if (sheet.tag != .link or !sheet.style_active or sheet.style_requested) continue;
        sheet.style_requested = true;
        _ = startResource(self, page, .css, id);
    }
}

fn finishImages(page: *Page) void {
    for (page.doc.images.items) |id| {
        const node = &page.doc.nodes.items[id];
        if (!node.image_pending) continue;
        node.image_pending = false;
        if (node.image == null and node.vector == null) page.dirty = true;
    }
}

fn finishStyles(self: *Browser, page: *Page) void {
    if (!page.waiting_styles or page.next_style != page.doc.styles.items.len) return;
    for (self.resources[0..self.active]) |resource| if (resource.kind == .css) return;
    page.waiting_styles = false;
    self.reflow(true);
    self.state("");
}

fn scheduleLayout(self: *Browser, page: *Page, parallel: bool) void {
    if (!page.dirty or page.waiting_styles) return;
    if (!parallel or self.active == 0 or ticks() - page.last_layout >= 16) {
        self.reflow(nav.fragment(self.history.current().?) != null);
    } else if (!page.frame_pending and !self.fixture_transport) {
        page.frame_pending = platform_schedule_frame(self.page_generation);
        if (!page.frame_pending) self.reflow(false);
    }
}

pub fn pump(self: *Browser) void {
    const page = self.page orelse return;
    if (self.pending != null or page.script_job != null) return;
    // Script execution and credential-bearing requests retain their
    // sequential ordering. Only anonymous static pages pipeline loads.
    const parallel = page.static() and !self.isScriptOrigin(page.url);
    if (!parallel and self.active != 0) return;
    const capacity: usize = if (parallel) self.resources.len else 1;
    if (advanceScripts(self, page)) return;
    page.scripts_ready = true;
    loadStyles(self, page, capacity);
    if (!parallel and self.active != 0) return;
    loadImages(self, page, capacity);
    if (page.static() and self.active == 0) finishImages(page);
    finishStyles(self, page);
    if (page.static() and !page.waiting_styles) {
        for (page.layout.backgrounds.items) |image| {
            if (self.active >= capacity) break;
            if (image.requested) continue;
            image.requested = true;
            _ = startUrl(self, page, .image, 0, image, image.url);
        }
    }

    scheduleLayout(self, page, parallel);
    if (self.active != 0) return;
    if (page.policy != null and page.scripts and !page.script_failed and !page.script_load_sent) {
        page.script_load_sent = true;
        scripts.dispatch(self, .window_load, 0);
    }
}

fn redirect(self: *Browser, page: *Page, resource: *Resource, location: []const u8) bool {
    if (location.len == 0 or !resource.request.redirect(self.nextId())) return false;
    const target = nav.resolve(allocator, resource.url, location) catch return false;
    if (!subresource.allowed(page, resource.kind, target)) {
        allocator.free(target);
        return false;
    }
    // Validators belong to the original URL only.
    if (resource.stale) |entry| entry.release();
    resource.stale = null;
    resource.key = null;
    allocator.free(resource.url);
    resource.url = target;
    resource.first_party = resource.first_party and nav.sameOrigin(page.url, target);
    return self.send(resource.request.id, target, Resource.limit(resource.kind), null, resource.first_party);
}

// Return true only when a mismatched validator required a fresh request.
fn revalidate(self: *Browser, page: *Page, resource: *Resource, response: Response) bool {
    const previous = resource.stale orelse return false;
    const headers = response.cache;
    if (headers.etag != null and previous.etag.len != 0 and !std.mem.eql(u8, previous.etag, std.mem.span(headers.etag.?))) {
        self.cache.discard(previous.id);
        previous.release();
        resource.stale = null;
        resource.request.id = self.nextId();
        return self.send(resource.request.id, resource.url, Resource.limit(resource.kind), null, false);
    }
    self.metrics.validated += 1;
    // The request retains the cached bytes until installation, even on eviction.
    if (response.has_set_cookie and !headers.isPublic()) {
        self.cache.discard(previous.id);
    } else if (headers.control != null or headers.expires != null or headers.vary != null) {
        var merged = headers;
        if (merged.etag == null) merged.etag = previous.etag.ptr;
        if (merged.modified == null) merged.modified = previous.modified.ptr;
        _ = self.cache.store(allocator, previous.id, merged, resource.sent, http.now(), previous.mime, previous.bytes);
    }
    subresource.install(page, resource, previous.mime, previous.bytes, previous);
    return false;
}

fn cacheResponse(self: *Browser, resource: *const Resource, response: Response) ?*http.Entry {
    const id = resource.key orelse return null;
    const valid = switch (resource.kind) {
        .css => nav.mimeIs(response.mime, "text/css"),
        .image => nav.mimeIs(response.mime, "image/svg+xml") or image_source.validImage(response.mime, response.body),
        .script => false,
    };
    if (response.status != 200 or !valid or (response.has_set_cookie and !response.cache.isPublic())) {
        self.cache.discard(id);
        return null;
    }
    return self.cache.store(allocator, id, response.cache, resource.sent, http.now(), response.mime, response.body);
}

pub fn accept(self: *Browser, index: usize, response: Response) void {
    const page = self.page orelse return;
    const resource = &self.resources[index];
    const status = if (response.message.len == 0) response.status else 0;
    const data = response.body;
    if (nav.isRedirect(status)) {
        if (redirect(self, page, resource, response.location)) return;
    } else if (status == 304) {
        if (revalidate(self, page, resource, response)) return;
    } else if (status >= 200 and status < 300 and data.len <= Resource.limit(resource.kind)) {
        if (resource.kind == .script and page_scripts.javascriptMime(response.mime) and
            std.unicode.utf8ValidateSlice(data) and std.mem.indexOfScalar(u8, data, 0) == null)
        {
            const id = resource.node;
            removeResource(self, index);
            return scripts.send(self, .evaluate_script, id, data);
        }
        const entry = cacheResponse(self, resource, response);
        subresource.install(page, resource, response.mime, data, entry);
    }
    removeResource(self, index);
    self.cache.trim();
    if (!page.static() and page.dirty) self.reflow(nav.fragment(self.history.current().?) != null);
    pump(self);
}
