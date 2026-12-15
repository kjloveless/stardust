const std = @import("std");
const nav = @import("navigation.zig");
const commons = @import("commons_images.zig");
const html = @import("document.zig");

const Allocator = std.mem.Allocator;
const endpoint = "https://www.google.com/search?udm=2&q=";
const heading = "<!doctype html><title>Google Images</title><h1>Google Images</h1>";
pub const retry_link = "stardust:search-google-images";
const actions = "<p><a href='" ++ retry_link ++ "'>Search Google Images in Stardust</a></p>" ++
    "<p><a href='" ++ commons.fallback_link ++ "'>Search Wikimedia Commons in Stardust</a></p>";
pub const startup_page = heading ++ "<p>This search needs Google’s startup script. Continue to run it for this image search.</p>" ++ actions;
pub const policy_page = "<!doctype html><title>Google Images — startup policy unsupported</title><h1>Google Images</h1><p>Stardust could not run the startup scripts under the policy supplied by Google.</p>" ++ actions;
pub const idle_page = "<!doctype html><title>Google Images — startup ended</title><h1>Google Images</h1><p>The startup finished without loading image results.</p>" ++ actions;
pub const repeated_startup_page = "<!doctype html><title>Google Images — startup repeated</title><h1>Google Images</h1><p>Google returned its startup page again after Stardust ran it.</p>" ++ actions;
pub const rate_limit_page = "<!doctype html><title>Google Images — request limited</title><h1>Google Images</h1><p>Google is limiting requests from this connection (HTTP 429).</p>" ++ actions;
pub const unsupported_page = "<!doctype html><title>Google Images — unsupported browser</title><h1>Google Images</h1><p>Google says it does not support this browser.</p>" ++ actions;

pub fn verification(url: []const u8) bool {
    const uri = nav.checked(url) catch return false;
    const path = uri.path.percent_encoded;
    if (!nav.sameOrigin(url, "https://www.google.com") or !std.mem.startsWith(u8, path, "/sorry/")) return false;
    // Native URL loaders can normalize dot segments before sending a request.
    var segments = std.mem.splitScalar(u8, path, '/');
    while (segments.next()) |part| {
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or std.mem.indexOfScalar(u8, part, '%') != null)
            return false;
    }
    return true;
}

pub fn hasVerificationWidget(doc: *const html.Document) bool {
    for (doc.nodes.items) |node| {
        var classes = std.mem.tokenizeAny(u8, node.class, " \t\r\n\x0c");
        while (classes.next()) |class| {
            if (std.mem.eql(u8, class, "g-recaptcha")) return true;
        }
        if (node.tag == .script and (std.mem.startsWith(u8, node.src, "/recaptcha/") or
            std.mem.startsWith(u8, node.src, "https://www.google.com/recaptcha/"))) return true;
    }
    return false;
}

// This exception only controls which cross-origin requests may leave the
// browser. Image selection, layout and link handling belong to the engine.
pub fn allowsImage(document_url: []const u8, target: []const u8) bool {
    return searchQuery(document_url) != null and thumbnailEndpoint(target);
}

fn thumbnailEndpoint(url: []const u8) bool {
    const uri = nav.checked(url) catch return false;
    const host = uri.host.?.percent_encoded;
    const prefix = "encrypted-tbn";
    if (host.len != prefix.len + 1 + ".gstatic.com".len or
        !std.ascii.startsWithIgnoreCase(host, prefix) or host[prefix.len] < '0' or host[prefix.len] > '3' or
        !std.ascii.eqlIgnoreCase(host[prefix.len + 1 ..], ".gstatic.com") or
        (uri.port orelse 443) != 443 or !std.mem.eql(u8, uri.path.percent_encoded, "/images")) return false;
    const query = uri.query orelse return false;
    var params = std.mem.splitScalar(u8, query.percent_encoded, '&');
    while (params.next()) |param| {
        if (std.ascii.startsWithIgnoreCase(param, "q=tbn:") or std.ascii.startsWithIgnoreCase(param, "q=tbn%3a")) return true;
    }
    return false;
}

pub fn searchAddress(allocator: Allocator, input: []const u8) !?[]u8 {
    const address = std.mem.trim(u8, input, " \t\r\n");
    const keyword = "images ";
    if (!std.ascii.startsWithIgnoreCase(address, keyword)) return null;
    if (address.len > nav.max_url) return error.InvalidUrl;
    const query = std.mem.trim(u8, address[keyword.len..], " \t\r\n");
    if (query.len == 0) return error.InvalidUrl;

    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    try result.appendSlice(allocator, endpoint);
    const hex = "0123456789ABCDEF";
    for (query) |byte| {
        switch (byte) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '.', '_', '~' => try result.append(allocator, byte),
            ' ' => try result.append(allocator, '+'),
            else => try result.appendSlice(allocator, &.{ '%', hex[byte >> 4], hex[byte & 15] }),
        }
        if (result.items.len > nav.max_url) return error.InvalidUrl;
    }
    return try result.toOwnedSlice(allocator);
}

pub fn searchQuery(url: []const u8) ?[]const u8 {
    const uri = nav.checked(url) catch return null;
    const host = uri.host.?.percent_encoded;
    if ((uri.port orelse 443) != 443 or !std.mem.eql(u8, uri.path.percent_encoded, "/search")) return null;
    if (!std.ascii.eqlIgnoreCase(host, "google.com") and !std.ascii.eqlIgnoreCase(host, "www.google.com") and
        !std.ascii.eqlIgnoreCase(host, "images.google.com")) return null;

    const raw_query = uri.query orelse return null;
    var pairs = std.mem.splitScalar(u8, raw_query.percent_encoded, '&');
    var images = false;
    var query: ?[]const u8 = null;
    while (pairs.next()) |pair| {
        if (std.mem.eql(u8, pair, "tbm=isch") or std.mem.eql(u8, pair, "udm=2")) images = true;
        if (std.mem.startsWith(u8, pair, "q=")) {
            if (query != null or pair.len == 2) return null;
            query = pair[2..];
        }
    }
    return if (images) query else null;
}

// Only user-initiated GETs from a Google search page can start this flow.
// In particular /sorry/ forms must continue their existing verification.
pub fn searchAction(from: []const u8, target: []const u8) bool {
    if (searchQuery(target) == null) return false;
    if (!nav.sameOrigin(from, "https://www.google.com") and !nav.sameOrigin(from, "https://images.google.com") and
        !nav.sameOrigin(from, "https://google.com")) return false;
    const uri = nav.checked(from) catch return false;
    const path = uri.path.percent_encoded;
    for ([_][]const u8{ "", "/", "/search", "/imghp", "/webhp", "/images" }) |page| {
        if (std.mem.eql(u8, path, page)) return true;
    }
    return false;
}

// Keep the original request, including any opaque continuation parameters.
// Alias hosts need a new request on the origin permitted for startup.
pub fn retryAddress(allocator: Allocator, url: []const u8) ![]u8 {
    const query = searchQuery(url) orelse return error.InvalidUrl;
    if (nav.sameOrigin(url, "https://www.google.com")) return allocator.dupe(u8, url);
    const result = try std.mem.concat(allocator, u8, &.{ endpoint, query });
    errdefer allocator.free(result);
    _ = try nav.checked(result);
    return result;
}

fn decodeQuery(buffer: *[nav.max_url]u8, encoded: []const u8) []const u8 {
    const value = buffer[0..encoded.len];
    @memcpy(value, encoded);
    std.mem.replaceScalar(u8, value, '+', ' ');
    return std.Uri.percentDecodeInPlace(value);
}

// A return navigation can re-encode form spaces and UTF-8 bytes.
pub fn matchesSearch(expected: []const u8, url: []const u8) bool {
    if (expected.len > nav.max_url or !nav.sameOrigin(url, "https://www.google.com")) return false;
    const actual = searchQuery(url) orelse return false;
    if (std.mem.eql(u8, expected, actual)) return true;
    var left: [nav.max_url]u8 = undefined;
    var right: [nav.max_url]u8 = undefined;
    return std.mem.eql(u8, decodeQuery(&left, expected), decodeQuery(&right, actual));
}

// A noscript warning can coexist with a complete static document. Prefer
// the document over starting a worker when it already supplies images.
pub fn blocked(allocator: Allocator, url: []const u8, response: []const u8) bool {
    if (searchQuery(url) == null or (!unsupported(response) and !startup(response))) return false;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const doc = html.Document.parse(arena.allocator(), response, false) catch return false;
    return doc.images.items.len == 0;
}

pub fn unsupported(response: []const u8) bool {
    return std.mem.indexOf(u8, response, "Update your browser") != null and
        std.mem.indexOf(u8, response, "browser isn't supported anymore") != null;
}

pub fn startup(response: []const u8) bool {
    if (std.mem.indexOf(u8, response, "<noscript>")) |start| {
        const tail = response[start + "<noscript>".len ..];
        const end = std.mem.indexOf(u8, tail, "</noscript>") orelse return false;
        return std.mem.indexOf(u8, tail[0..end], "/httpservice/retry/enablejs?") != null;
    }
    return false;
}

test "detect startup responses on recognized Google Images search URLs" {
    const basic = "https://www.google.com/search?q=cats+%26+kittens&tbm=isch&gbv=1";
    const modern = "https://www.google.com/search?q=cats&udm=2";
    const update = "<h1>Update your browser</h1><p>Your browser isn't supported anymore.</p>";
    const javascript = "<noscript><meta content='0;url=/httpservice/retry/enablejs?sei=sample'></noscript>";
    try std.testing.expect(blocked(std.testing.allocator, basic, update));
    try std.testing.expect(blocked(std.testing.allocator, modern, javascript));
    try std.testing.expect(!blocked(std.testing.allocator, modern, "<img src=kitten.jpg>"));
    try std.testing.expect(!blocked(std.testing.allocator, "https://www.google.com/search?q=cats", update));
    try std.testing.expect(!blocked(std.testing.allocator, "https://www.google.com.example.org/search?q=cats&udm=2", update));
    try std.testing.expect(!blocked(std.testing.allocator, "https://www.google.com:8443/search?q=cats&udm=2", javascript));
    try std.testing.expect(searchQuery("https://www.google.com/search?udm=2&q=cats&q=dogs") == null);
}

test "verification navigation stays on the Google HTTPS origin" {
    try std.testing.expect(verification("https://www.google.com/sorry/index?continue=search"));
    try std.testing.expect(!verification("https://www.google.com.example.org/sorry/index"));
    try std.testing.expect(!verification("https://www.google.com:444/sorry/index"));
    try std.testing.expect(!verification("https://www.google.com/sorry-example/"));
    try std.testing.expect(!verification("https://www.google.com/sorry/../search"));
    try std.testing.expect(!verification("https://www.google.com/sorry/%2e%2e/search"));
    try std.testing.expect(!verification("http://www.google.com/sorry/index"));
}

test "verification can resume only the original Google Images query" {
    const expected = "cats+%2B+caf%C3%A9";
    try std.testing.expect(matchesSearch(expected, "https://www.google.com/search?tbm=isch&q=cats%20%2b%20caf%c3%a9"));
    try std.testing.expect(!matchesSearch(expected, "https://www.google.com/search?udm=2&q=cats+++caf%C3%A9"));
    try std.testing.expect(!matchesSearch("cats", "https://www.google.com/search?q=cats"));
    try std.testing.expect(!matchesSearch("cats", "https://www.google.com/search?udm=2&q=dogs"));
    try std.testing.expect(!matchesSearch("cats", "https://images.google.com/search?udm=2&q=cats"));
}

test "verification detection uses widget markup, not page text or query strings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try html.Document.parse(a, "<p>reCAPTCHA</p><input type=hidden value=recaptcha>", false);
    const widget = try html.Document.parse(a, "<div class='check g-recaptcha widget'></div>", false);
    const script = try html.Document.parse(a, "<script src='https://www.google.com/recaptcha/enterprise.js' async></script>", false);
    try std.testing.expect(!hasVerificationWidget(&text));
    try std.testing.expect(hasVerificationWidget(&widget));
    try std.testing.expect(hasVerificationWidget(&script));
}

test "explicit image searches encode user text" {
    const a = std.testing.allocator;
    try std.testing.expect((try searchAddress(a, "example.com")) == null);
    const address = (try searchAddress(a, "Images cats & café")).?;
    defer a.free(address);
    try std.testing.expectEqualStrings("https://www.google.com/search?udm=2&q=cats+%26+caf%C3%A9", address);
}

test "Google thumbnail endpoint identity" {
    try std.testing.expect(thumbnailEndpoint("https://encrypted-tbn0.gstatic.com/images?q=tbn:cat"));
    try std.testing.expect(thumbnailEndpoint("https://ENCRYPTED-TBN3.GSTATIC.COM:443/images?usqp=CAU&q=tbn%3Acat"));
    for ([_][]const u8{
        "https://encrypted-tbn0.gstatic.com.example.com/images?q=tbn:cat",
        "https://www.gstatic.com/images?q=tbn:cat",
        "https://encrypted-tbn0.gstatic.com:443/other?q=tbn:cat",
        "https://encrypted-tbn0.gstatic.com/images?q=other",
        "https://encrypted-tbn0.gstatic.com:8443/images?q=tbn:cat",
        "https://test@encrypted-tbn0.gstatic.com/images?q=tbn:cat",
    }) |url| try std.testing.expect(!thumbnailEndpoint(url));
}

test "only image search actions on Google search pages qualify for startup" {
    const target = "https://www.google.com/search?q=cats&btnG=&source=hp&sca_esv=sample&ie=UTF-8&tbm=isch";
    try std.testing.expect(searchAction("https://www.google.com/", target));
    try std.testing.expect(searchAction("https://www.google.com/search?q=cats", target));
    try std.testing.expect(searchAction("https://images.google.com/imghp", target));
    for ([_][]const u8{ "https://www.google.com.example.org/", "https://example.org/", "https://www.google.com:444/", "https://www.google.com/sorry/index" }) |from|
        try std.testing.expect(!searchAction(from, target));
    for ([_][]const u8{ "https://www.google.com/search?q=cats", "https://www.google.com/search?q=cats&q=dogs&udm=2", "https://www.google.com.example.org/search?q=cats&tbm=isch" }) |url|
        try std.testing.expect(!searchAction("https://www.google.com/", url));
    const retry = try retryAddress(std.testing.allocator, "https://images.google.com/search?tbm=isch&q=cats+%26+dogs&extra=1");
    defer std.testing.allocator.free(retry);
    try std.testing.expectEqualStrings("https://www.google.com/search?udm=2&q=cats+%26+dogs", retry);
}
