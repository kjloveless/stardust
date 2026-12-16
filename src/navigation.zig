const std = @import("std");
const Allocator = std.mem.Allocator;
const Uri = std.Uri;

pub const max_url = 8192;
pub const max_redirects = 8;
pub const max_document = 2 * 1024 * 1024;
pub const max_stylesheet = 1024 * 1024;
pub const max_image = 4 * 1024 * 1024;
pub const max_resources = 32;
// Static sites can split the same CSS payload into many small chunks.
// Preserve the old total byte budget independently of the image queue.
pub const max_page_css = 16 * max_stylesheet;
pub const max_style_requests = 256;

pub fn checked(raw: []const u8) !Uri {
    if (raw.len == 0 or raw.len > max_url) return error.InvalidUrl;
    for (raw) |byte| {
        if (byte <= 32 or byte == 127 or byte == '\\') return error.InvalidUrl;
    }
    const uri = try Uri.parse(raw);
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") or uri.host == null or
        uri.host.?.isEmpty() or uri.user != null or uri.password != null or uri.port == 0)
        return error.ExpectedHttpsUrl;
    return uri;
}

pub fn address(allocator: Allocator, raw: []const u8) ![]const u8 {
    const value = std.mem.trim(u8, raw, " \t\r\n");
    if (value.len == 0 or value.len > max_url) return error.InvalidUrl;
    const result = if (std.mem.indexOf(u8, value, "://") != null)
        try allocator.dupe(u8, value)
    else
        try std.fmt.allocPrint(allocator, "https://{s}", .{value});
    errdefer allocator.free(result);
    _ = try checked(result);
    return result;
}

pub fn resolve(allocator: Allocator, base: []const u8, raw: []const u8) ![]const u8 {
    const value = std.mem.trim(u8, raw, " \t\r\n");
    if (value.len > max_url) return error.InvalidUrl;
    for (value) |byte| {
        if (byte <= 32 or byte == 127 or byte == '\\') return error.InvalidUrl;
    }
    const base_uri = try checked(base);
    const storage = try allocator.alloc(u8, max_url * 3);
    defer allocator.free(storage);
    @memcpy(storage[0..value.len], value);
    var scratch = storage;
    const uri = try Uri.resolveInPlace(base_uri, value.len, &scratch);
    const result = try std.fmt.allocPrint(allocator, "{f}", .{uri});
    errdefer allocator.free(result);
    _ = try checked(result);
    return result;
}

pub fn sameOrigin(a: []const u8, b: []const u8) bool {
    const left = checked(a) catch return false;
    const right = checked(b) catch return false;
    return std.ascii.eqlIgnoreCase(left.host.?.percent_encoded, right.host.?.percent_encoded) and
        (left.port orelse 443) == (right.port orelse 443);
}

pub fn resolveScriptNavigation(allocator: Allocator, base: []const u8, supplied: []const u8) ![]u8 {
    _ = try checked(base);
    if (supplied.len == 0 or supplied.len > max_url or !std.unicode.utf8ValidateSlice(supplied) or
        std.mem.startsWith(u8, supplied, "///"))
        return error.InvalidUrl;
    for (supplied) |byte| {
        if (byte <= 32 or byte == 127 or byte == '\\') return error.InvalidUrl;
    }

    // Preserve the committed address for Stardust's same-document anchor check.
    const target = if (supplied[0] == '#')
        try std.fmt.allocPrint(allocator, "{s}{s}", .{ withoutFragment(base), supplied })
    else
        try resolve(allocator, base, supplied);
    errdefer allocator.free(target);
    _ = try checked(target);
    if (!sameOrigin(base, target)) return error.CrossOriginNavigation;
    // Both arms return newly allocated storage.
    return @constCast(target);
}

pub fn withoutFragment(url: []const u8) []const u8 {
    return url[0 .. std.mem.indexOfScalar(u8, url, '#') orelse url.len];
}

pub fn fragment(url: []const u8) ?[]const u8 {
    return if (std.mem.indexOfScalar(u8, url, '#')) |index| url[index + 1 ..] else null;
}

fn mimeType(header: []const u8) []const u8 {
    const mime = header[0..(std.mem.indexOfScalar(u8, header, ';') orelse header.len)];
    return std.mem.trim(u8, mime, " \t");
}

pub fn mimeIs(header: []const u8, expected: []const u8) bool {
    return std.ascii.eqlIgnoreCase(mimeType(header), expected);
}

pub fn isTextDocument(header: []const u8) bool {
    const mime = mimeType(header);
    return std.ascii.eqlIgnoreCase(mime, "text/plain") or std.ascii.eqlIgnoreCase(mime, "application/json") or
        std.ascii.eqlIgnoreCase(mime, "text/json") or
        (std.ascii.startsWithIgnoreCase(mime, "application/") and std.ascii.endsWithIgnoreCase(mime, "+json"));
}

pub const History = struct {
    pub const Entry = struct { url: []const u8 };
    entries: std.ArrayList(Entry) = .empty,
    cursor: usize = 0,
    pub const Action = union(enum) { visit, replace, reload, traverse: usize };

    pub fn deinit(self: *History, allocator: Allocator) void {
        for (self.entries.items) |entry| allocator.free(entry.url);
        self.entries.deinit(allocator);
    }

    pub fn current(self: *const History) ?[]const u8 {
        if (self.entries.items.len == 0) return null;
        return self.entries.items[self.cursor].url;
    }

    pub fn step(self: *const History, forward: bool) ?usize {
        if (self.entries.items.len == 0) return null;
        if (forward) return if (self.cursor + 1 < self.entries.items.len) self.cursor + 1 else null;
        return if (self.cursor > 0) self.cursor - 1 else null;
    }

    pub fn commit(self: *History, allocator: Allocator, url: []const u8, action: Action) !void {
        const copy = try allocator.dupe(u8, url);
        errdefer allocator.free(copy);
        if (self.entries.items.len != 0) {
            switch (action) {
                .replace, .reload, .traverse => {
                    if (action == .traverse) self.cursor = action.traverse;
                    allocator.free(self.entries.items[self.cursor].url);
                    self.entries.items[self.cursor] = .{ .url = copy };
                    return;
                },
                .visit => {},
            }
        }
        try self.entries.ensureTotalCapacity(allocator, if (self.entries.items.len == 0) 1 else self.cursor + 2);
        if (self.entries.items.len != 0) {
            for (self.entries.items[self.cursor + 1 ..]) |entry| allocator.free(entry.url);
            self.entries.shrinkRetainingCapacity(self.cursor + 1);
        }
        self.entries.appendAssumeCapacity(.{ .url = copy });
        self.cursor = self.entries.items.len - 1;
    }
};

test "HTTPS address, relative URLs, origin and fragment" {
    const a = std.testing.allocator;
    const url = try address(a, " example.org/docs/a ");
    defer a.free(url);
    try std.testing.expectEqualStrings("https://example.org/docs/a", url);
    const target = try resolve(a, url, "../b?q=1#here");
    defer a.free(target);
    try std.testing.expectEqualStrings("https://example.org/b?q=1#here", target);
    try std.testing.expect(sameOrigin(target, "https://EXAMPLE.ORG:443/styles.css"));
    try std.testing.expect(!sameOrigin(target, "https://example.org:444/styles.css"));
    try std.testing.expectEqualStrings("here", fragment(target).?);
    try std.testing.expectError(error.ExpectedHttpsUrl, resolve(a, url, "http://example.org"));
    try std.testing.expectError(error.ExpectedHttpsUrl, checked("https://user@example.org"));
    try std.testing.expectError(error.InvalidUrl, checked("https://example.org\\other"));
}

test "history changes only on commit and a new branch drops forward entries" {
    const a = std.testing.allocator;
    var history: History = .{};
    defer history.deinit(a);
    try history.commit(a, "one", .visit);
    try history.commit(a, "two", .visit);
    const back = history.step(false).?;
    try std.testing.expectEqualStrings("two", history.current().?);
    try history.commit(a, "one", .{ .traverse = back });
    try std.testing.expect(history.step(true) != null);
    try history.commit(a, "three", .visit);
    try std.testing.expect(history.step(true) == null);
    try std.testing.expectEqualStrings("three", history.current().?);
}

test "script navigation stays on the document's HTTPS origin" {
    const a = std.testing.allocator;
    const base = "https://localhost:8443/docs/index?q=1#old";
    for ([_][2][]const u8{
        .{ "../gallery?q=cats", "https://localhost:8443/gallery?q=cats" },
        .{ "#new", "https://localhost:8443/docs/index?q=1#new" },
        .{ "?", "https://localhost:8443/docs/index?" },
        .{ "https://LOCALHOST:8443/gallery", "https://LOCALHOST:8443/gallery" },
        .{ "//localhost:8443/gallery", "https://localhost:8443/gallery" },
    }) |example| {
        const target = try resolveScriptNavigation(a, base, example[0]);
        defer a.free(target);
        try std.testing.expectEqualStrings(example[1], target);
    }
    for ([_][]const u8{ "https://elsewhere.example/", "//elsewhere.example/", "https://localhost/" }) |target|
        try std.testing.expectError(error.CrossOriginNavigation, resolveScriptNavigation(a, base, target));
    for ([_][]const u8{ "http://localhost:8443/gallery", "javascript:alert(1)", "data:text/html,oops", "https://user@localhost:8443/gallery" }) |target|
        try std.testing.expectError(error.ExpectedHttpsUrl, resolveScriptNavigation(a, base, target));
    for ([_][]const u8{ "", " ", " /gallery", "/gallery\n", "/a\\b", "///elsewhere.example", "/\xff" }) |target|
        try std.testing.expectError(error.InvalidUrl, resolveScriptNavigation(a, base, target));
    const anchor = try resolveScriptNavigation(a, "https://localhost:8443", "#");
    defer a.free(anchor);
    try std.testing.expectEqualStrings("https://localhost:8443#", anchor);
}

test "history replacement owns the new URL and keeps back and forward entries" {
    const a = std.testing.allocator;
    var history: History = .{};
    defer history.deinit(a);
    try history.commit(a, "https://localhost:8443/first", .replace);
    try history.commit(a, "https://localhost:8443/middle", .visit);
    try history.commit(a, "https://localhost:8443/last", .visit);
    const middle = history.step(false).?;
    try history.commit(a, history.entries.items[middle].url, .{ .traverse = middle });

    const anchor = try resolveScriptNavigation(a, history.current().?, "#replacement");
    defer a.free(anchor);
    try history.commit(a, anchor, .replace);
    @memset(anchor, 0);
    try std.testing.expectEqualStrings("https://localhost:8443/middle#replacement", history.current().?);
    try std.testing.expectEqualStrings("https://localhost:8443/first", history.entries.items[history.step(false).?].url);
    try std.testing.expectEqualStrings("https://localhost:8443/last", history.entries.items[history.step(true).?].url);

    try history.commit(a, history.current().?, .replace);
    try std.testing.expectEqualStrings("https://localhost:8443/middle#replacement", history.current().?);
}

pub const Request = struct {
    id: u64,
    redirects: usize = 0,

    pub fn matches(self: Request, id: u64) bool {
        return self.id == id;
    }

    pub fn redirect(self: *Request, new_id: u64) bool {
        if (self.redirects == max_redirects) return false;
        self.redirects += 1;
        self.id = new_id;
        return true;
    }
};

pub fn isRedirect(status: c_uint) bool {
    return switch (status) {
        301, 302, 303, 307, 308 => true,
        else => false,
    };
}

pub fn resolveRedirect(allocator: Allocator, url: []const u8, location: []const u8) ![]const u8 {
    const target = try resolve(allocator, url, location);
    if (fragment(target) != null or fragment(url) == null) return target;
    defer allocator.free(target);
    const result = try std.fmt.allocPrint(allocator, "{s}#{s}", .{ target, fragment(url).? });
    errdefer allocator.free(result);
    _ = try checked(result);
    return result;
}

test "redirect budget and invalidation of an earlier request" {
    var request: Request = .{ .id = 1 };
    for (0..max_redirects) |i| {
        try std.testing.expect(request.redirect(i + 2));
        try std.testing.expect(!request.matches(i + 1));
    }
    try std.testing.expect(!request.redirect(100));
    const a = std.testing.allocator;
    const target = try resolveRedirect(a, "https://example.com/a#hello", "/b");
    defer a.free(target);
    try std.testing.expectEqualStrings("https://example.com/b#hello", target);
}
