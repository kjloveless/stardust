const std = @import("std");
const standalone = @import("../images/standalone.zig");
const html = @import("../html/document.zig");
const nav = @import("../net/navigation.zig");
const BackgroundImage = @import("../css/style.zig").BackgroundImage;
const script_wire = @import("../script/wire.zig");
const site = @import("../net/site.zig");
const image_source = @import("../images/source.zig");
const http = @import("cache.zig");
const allocator = std.heap.c_allocator;
const Page = @import("page.zig").Page;
const NodeId = html.NodeId;

pub const Kind = enum { css, image, script };
const Target = struct { node: NodeId, background: ?*BackgroundImage };

pub const Resource = struct {
    key: ?http.Key = null,
    stale: ?*http.Entry = null,
    sent: u64 = 0,
    copies: std.ArrayList(Target) = .empty,

    url: []const u8,
    kind: Kind,
    background: ?*BackgroundImage = null,
    first_party: bool,
    node: NodeId,
    request: nav.Request,

    pub fn deinit(self: Resource) void {
        allocator.free(self.url);
        if (self.stale) |entry| entry.release();
    }

    pub fn limit(kind: Kind) usize {
        return switch (kind) {
            .css => nav.max_stylesheet,
            .image => nav.max_image,
            .script => script_wire.max_message,
        };
    }
};

pub fn allowed(page: *const Page, kind: Kind, url: []const u8) bool {
    if (nav.sameOrigin(page.url, url)) return true;
    if (!page.static() or kind == .script) return false;
    const permitted = if (kind == .css) page.allow_site_styles else page.allow_site_images;
    return permitted and site.permitsStaticResource(page.url, url);
}

// Do not expand the set of resource origins when the document supplies a
// relevant policy that the static renderer cannot fully evaluate.
pub fn restrictSiteResources(page: *Page, header: []const u8) void {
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

pub fn install(page: *Page, resource: *const Resource, mime: []const u8, data: []const u8, entry: ?*http.Entry) void {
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
                    const vector = (standalone.parse(page.arena.allocator(), data) catch null) orelse continue;
                    if (target.background) |bg| bg.vector = vector else page.doc.nodes.items[target.node].vector = vector;
                    page.dirty = true;
                } else if (target.background == null and image_source.validImage(mime, data)) {
                    page.dirty = page.decodeImage(target.node, data) or page.dirty;
                }
            },
        }
    }
}
