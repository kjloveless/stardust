const std = @import("std");
const nav = @import("../net/navigation.zig");
const rendering = @import("../layout/layout.zig");
const http = @import("../browser/cache.zig");
const allocator = std.heap.c_allocator;
const Rect = rendering.Rect;
const app = @import("../browser/api.zig");
const fixture_http = @import("http.zig");
const complete = fixture_http.complete;
const png = fixture_http.png;
const browser = &app.browser;

export fn browser_check_navigation() bool {
    checkAllNavigation() catch |err| {
        std.debug.print("Browser fixture failed: {s}\n", .{@errorName(err)});
        return false;
    };
    return true;
}

fn checkAllNavigation() !void {
    browser.fixture_transport = true;
    defer browser.fixture_transport = false;
    try checkNavigation();
    try checkPendingReload();
    try checkStaticResources();
    try checkStylesheetBatch();
    try checkResourcePipeline();
    try checkCachedValidators();
    try checkVectorResources();
    try checkFormNavigation();
    try checkHttpErrorDocuments();
    try checkIconSubmit();
    try checkFocusedEditor();
    try checkImageSources();
    try checkPagedImages();
    try checkCookieNavigation();
}

fn checkPendingReload() !void {
    defer app.browser_shutdown();
    const address = "https://example.org/books?author=ada#catalog";
    app.browser_address(address);
    const original = browser.pending.?.request.id;
    app.browser_reload();
    const retry = browser.pending orelse return error.ReloadDroppedRequest;
    if (retry.request.id == original or !std.mem.eql(u8, retry.url, address)) return error.WrongReloadTarget;
    fixture_http.redirect(original, 302, "/obsolete");
    if (browser.pending.?.request.id != retry.request.id) return error.StaleRedirect;
    complete(200, "text/html", "<p id=catalog>Books</p>");
    if (browser.history.entries.items.len != 1 or !std.mem.eql(u8, browser.history.current().?, address))
        return error.WrongReloadHistory;
}

fn checkResourcePipeline() !void {
    defer app.browser_shutdown();
    const address = "https://example.org/story";
    const markup =
        \\<link rel=stylesheet href=/print.css media=print>
        \\<link rel=stylesheet href=/off.css disabled>
        \\<link rel=stylesheet href=/a.css><link rel=stylesheet href=/b.css>
        \\<link rel=stylesheet media="(max-width:500px)" href=/small.css>
        \\<div id=panel>Menu</div><img width=160 height=96 src=/pic.png>
        \\<img width=160 height=96 src=/pic.png><div id=end>End</div>
    ;
    app.browser_address(address);
    complete(200, "text/html", markup);
    if (browser.active != 3 or browser.metrics.merged != 1 or browser.metrics.layouts != 0) return error.PipelineStart;
    const first = browser.resources[0].request.id;
    const second = browser.resources[1].request.id;
    const image = browser.resources[2].request.id;
    // Reverse completion order must not change the cascade.
    const hide = "#panel{display:none}";
    const show = "#panel{display:block}";
    const headers = http.Headers{ .control = "public,max-age=3600", .etag = "\"fresh\"" };
    app.browser_network_response(second, 200, null, "text/css", hide, hide.len, null, null, &.{"ignored=x"}, 1, &headers);
    if (!browser.page.?.waiting_styles or browser.metrics.layouts != 0) return error.UnstyledPaint;
    app.browser_network_response(first, 200, null, "text/css", show, show.len, null, null, null, 0, &headers);
    const page = browser.page.?;
    if (page.waiting_styles or browser.metrics.layouts != 1 or page.layout.anchors.contains(page.doc.find("panel").?)) return error.StyleOrder;
    const end = page.doc.find("end").?;
    const before = page.layout.anchors.get(end) orelse return error.MissingAnchor;
    if (before < 96) return error.MissingReservedSize;
    app.browser_network_response(image, 200, null, "image/png", png, png.len, null, null, null, 0, &headers);
    if (app.browser_probe_image_count() != 2 or page.layout.anchors.get(end).? != before) return error.ImageLayoutShift;
    app.browser_address("https://example.org/next");
    complete(200, "text/html", markup);
    if (browser.active != 0 or browser.metrics.hits != 4 or app.browser_probe_image_count() != 2 or browser.metrics.requests != 1) return error.WarmResources;
    app.browser_resize(390);
    const small = browser.firstResource() orelse return error.MissingMediaRequest;
    if (browser.active != 1 or !std.mem.endsWith(u8, small.url, "/small.css")) return error.UnexpectedMediaRequest;
    fixture_http.respond(small.request.id, 200, "text/css", show);
    if (!browser.page.?.layout.anchors.contains(browser.page.?.doc.find("panel").?)) return error.InactiveSmallSheet;
    app.browser_resize(960);
    if (browser.page.?.layout.anchors.contains(browser.page.?.doc.find("panel").?)) return error.ActiveSmallSheet;

    app.browser_reload();
    complete(200, "text/html", markup);
    if (browser.active != 3 or browser.resources[0].stale == null) return error.ReloadSkippedValidation;
    const old = browser.resources[1].request.id;
    app.browser_address("https://example.org/new");
    complete(200, "text/html", "<p id=safe>New</p>");
    fixture_http.respond(old, 200, "text/css", hide);
    if (browser.active != 0 or browser.page.?.doc.find("safe") == null or browser.metrics.layouts != 1) return error.SupersededResource;
}

fn checkCachedValidators() !void {
    defer app.browser_shutdown();
    const markup = "<link rel=stylesheet href=/theme.css><p id=panel>Menu</p>";
    const hide = "#panel{display:none}";
    app.browser_address("https://example.org/first");
    complete(200, "text/html", markup);
    const request = browser.firstResource() orelse return error.MissingStyle;
    app.browser_network_response(request.request.id, 200, null, "text/css", hide, hide.len, null, null, null, 0, &.{
        .control = "no-cache",
        .etag = "\"v1\"",
        .modified = "Wed, 21 Oct 2015 07:28:00 GMT",
    });
    app.browser_address("https://example.org/second");
    complete(200, "text/html", markup);
    const validation = browser.firstResource() orelse return error.SkippedRevalidation;
    const stale = validation.stale orelse return error.LostValidator;
    if (!std.mem.eql(u8, stale.etag, "\"v1\"") or stale.modified.len == 0) return error.BadValidators;
    app.browser_network_response(validation.request.id, 304, null, null, null, 0, null, null, null, 0, &.{ .control = "max-age=300" });
    if (browser.metrics.validated != 1 or browser.page.?.layout.anchors.contains(browser.page.?.doc.find("panel").?)) return error.LostCachedStyle;
    app.browser_address("https://example.org/third");
    complete(200, "text/html", markup);
    if (browser.active != 0 or browser.metrics.hits != 1) return error.LostFreshness;
    app.browser_reload();
    complete(200, "text/html", markup);
    fixture_http.redirect(browser.firstResource().?.request.id, 302, "/another.css");
    const redirected = browser.firstResource() orelse return error.ExpectedRedirect;
    if (redirected.stale != null or redirected.key != null) return error.ForwardedValidators;
    fixture_http.respond(redirected.request.id, 200, "text/css", "");

    app.browser_reload();
    complete(200, "text/html", markup);
    const check = browser.firstResource() orelse return error.MissingValidator;
    app.browser_network_response(check.request.id, 304, null, null, null, 0, null, null, null, 0, &.{ .etag = "\"v2\"" });
    const retry = browser.firstResource() orelse return error.MissingUnconditionalRetry;
    if (retry.stale != null or retry.request.id == check.request.id or browser.metrics.validated != 0)
        return error.RetriedWithWrongValidator;
    fixture_http.respond(check.request.id, 200, "text/css", hide);
    fixture_http.respond(retry.request.id, 200, "text/css", "#panel{display:block}");
    const page = browser.page.?;
    if (page.waiting_styles or !page.layout.anchors.contains(page.doc.find("panel").?)) return error.StaleStyleApplied;
}

fn checkStylesheetBatch() !void {
    defer app.browser_shutdown();
    var markup: std.ArrayList(u8) = .empty;
    defer markup.deinit(allocator);
    const count = nav.max_resources + 2;
    for (0..count) |index| try markup.print(allocator, "<link rel=stylesheet href='/{d}.css'>", .{index});
    try markup.appendSlice(allocator, "<div id=drawer>Menu</div><img src='/photo.png'>");
    app.browser_address("https://example.org/story");
    complete(200, "text/html", markup.items);
    const page = browser.page orelse return error.ArticleMissing;
    if (browser.active != browser.resources.len) return error.SerialStyles;
    for (0..count) |index| {
        const pending = browser.firstResource() orelse return error.MissingStyle;
        if (pending.kind != .css) return error.MissingStyle;
        const rule: []const u8 = if (index + 1 == count) "#drawer{display:none}" else "#drawer{display:block}";
        fixture_http.respond(pending.request.id, 200, "text/css", rule);
    }
    if (page.layout.anchors.contains(page.doc.find("drawer").?)) return error.ExternalRuleIgnored;
    const image = browser.firstResource() orelse return error.MissingArticleImage;
    if (image.kind != .image) return error.MissingArticleImage;
}

fn checkStaticResources() !void {
    defer app.browser_shutdown();
    const url = "https://www.library.co.uk/article";
    const cdn = "https://static.library.co.uk";
    const markup = "<link rel=stylesheet href='" ++ cdn ++ "/theme.css'>" ++
        "<script src='" ++ cdn ++ "/ignore.js'></script>" ++
        "<nav id=drawer>Menu</nav><img src='" ++ cdn ++ "/picture.png'>" ++
        "<img src='" ++ cdn ++ "/redirect.png'>";
    app.browser_address(url);
    complete(200, "text/html", markup);
    const page = browser.page orelse return error.ArticleMissing;
    const style = browser.firstResource() orelse return error.MissingStyle;
    if (style.first_party or style.kind != .css or @import("../browser/resource.zig").allowed(page, .script, cdn ++ "/app.js"))
        return error.StaticResourcePermissions;
    const css_bytes = try allocator.alloc(u8, 300 * 1024);
    defer allocator.free(css_bytes);
    @memset(css_bytes, ' ');
    const rule = "#drawer { display: none }";
    @memcpy(css_bytes[css_bytes.len - rule.len ..], rule);
    fixture_http.respond(style.request.id, 200, "text/css", css_bytes);
    if (page.layout.anchors.contains(page.doc.find("drawer").?)) return error.ExternalRuleIgnored;
    const image = browser.firstResource() orelse return error.MissingArticleImage;
    if (image.first_party or !std.mem.eql(u8, image.url, cdn ++ "/picture.png")) return error.UnexpectedImage;
    fixture_http.respond(image.request.id, 200, "image/png", png);
    const redirect = browser.firstResource() orelse return error.MissingStaticRedirect;
    fixture_http.redirect(redirect.request.id, 302, "https://www.library.co.uk/image");
    const returned = browser.firstResource() orelse return error.StaticRedirectFailed;
    if (returned.first_party) return error.StaticRedirectGainedCookies;
    fixture_http.redirect(returned.request.id, 302, "https://another.co.uk/image");
    if (browser.firstResource() != null or app.browser_probe_image_count() != 1) return error.UnexpectedStaticResources;

    app.browser_reload();
    fixture_http.document(browser.pending.?.request.id, markup, "default-src 'self'");
    if (browser.firstResource() != null) return error.ExpandedCspOrigins;
    app.browser_reload();
    complete(200, "text/html", "<meta http-equiv=Content-Security-Policy content=\"img-src 'self'\">" ++ markup);
    if (browser.firstResource() != null) return error.ExpandedMetaCspOrigins;
}

fn checkVectorResources() !void {
    defer app.browser_shutdown();
    app.browser_address("https://example.org/stories/list");
    complete(200, "text/html",
        \\<link rel="stylesheet" href="/theme.css"><img src="/badge.svg" width="18" height="18">
        \\<a id="first" href="/one"><div class="icon"></div></a>
        \\<a id="second" href="/two"><div class="icon"></div></a>
    );
    const theme = browser.firstResource() orelse return error.ExpectedTheme;
    fixture_http.redirect(theme.request.id, 302, "/assets/style.css");
    const redirected = browser.firstResource() orelse return error.ExpectedThemeRedirect;
    const rule = ".icon{background:url('icon.svg'),linear-gradient(transparent,transparent);background-size:10px;width:10px;height:10px}";
    fixture_http.respond(redirected.request.id, 200, "text/css", rule);
    const vector = "<svg viewBox='0 0 8 8'><path fill='#999' d='M0 8L4 0L8 8Z'/></svg>";
    const badge = browser.firstResource() orelse return error.MissingBadge;
    if (!std.mem.eql(u8, badge.url, "https://example.org/badge.svg")) return error.WrongBadge;
    fixture_http.respond(badge.request.id, 200, "image/svg+xml", vector);
    const icon = browser.firstResource() orelse return error.MissingBackground;
    if (!std.mem.eql(u8, icon.url, "https://example.org/assets/icon.svg")) return error.WrongStylesheetBase;
    fixture_http.respond(icon.request.id, 200, "image/svg+xml", vector);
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
    defer app.browser_shutdown();
    const origin = "https://127.0.0.1:8443";
    if (!app.browser_set_script_origin(origin)) return error.CookieOriginSetupFailed;

    app.browser_address(origin ++ "/app/start");
    const initial = browser.pending.?.request.id;
    app.browser_response_with_headers(initial, 302, "/app/next", null, null, 0, null, null, &.{"sid=local; Secure; HttpOnly; SameSite=Strict; Path=/app"}, 1);
    const next = browser.pending orelse return error.CookieRedirectMissing;
    const cookie = browser.requestCookie(next.url, next.first_party) orelse return error.CookieRedirectHeaderMissing;
    defer allocator.free(cookie);
    if (!std.mem.eql(u8, cookie, "sid=local")) return error.CookieRedirectHeaderWrong;
    if (browser.requestCookie(origin ++ "/elsewhere", true) != null) return error.CookiePathScopeLost;
    if (browser.requestCookie("https://127.0.0.1:9443/app/next", true) != null) return error.CookieOriginScopeLost;
    app.browser_response_with_headers(initial, 200, null, "text/html", null, 0, null, null, &.{"sid=stale; Path=/app"}, 1);
    fixture_http.redirect(next.request.id, 302, "https://example.org/bounce");
    const external = browser.pending orelse return error.CrossSiteRedirectMissing;
    fixture_http.redirect(external.request.id, 302, origin ++ "/app/final");
    const returned = browser.pending orelse return error.ReturnRedirectMissing;
    if (returned.first_party or browser.requestCookie(returned.url, returned.first_party) != null)
        return error.CrossSiteRedirectCookieLeak;
    const html_bytes = "<title>Cookie fixture</title><a href='/app/final'>Back</a>";
    app.browser_response_with_headers(returned.request.id, 200, null, "text/html", html_bytes, html_bytes.len, null, "script-src 'none'", &.{"sid=cross-site; Path=/app"}, 1);
    const remaining = browser.requestCookie(origin ++ "/app/final", true) orelse return error.CookieUnexpectedlyRemoved;
    defer allocator.free(remaining);
    if (!std.mem.eql(u8, remaining, "sid=local")) return error.UnrelatedResponseStoredCookie;

    app.browser_address(origin ++ "/app/final");
    app.browser_response_with_headers(browser.pending.?.request.id, 200, null, "text/html", html_bytes, html_bytes.len, null, "script-src 'none'", &.{"sid=; Path=/app; Max-Age=0"}, 1);
    if (browser.requestCookie(origin ++ "/app/final", true) != null) return error.CookieDeletionFailed;
}

fn checkImageSources() !void {
    defer app.browser_shutdown();
    app.browser_address("https://archive.example/gallery");
    complete(200, "text/html", @embedFile("fixtures/image-results.html"));
    const page = browser.page orelse return error.NoImageDocument;
    if (page.script.active() or !std.mem.eql(u8, page.doc.title, "Image result fixture"))
        return error.ImageDocumentReplaced;
    var remote: usize = 0;
    while (browser.firstResource()) |resource| {
        if (resource.kind != .image or browser.isScriptOrigin(resource.url)) return error.UnexpectedImageRequest;
        if (remote == 0) {
            if (!std.mem.eql(u8, resource.url, "https://archive.example/logo.png")) return error.MissingLogo;
        } else if (!nav.sameOrigin(page.url, resource.url)) return error.UnexpectedImageOrigin;
        remote += 1;
        fixture_http.respond(resource.request.id, 200, "image/png", png);
    }
    if (remote != 10 or app.browser_probe_image_count() != 10) return error.IncorrectImageSourceSelection;
}

fn clickDocumentLink(id: []const u8) !void {
    const page = browser.page orelse return error.NoLinkDocument;
    const node = page.doc.find(id) orelse return error.MissingLink;
    for (page.layout.hits.items) |hit| {
        if (hit.node != node) continue;
        app.browser_click(hit.rect.x + 1, hit.rect.y + 1);
        return;
    }
    return error.LinkNotPainted;
}

fn checkPagedImages() !void {
    defer app.browser_shutdown();
    const origin = "https://archive.example";
    const first = origin ++ "/search?type=photo&q=cats";
    const second = first ++ "&cursor=A%2BB%3D";
    const markup = @embedFile("fixtures/paged-images.html");
    app.browser_address(first);
    complete(200, "text/html", markup);
    const page = browser.page orelse return error.NoPagedDocument;
    if (page.script.active() or page.doc.images.items.len != 20 or !std.mem.eql(u8, page.doc.title, "Photo archive")) return error.MissingGallery;
    const stylesheet = browser.firstResource() orelse return error.NoArchiveStylesheet;
    if (!std.mem.eql(u8, stylesheet.url, origin ++ "/collection/theme.css")) return error.WrongStylesheetBase;
    app.browser_response(stylesheet.request.id, 200, null, "text/css", "", 0, null);
    const labels = try page.doc.textContent(allocator, 0);
    defer allocator.free(labels);
    if (std.mem.indexOf(u8, labels, "Orange tabby") == null) return error.MissingGalleryCaption;
    var fetched: usize = 0;
    while (browser.firstResource()) |resource| {
        fetched += 1;
        var buffer: [128]u8 = undefined;
        const expected = try std.fmt.bufPrint(&buffer, origin ++ "/collection/cat{d}.jpg", .{fetched});
        if (resource.kind != .image or !std.mem.eql(u8, resource.url, expected) or browser.isScriptOrigin(resource.url))
            return error.UnexpectedThumbnailRequest;
        fixture_http.respond(resource.request.id, 200, "image/png", png);
    }
    if (fetched != 20 or app.browser_probe_image_count() != 20) return error.GalleryMissingImages;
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
    app.browser_resize(340);
    if (page.layout.height <= wide_height or app.browser_probe_image_count() != 20) return error.GalleryNotResponsive;
    for (page.layout.commands.items) |command| {
        if (command.content == .image and (command.rect.x < 0 or command.rect.x + command.rect.width > 340))
            return error.GalleryOutsideWindow;
    }
    if (app.browser_has_page_link(false) or !app.browser_has_page_link(true)) return error.WrongPageRelations;
    try clickDocumentLink("more");
    const next = browser.pending orelse return error.NoNextRequest;
    if (next.first_party or !std.mem.eql(u8, next.url, second)) return error.WrongNextRequest;
    const last = "<title>Last page</title><link rel='Previous' href='?type=photo&amp;q=cats'>" ++
        "<a id=older href='?type=photo&amp;q=cats'>Earlier</a>";
    complete(200, "text/html", last);
    if (browser.page.?.layout.hits.items.len != 1 or app.browser_has_page_link(true) or !app.browser_has_page_link(false))
        return error.WrongLastPageLinks;
    app.browser_follow_page_link(true);
    if (browser.pending != null) return error.InventedNextPage;
    app.browser_follow_page_link(false);
    if (!std.mem.eql(u8, browser.pending.?.url, first)) return error.WrongPreviousRequest;
    complete(200, "text/html", markup);
    app.browser_step(false);
    if (!std.mem.eql(u8, browser.pending.?.url, second)) return error.WrongPageHistory;
    complete(200, "text/html", last);
    app.browser_step(true);
    if (!std.mem.eql(u8, browser.pending.?.url, first)) return error.WrongPageHistory;
    complete(200, "text/html", markup);
    const restored = browser.page.?;
    const restored_style = browser.firstResource() orelse return error.NoArchiveStylesheet;
    app.browser_response(restored_style.request.id, 200, null, "text/css", "", 0, null);
    const input = restored.doc.find("query") orelse return error.MissingGalleryQuery;
    const rect = restored.layout.fieldRect(input) orelse return error.MissingGalleryField;
    app.browser_click(rect.x + 1, rect.y + 1);
    app.browser_form_edit(input, "orange cats");
    if (!app.browser_form_key(3)) return error.GalleryEnterFailed;
    const request = browser.pending orelse return error.NoGallerySubmission;
    if (request.first_party or !std.mem.eql(u8, request.url, origin ++ "/search?type=photo&q=orange+cats"))
        return error.GalleryQueryLost;
}

fn checkIconSubmit() !void {
    defer app.browser_shutdown();

    app.browser_address("https://fixture.example/books");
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
        app.browser_resize(width);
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
    app.browser_click(input.x + 2, input.y + 2);
    app.browser_form_edit(query, "tabby cats");
    app.browser_click(button.x + 19, button.y + 18);
    const request = browser.pending orelse return error.IconClickFailed;
    if (!std.mem.eql(u8, request.url, "https://fixture.example/lookup?term=tabby+cats&action="))
        return error.IncorrectIconSubmission;
}

fn checkFocusedEditor() !void {
    defer app.browser_shutdown();
    app.browser_address("https://fixture.example/inputs");
    complete(200, "text/html",
        \\<style>
        \\form{position:relative;padding-right:38px}
        \\.entry{height:35px;padding:0 25px 0 8px;border:1px solid #aaa}
        \\input{width:100%;height:100%;border:0;padding:0;font-size:18px;font-family:monospace;color:#335577}
        \\button{position:absolute;right:0;top:0;width:38px;height:37px}
        \\</style><form><div class=entry><input id=q></div><button id=go>Go</button></form>
    );
    const page = browser.page orelse return error.MissingFormPage;
    const query = page.doc.find("q").?;
    const submit = page.doc.find("go").?;
    for ([_]f32{ 1000, 390 }) |width| {
        app.browser_resize(width);
        const input = page.layout.fieldRect(query) orelse return error.MissingInput;
        const button = page.layout.fieldRect(submit) orelse return error.MissingSubmit;
        app.browser_click(input.x + 1, input.y + 1);
        const editor = @import("../layout/paint.zig").editor(&page.layout, &page.doc, width, query) orelse return error.MissingEditor;
        if (browser.focused_field != query or editor.font.size != 18 or editor.color != 0xff335577)
            return error.WrongEditorStyle;
        if (input.x + input.width + 26 != button.x or editor.rect.x < input.x or
            editor.rect.x + editor.rect.width > input.x + input.width or
            @abs(editor.rect.y + editor.rect.height / 2 - input.y - input.height / 2) > 0.01)
            return error.MisalignedEditor;
        if (!std.meta.eql(page.layout.fieldRect(submit).?, button)) return error.ButtonMovedOnFocus;
    }
    if (!app.browser_form_key(4) or browser.focused_field != null) return error.EditorDidNotClose;
    if (!app.browser_form_key(1) or browser.focused_field != query) return error.TabSkippedFirstField;
    if (!app.browser_form_key(1) or browser.focused_field != submit) return error.TabSkippedSubmit;
    if (app.browser_form_key(1) or browser.focused_field != null) return error.TabTrappedFocus;
    if (!app.browser_form_key(2) or browser.focused_field != submit) return error.BacktabSkippedSubmit;
    if (!app.browser_form_key(2) or browser.focused_field != query) return error.BacktabSkippedFirstField;
    if (app.browser_form_key(2) or browser.focused_field != null) return error.BacktabTrappedFocus;
}

fn checkHttpErrorDocuments() !void {
    defer app.browser_shutdown();
    const origin = "https://www.example.org";
    const markup =
        \\<title>Access check</title><script nonce="abc">throw Error()</script>
        \\<img src="https://cdn.example.org/icon.png">
        \\<form action="/confirm" method="post"><input id="answer" name="answer"><button>Continue</button></form>
    ;
    for ([_]c_uint{ 403, 429, 503 }) |status| {
        app.browser_address(origin ++ "/restricted");
        app.browser_response_with_headers(browser.pending.?.request.id, status, null, "text/html; charset=utf-8", markup.ptr, markup.len, null, "img-src 'self'; script-src 'nonce-abc'", &.{"sid=public; Secure"}, 1);
        const page = browser.page orelse return error.MissingHttpDocument;
        if (page.http_status != status or !std.mem.eql(u8, page.doc.title, "Access check")) return error.WrongHttpDocument;
        if (page.script.active() or browser.firstResource() != null or browser.cookies.cookies.items.len != 0)
            return error.HttpDocumentPolicyChanged;
    }
    const page = browser.page.?;
    const answer = page.doc.find("answer") orelse return error.MissingAnswer;
    const rect = page.layout.fieldRect(answer) orelse return error.MissingInput;
    app.browser_click(rect.x + 1, rect.y + 1);
    app.browser_form_edit(answer, "example");
    if (!app.browser_form_key(3)) return error.AnswerNotSubmitted;
    const request = browser.pending orelse return error.NoAnswerRequest;
    if (!std.mem.eql(u8, request.url, origin ++ "/confirm") or !std.mem.eql(u8, request.body orelse "", "answer=example"))
        return error.WrongAnswerRequest;
    complete(403, "application/octet-stream", "binary");
    if (browser.page != page or browser.pending != null) return error.BinaryErrorReplacedPage;

    const literal = "<img src='/logo.png'>&amp;\n<script>throw Error()</script>";
    for ([_][*:0]const u8{ "text/plain; charset=utf-8", "application/json", "Application/Problem+JSON" }) |mime| {
        app.browser_address(origin ++ "/status");
        const body = if (nav.mimeIs(std.mem.span(mime), "text/plain")) literal else "{\"error\":\"<b>Denied</b>\"}";
        complete(502, mime, body);
        const response = browser.page orelse return error.MissingErrorBody;
        if (response.http_status != 502 or response.script.active() or browser.firstResource() != null or response.layout.commands.items.len == 0)
            return error.TextErrorNotRendered;
        const text = try response.doc.textContent(allocator, 0);
        defer allocator.free(text);
        if (!std.mem.eql(u8, text, body)) return error.TextErrorParsedAsHtml;
    }
}

fn checkFormNavigation() !void {
    defer app.browser_shutdown();

    app.browser_address("https://fixture.example/home");
    complete(200, "text/html", "<style>.search{width:496px}</style><form action=/search><table><tr><td>" ++
        "<input type=hidden name=language value=en><input id=query name=q class=search required>" ++
        "</td><td><input id=search type=submit name=go value=Search></td></tr></table></form>" ++
        "<form method=post action=/submit><label>Save a note <input id=note name=note></label>" ++
        "<button id=save>Save</button></form>");
    const page = browser.page orelse return error.FormPageDidNotLoad;
    const query = page.doc.find("query") orelse return error.NoFormField;
    const query_rect = page.layout.fieldRect(query) orelse return error.NoFormInputLayout;
    if (query_rect.width < 200) return error.SearchInputTooNarrow;
    app.browser_click(query_rect.x + 1, query_rect.y + 1);
    if (browser.focused_field != query) return error.FormInputDidNotFocus;
    if (!app.browser_form_key(3) or browser.pending != null) return error.EmptyRequiredFormSubmitted;
    app.browser_form_edit(query, "Zig & macOS");
    if (!app.browser_form_key(3)) return error.EnterDidNotSubmit;
    const get = browser.pending orelse return error.FormGetNotSent;
    if (!std.mem.eql(u8, get.url, "https://fixture.example/search?language=en&q=Zig+%26+macOS&go=Search") or get.body != null)
        return error.IncorrectGetSubmission;

    const note = page.doc.find("note").?;
    const note_rect = page.layout.fieldRect(note).?;
    app.browser_click(note_rect.x + 1, note_rect.y + 1);
    app.browser_form_edit(note, "A note");
    const save = page.layout.fieldRect(page.doc.find("save").?).?;
    app.browser_click(save.x + 1, save.y + 1);
    const post = browser.pending orelse return error.FormPostNotSent;
    if (!std.mem.eql(u8, post.url, "https://fixture.example/submit") or
        !std.mem.eql(u8, post.body orelse return error.MissingPostBody, "note=A+note")) return error.IncorrectPostSubmission;
    fixture_http.redirect(post.request.id, 307, "/again");
    const redirected_post = browser.pending orelse return error.FormRedirectLost;
    if (!std.mem.eql(u8, redirected_post.url, "https://fixture.example/again") or
        !std.mem.eql(u8, redirected_post.body orelse return error.MissingPostBody, "note=A+note")) return error.PostRedirectChangedMethod;
    fixture_http.redirect(redirected_post.request.id, 303, "/thanks");
    const redirected_get = browser.pending orelse return error.FormRedirectLost;
    if (!std.mem.eql(u8, redirected_get.url, "https://fixture.example/thanks") or redirected_get.body != null)
        return error.SeeOtherDidNotBecomeGet;
    complete(200, "text/html", "<title>Thanks</title><p>Saved");
    if (browser.page == null or !std.mem.eql(u8, browser.page.?.doc.title, "Thanks")) return error.FormResponseDidNotCommit;
}

fn checkNavigation() !void {
    defer app.browser_shutdown();
    app.browser_start();
    app.browser_reload();
    app.browser_step(false);
    app.browser_step(true);
    if (browser.page != null or browser.pending != null or browser.history.current() != null or
        browser.active != 0 or browser.sequence != 0) return error.StartupShouldBeBlank;

    const first_url = "https://fixture.example/first";
    const first_page = "<title>First</title><p>First visit</p>";
    app.browser_address(first_url);
    complete(200, "text/html", first_page);
    if (browser.page == null or browser.page.?.layout.commands.items.len == 0) return error.NoInitialLayout;
    if (browser.history.step(false) != null) return error.BlankStartupInHistory;
    if (@import("../layout/paint.zig").measure(" ", .{}) <= 0) return error.NativeFontLostSpace;
    app.browser_address("fixture.example/a");
    const stale = browser.pending.?.request.id;
    app.browser_address("https://fixture.example/b");
    const initial = browser.pending.?.request.id;
    const simple = "<title>Old response</title><h1>Old content</h1>";
    fixture_http.respond(stale, 200, "text/html", simple);
    if (browser.pending.?.request.id != initial) return error.StaleResponseCommitted;
    fixture_http.redirect(initial, 302, "/reading/");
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
    if (page.script.active() or page.doc.scripts.items.len != 0) return error.NetworkDocumentEnabledScripts;
    const content = page.doc.find("content") orelse return error.MissingDocumentNode;
    const contents = try page.doc.textContent(allocator, content);
    defer allocator.free(contents);
    if (!std.mem.eql(u8, contents, "Hello from a network fixture")) return error.NetworkDocumentChanged;
    const resource = browser.firstResource() orelse return error.NoStylesheetRequest;
    if (!std.mem.eql(u8, resource.url, "https://fixture.example/reading/site.css"))
        return error.StylesheetDestinationWrong;
    const css = "p { color: #abc; font-size: 20px }";
    fixture_http.respond(resource.request.id, 200, "text/css", css);
    const png_request = browser.firstResource() orelse return error.NoImageRequest;
    if (!std.mem.eql(u8, png_request.url, "https://fixture.example/reading/dot.png"))
        return error.UnexpectedSubresourceRequest;
    const dot_png =
        "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52\x00\x00\x00\x02\x00\x00\x00\x01" ++
        "\x08\x02\x00\x00\x00\x7b\x40\xe8\xdd\x00\x00\x00\x0f\x49\x44\x41\x54\x78\x9c\x63\xf8\xcf\xc0\xc0" ++
        "\xf0\x9f\x01\x00\x07\xff\x01\xff\x01\x7f\x89\xa7\x00\x00\x00\x00\x49\x45\x4e\x44\xae\x42\x60\x82";
    fixture_http.respond(png_request.request.id, 200, "image/png", dot_png);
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
    app.browser_click(jump.rect.x + 1, jump.rect.y + 1);
    if (browser.page != page or browser.pending != null or
        !std.mem.eql(u8, browser.history.current().?, "https://fixture.example/reading/#content"))
        return error.AnchorRefetchedDocument;
    const next = link orelse return error.LinkNotInteractive;
    const preview = app.browser_link_at(next.rect.x + 1, next.rect.y + 1) orelse return error.LinkPreviewMissing;
    if (!std.mem.eql(u8, std.mem.span(preview), "https://fixture.example/reading/next") or browser.pending != null)
        return error.WrongLinkPreview;
    app.browser_click(next.rect.x + 1, next.rect.y + 1);
    if (!std.mem.eql(u8, browser.pending.?.url, "https://fixture.example/reading/next"))
        return error.LinkDestinationWrong;

    complete(404, "text/html", "");
    if (browser.page != page or browser.pending != null) return error.FailureReplacedCurrentPage;
    app.browser_address("https://fixture.example/loop");
    for (0..nav.max_redirects + 1) |_| {
        fixture_http.redirect(browser.pending.?.request.id, 302, "/loop");
    }
    if (browser.pending != null or browser.page != page) return error.RedirectLoopContinued;

    app.browser_address("https://fixture.example/oversized");
    const oversized = try allocator.alloc(u8, nav.max_document + 1);
    defer allocator.free(oversized);
    @memset(oversized, ' ');
    complete(200, "text/html", oversized);
    if (browser.pending != null or browser.page != page) return error.OversizeDocumentCommitted;

    app.browser_step(false);
    if (browser.pending != null or browser.page != page or nav.fragment(browser.history.current().?) != null)
        return error.AnchorBackRefetchedDocument;
    app.browser_step(false);
    const previous = browser.pending orelse return error.NoPreviousPage;
    if (!std.mem.eql(u8, previous.url, first_url)) return error.WrongPreviousPage;
    complete(200, "text/html", first_page);
    if (!std.mem.eql(u8, browser.history.current().?, first_url)) return error.BackDidNotReturnToFirstPage;
    app.browser_step(true);
    complete(200, "text/html", remote);
    if (!std.mem.eql(u8, browser.history.current().?, "https://fixture.example/reading/"))
        return error.ForwardDidNotReturnToPage;
    app.browser_reload();
    complete(200, "text/html", remote);
    if (browser.history.entries.items.len != 3) return error.ReloadChangedHistoryLength;
    app.browser_resize(460);
    const waiting = browser.firstResource() orelse return error.MissingStyle;
    if (!browser.page.?.waiting_styles or browser.metrics.layouts != 0) return error.PrematureLayout;
    app.browser_response(waiting.request.id, 503, null, null, null, 0, null);
    if (browser.page.?.layout.width != 460 or browser.metrics.layouts != 1) return error.DeferredResize;
    if (browser.width != 460 or browser.page.?.layout.height <= 0) return error.ResizeDidNotReflow;
}
