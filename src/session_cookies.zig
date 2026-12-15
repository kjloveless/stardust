const std = @import("std");
const nav = @import("navigation.zig");
const Allocator = std.mem.Allocator;

const max_cookies = 32;
const max_field_bytes = 4096;
const max_header_bytes = 8192;
const max_age_seconds = 400 * std.time.s_per_day;
const max_age_ns = max_age_seconds * std.time.ns_per_s;

pub fn now() u64 {
    const clock = std.Io.Clock.boot;
    const io = std.Io.Threaded.global_single_threaded.io();
    return @intCast(std.math.clamp(clock.now(io).nanoseconds, 0, std.math.maxInt(u64)));
}

// Optional host permission supplied by the browser. Delivery remains pinned
// to one exact HTTPS origin, including when accepting a parent Domain field.
pub const Scope = struct {
    host: []const u8,
    parent: ?[]const u8 = null,
};

const Origin = struct {
    host: enum { localhost, ipv4, ipv6, configured },
    port: u16,

    fn fromUri(uri: std.Uri, scope: ?Scope) ?Origin {
        const host = uri.host.?.percent_encoded;
        return .{
            .host = if (std.ascii.eqlIgnoreCase(host, "localhost"))
                .localhost
            else if (std.mem.eql(u8, host, "127.0.0.1"))
                .ipv4
            else if (std.mem.eql(u8, host, "[::1]"))
                .ipv6
            else if (scope != null and std.ascii.eqlIgnoreCase(host, scope.?.host) and (uri.port orelse 443) == 443)
                .configured
            else
                return null,
            .port = uri.port orelse 443,
        };
    }
};

pub const Cookie = struct {
    name: []const u8,
    value: []const u8,
    path: []const u8,
    http_only: bool,
    expires_at: ?u64 = null,

    fn expired(self: Cookie, current_time: u64) bool {
        const deadline = self.expires_at orelse return false;
        return deadline <= current_time;
    }

    fn deinit(self: Cookie, allocator: Allocator) void {
        allocator.free(self.name);
        allocator.free(self.value);
        allocator.free(self.path);
    }
};

pub const Jar = struct {
    scope: ?Scope = null,
    origin: ?Origin = null,
    cookies: std.ArrayList(Cookie) = .empty,
    clock: *const fn () u64 = now,

    pub fn deinit(self: *Jar, allocator: Allocator) void {
        for (self.cookies.items) |cookie| cookie.deinit(allocator);
        self.cookies.deinit(allocator);
        self.* = .{ .scope = self.scope };
    }

    const Request = struct { origin: Origin, path: []const u8 };
    const Source = enum { http, script };

    fn request(self: *const Jar, request_url: []const u8) !Request {
        const uri = nav.checked(request_url) catch return error.CookieOriginNotAllowed;
        const origin = Origin.fromUri(uri, self.scope) orelse return error.CookieOriginNotAllowed;
        if (self.origin) |stored| {
            if (!std.meta.eql(origin, stored)) return error.CookieOriginNotAllowed;
        }
        const path = cookieRequestPath(uri) orelse return error.CookiePathNotAllowed;
        return .{ .origin = origin, .path = path };
    }

    pub fn accept(self: *Jar, allocator: Allocator, request_url: []const u8, field: []const u8) !void {
        const target = try self.request(request_url);
        const current_time = self.clock();
        const parsed = try parse(field, target.path, current_time, if (target.origin.host == .configured) self.scope else null);
        self.expire(allocator, current_time);
        try self.store(allocator, target.origin, parsed, .http);
    }

    pub fn acceptScript(self: *Jar, allocator: Allocator, request_url: []const u8, field: []const u8) !void {
        try self.acceptScriptAt(allocator, request_url, field, self.clock());
    }

    pub fn acceptScriptAt(self: *Jar, allocator: Allocator, request_url: []const u8, field: []const u8, written_at: u64) !void {
        const target = try self.request(request_url);
        const current_time = self.clock();
        if (written_at > current_time) return error.InvalidCookieTimestamp;
        var parsed = try parse(field, target.path, written_at, null);
        if (parsed.cookie.http_only) return error.HttpOnlyCookie;
        self.expire(allocator, current_time);
        // A write can reach the browser after its deadline. It still replaces the
        // prior non-HttpOnly value, which means removing that value immediately.
        parsed.remove = parsed.remove or parsed.cookie.expired(current_time);
        try self.store(allocator, target.origin, parsed, .script);
    }

    fn expire(self: *Jar, allocator: Allocator, current_time: u64) void {
        var index: usize = 0;
        while (index < self.cookies.items.len) {
            if (self.cookies.items[index].expired(current_time)) {
                self.cookies.orderedRemove(index).deinit(allocator);
            } else {
                index += 1;
            }
        }
    }

    fn store(self: *Jar, allocator: Allocator, origin: Origin, parsed: Parsed, source: Source) !void {
        var replaced: ?usize = null;
        var insert_at = self.cookies.items.len;
        for (self.cookies.items, 0..) |cookie, index| {
            if (insert_at == self.cookies.items.len and cookie.path.len < parsed.cookie.path.len) insert_at = index;
            if (sameKey(cookie, parsed.cookie)) {
                if (source == .script and cookie.http_only) return error.HttpOnlyCookie;
                replaced = index;
                break;
            }
        }
        if (parsed.remove) {
            if (replaced) |index| self.cookies.orderedRemove(index).deinit(allocator);
            return;
        }
        if (replaced == null and self.cookies.items.len >= max_cookies) return error.CookieJarFull;

        const name = try allocator.dupe(u8, parsed.cookie.name);
        errdefer allocator.free(name);
        const value = try allocator.dupe(u8, parsed.cookie.value);
        errdefer allocator.free(value);
        const path = try allocator.dupe(u8, parsed.cookie.path);
        errdefer allocator.free(path);
        const cookie: Cookie = .{
            .name = name,
            .value = value,
            .path = path,
            .http_only = parsed.cookie.http_only,
            .expires_at = parsed.cookie.expires_at,
        };
        if (replaced) |index| {
            self.cookies.items[index].deinit(allocator);
            self.cookies.items[index] = cookie;
        } else {
            // Keep longer paths first, and creation order for cookies on paths of equal length.
            try self.cookies.insert(allocator, insert_at, cookie);
        }
        self.origin = origin;
    }

    pub fn header(self: *const Jar, allocator: Allocator, request_url: []const u8) !?[:0]u8 {
        return self.serialize(allocator, request_url, .http);
    }

    pub fn scriptHeader(self: *const Jar, allocator: Allocator, request_url: []const u8) !?[:0]u8 {
        return self.serialize(allocator, request_url, .script);
    }

    /// The caller owns the slice. The jar owns the strings until its next mutation.
    pub fn scriptCookies(self: *const Jar, allocator: Allocator, request_url: []const u8) ![]Cookie {
        const target = self.request(request_url) catch return allocator.alloc(Cookie, 0);
        var entries: std.ArrayList(Cookie) = .empty;
        errdefer entries.deinit(allocator);
        const current_time = self.clock();
        for (self.cookies.items) |cookie| {
            if (cookie.expired(current_time) or !pathMatches(target.path, cookie.path)) continue;
            var redacted = cookie;
            // The worker needs the key to enforce write protection, never the server-only value.
            if (cookie.http_only) redacted.value = "";
            try entries.append(allocator, redacted);
        }
        return try entries.toOwnedSlice(allocator);
    }

    /// Replace a worker-local jar with an owned copy of the browser's document projection.
    pub fn restoreScriptCookies(self: *Jar, allocator: Allocator, request_url: []const u8, entries: []const Cookie) !void {
        const target = try self.request(request_url);
        if (entries.len > max_cookies) return error.InvalidCookieProjection;
        const current_time = self.clock();
        var replacement: Jar = .{ .scope = self.scope, .origin = target.origin, .clock = self.clock };
        errdefer replacement.deinit(allocator);
        for (entries, 0..) |entry, index| {
            if (!validProjection(entry, target.path, current_time)) return error.InvalidCookieProjection;
            for (entries[0..index]) |prior| {
                if (sameKey(prior, entry)) return error.InvalidCookieProjection;
            }
            if (!entry.expired(current_time)) try replacement.store(allocator, target.origin, .{ .cookie = entry }, .http);
        }
        self.deinit(allocator);
        self.* = replacement;
    }

    fn serialize(self: *const Jar, allocator: Allocator, request_url: []const u8, source: Source) !?[:0]u8 {
        const target = self.request(request_url) catch return null;
        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(allocator);

        const current_time = self.clock();
        for (self.cookies.items) |cookie| {
            if (cookie.expired(current_time) or (source == .script and cookie.http_only) or !pathMatches(target.path, cookie.path)) continue;
            const separator: []const u8 = if (output.items.len == 0) "" else "; ";
            const length = separator.len + cookie.name.len + 1 + cookie.value.len;
            if (length > max_header_bytes - output.items.len) return error.CookieHeaderTooLarge;
            try output.appendSlice(allocator, separator);
            try output.appendSlice(allocator, cookie.name);
            try output.append(allocator, '=');
            try output.appendSlice(allocator, cookie.value);
        }
        if (output.items.len == 0) return null;
        return try output.toOwnedSliceSentinel(allocator, 0);
    }
};

fn sameKey(left: Cookie, right: Cookie) bool {
    return std.mem.eql(u8, left.name, right.name) and std.mem.eql(u8, left.path, right.path);
}

fn validProjection(entry: Cookie, request_path: []const u8, current_time: u64) bool {
    if (entry.expires_at) |deadline| {
        if (deadline == 0 or deadline > current_time +| max_age_ns) return false;
    }
    if (entry.name.len >= max_field_bytes or entry.value.len > max_field_bytes - entry.name.len - 1 or
        !validName(entry.name) or !validValue(entry.value) or (entry.http_only and entry.value.len != 0)) return false;
    if (entry.path.len > nav.max_url or !std.mem.startsWith(u8, entry.path, "/") or
        !std.unicode.utf8ValidateSlice(entry.path) or !pathMatches(request_path, entry.path)) return false;
    for (entry.path) |byte| {
        if (byte <= 0x20 or byte == 0x7f or byte == '\\') return false;
    }
    if (std.ascii.startsWithIgnoreCase(entry.name, "__Host-") and !std.mem.eql(u8, entry.path, "/")) return false;
    return !hasHttpPrefix(entry.name) or entry.http_only;
}

fn hasHttpPrefix(name: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(name, "__Http-") or std.ascii.startsWithIgnoreCase(name, "__Host-Http-");
}

fn cookieRequestPath(uri: std.Uri) ?[]const u8 {
    if (uri.path.isEmpty()) return "/";
    const path = uri.path.percent_encoded;
    // Native clients can canonicalize dot segments before sending the request.
    var segments = std.mem.splitScalar(u8, path, '/');
    while (segments.next()) |segment| {
        for ([_][]const u8{ ".", "..", "%2e", ".%2e", "%2e.", "%2e%2e" }) |dot| {
            if (std.ascii.eqlIgnoreCase(segment, dot)) return null;
        }
    }
    return path;
}

fn pathMatches(path: []const u8, cookie_path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, cookie_path)) return false;
    return path.len == cookie_path.len or cookie_path[cookie_path.len - 1] == '/' or path[cookie_path.len] == '/';
}

fn defaultPath(path: []const u8) []const u8 {
    const last_slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return "/";
    return if (last_slash == 0 or path[0] != '/') "/" else path[0..last_slash];
}

const Attribute = enum { path, secure, httponly, samesite, @"max-age", expires, domain };

fn attributeName(name: []const u8) ?Attribute {
    inline for (std.enums.values(Attribute)) |field| {
        if (std.ascii.eqlIgnoreCase(name, @tagName(field))) return field;
    }
    return null;
}

const Parsed = struct {
    cookie: Cookie,
    remove: bool = false,
};

// Foundation may combine Set-Cookie fields. A comma before a new name=value
// pair separates fields, whereas the weekday comma belongs to the date.
pub fn nextResponseCookie(remaining: *[]const u8) ?[]const u8 {
    const field = remaining.*;
    if (field.len == 0) return null;
    for (field, 0..) |byte, index| {
        if (byte != ',') continue;
        const tail = std.mem.trimStart(u8, field[index + 1 ..], " \t");
        const end = std.mem.indexOfAny(u8, tail, "=;,") orelse continue;
        if (tail[end] != '=' or !validName(std.mem.trimEnd(u8, tail[0..end], " \t"))) continue;
        remaining.* = tail;
        return field[0..index];
    }
    remaining.* = "";
    return field;
}

fn dateNumber(text: []const u8) !u16 {
    for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidCookie;
    return std.fmt.parseInt(u16, text, 10) catch error.InvalidCookie;
}

// Accept both "01 Jan 2030" and "01-Jan-2030" in a GMT cookie date.
pub fn expirySeconds(date: []const u8) !u64 {
    const epoch = std.time.epoch;
    if (date.len != 29 or !std.mem.eql(u8, date[3..5], ", ") or
        (date[7] != '-' and date[7] != ' ') or date[11] != date[7] or date[16] != ' ' or
        date[19] != ':' or date[22] != ':' or !std.ascii.eqlIgnoreCase(date[25..], " GMT")) return error.InvalidCookie;
    for (date[0..3]) |c| if (!std.ascii.isAlphabetic(c)) return error.InvalidCookie;
    const day = try dateNumber(date[5..7]);
    const month = for (std.enums.values(epoch.Month)) |m| {
        if (std.ascii.eqlIgnoreCase(@tagName(m), date[8..11])) break m;
    } else return error.InvalidCookie;
    const year = try dateNumber(date[12..16]);
    const hour = try dateNumber(date[17..19]);
    const minute = try dateNumber(date[20..22]);
    const second = try dateNumber(date[23..25]);
    if (year < 1601 or day == 0 or day > epoch.getDaysInMonth(year, month) or hour > 23 or minute > 59 or second > 59)
        return error.InvalidCookie;
    if (year < epoch.epoch_year) return 0;
    var days: u64 = day - 1;
    for (epoch.epoch_year..year) |y| days += epoch.getDaysInYear(@intCast(y));
    for (std.enums.values(epoch.Month)) |m| {
        if (m == month) break;
        days += epoch.getDaysInMonth(year, m);
    }
    return days * std.time.s_per_day + @as(u64, hour) * 3600 + minute * 60 + second;
}

fn parse(field: []const u8, request_path: []const u8, current_time: u64, http_scope: ?Scope) !Parsed {
    if (field.len == 0 or field.len > max_field_bytes) return error.InvalidCookie;
    for (field) |byte| {
        if ((byte < 0x20 and byte != '\t') or byte >= 0x7f) return error.InvalidCookie;
    }

    var parts = std.mem.splitScalar(u8, field, ';');
    const pair = parts.next().?;
    const equal = std.mem.indexOfScalar(u8, pair, '=') orelse return error.InvalidCookie;
    const name = std.mem.trim(u8, pair[0..equal], " \t");
    const value = std.mem.trim(u8, pair[equal + 1 ..], " \t");
    if (!validName(name) or !validValue(value)) return error.InvalidCookie;

    var parsed: Parsed = .{ .cookie = .{ .name = name, .value = value, .path = defaultPath(request_path), .http_only = false } };
    var attributes: std.EnumSet(Attribute) = .{};
    var same_site_none = false;
    var expires: ?u64 = null;
    while (parts.next()) |part| {
        const attribute = std.mem.trim(u8, part, " \t");
        if (attribute.len == 0) continue;
        const sep = std.mem.indexOfScalar(u8, attribute, '=');
        const key = std.mem.trimEnd(u8, attribute[0 .. sep orelse attribute.len], " \t");
        const data = if (sep) |index| std.mem.trimStart(u8, attribute[index + 1 ..], " \t") else "";
        const kind = attributeName(key) orelse return error.InvalidCookie;
        if (kind != .expires and std.mem.indexOfScalar(u8, attribute, ',') != null) return error.InvalidCookie;
        if (attributes.contains(kind)) return error.InvalidCookie;
        attributes.insert(kind);

        switch (kind) {
            .domain => {
                const scope = http_scope orelse return error.InvalidCookie;
                const domain = if (std.mem.startsWith(u8, data, ".")) data[1..] else data;
                if (!std.ascii.eqlIgnoreCase(domain, scope.host)) {
                    const parent = scope.parent orelse return error.InvalidCookie;
                    if (!std.ascii.eqlIgnoreCase(domain, parent) or scope.host.len <= parent.len or
                        scope.host[scope.host.len - parent.len - 1] != '.' or
                        !std.ascii.endsWithIgnoreCase(scope.host, parent)) return error.InvalidCookie;
                }
            },
            .expires => {
                if (http_scope == null) return error.InvalidCookie;
                expires = try expirySeconds(data);
            },
            .path => {
                if (sep == null or !std.mem.startsWith(u8, data, "/")) return error.InvalidCookie;
                for (data) |byte| {
                    if (byte <= 0x20 or byte == '\\') return error.InvalidCookie;
                }
                parsed.cookie.path = data;
            },
            .secure, .httponly => {
                if (sep != null) return error.InvalidCookie;
            },
            .samesite => {
                same_site_none = std.ascii.eqlIgnoreCase(data, "none");
                if (!same_site_none and !std.ascii.eqlIgnoreCase(data, "lax") and !std.ascii.eqlIgnoreCase(data, "strict"))
                    return error.InvalidCookie;
            },
            .@"max-age" => {
                const negative = std.mem.startsWith(u8, data, "-");
                const digits = if (negative) data[1..] else data;
                if (digits.len == 0) return error.InvalidCookie;
                var age: u64 = 0;
                for (digits) |byte| {
                    if (!std.ascii.isDigit(byte)) return error.InvalidCookie;
                    age = @min(age * 10 + (byte - '0'), max_age_seconds);
                }
                if (negative or age == 0) {
                    parsed.remove = true;
                } else {
                    parsed.cookie.expires_at = current_time +| (age * std.time.ns_per_s);
                }
            },
        }
    }

    if (expires != null and !attributes.contains(.@"max-age")) {
        const wall_time = std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).nanoseconds;
        const remaining = @as(i128, expires.?) * std.time.ns_per_s - wall_time;
        if (remaining <= 0) {
            parsed.remove = true;
        } else {
            parsed.cookie.expires_at = current_time +| @as(u64, @intCast(@min(remaining, max_age_ns)));
        }
    }
    const host_prefix = std.ascii.startsWithIgnoreCase(name, "__Host-");
    const http_prefix = hasHttpPrefix(name);
    const secure_prefix = std.ascii.startsWithIgnoreCase(name, "__Secure-");
    if ((same_site_none or host_prefix or http_prefix or secure_prefix) and !attributes.contains(.secure))
        return error.InvalidCookie;
    if (host_prefix and (attributes.contains(.domain) or !attributes.contains(.path) or !std.mem.eql(u8, parsed.cookie.path, "/")))
        return error.InvalidCookie;
    parsed.cookie.http_only = attributes.contains(.httponly);
    if (http_prefix and !parsed.cookie.http_only) return error.InvalidCookie;
    return parsed;
}

fn validName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |byte| switch (byte) {
        '0'...'9',
        'A'...'Z',
        'a'...'z',
        '!',
        '#',
        '$',
        '%',
        '&',
        '\'',
        '*',
        '+',
        '-',
        '.',
        '^',
        '_',
        '`',
        '|',
        '~',
        => {},
        else => return false,
    };
    return true;
}

fn validValue(value: []const u8) bool {
    const bare = if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') value[1 .. value.len - 1] else value;
    for (bare) |byte| switch (byte) {
        0x21, 0x23...0x2b, 0x2d...0x3a, 0x3c...0x5b, 0x5d...0x7e => {},
        else => return false,
    };
    return true;
}

test "HTTP session cookies use exact origin and cookie path boundaries" {
    const allocator = std.testing.allocator;
    var jar: Jar = .{};
    defer jar.deinit(allocator);
    try jar.accept(allocator, "https://localhost/account/login?q=1", "sid=abc; Secure; HttpOnly; SameSite=Strict");
    try jar.accept(allocator, "https://LOCALHOST:443/", "prefs=blue; Path=/; SameSite=Lax");
    try jar.accept(allocator, "https://localhost/account/update", "sid=better; Secure; Path=/account");
    const header_value = (try jar.header(allocator, "https://localhost/account/page")).?;
    defer allocator.free(header_value);
    try std.testing.expectEqualStrings("sid=better; prefs=blue", header_value);
    const outside_path = (try jar.header(allocator, "https://localhost/accounts")).?;
    defer allocator.free(outside_path);
    try std.testing.expectEqualStrings("prefs=blue", outside_path);
    for ([_][]const u8{ "http://localhost/account", "https://localhost:444/account", "https://127.0.0.1/account", "https://example.com/account" }) |url| {
        try std.testing.expectEqual(null, try jar.header(allocator, url));
        try std.testing.expectError(error.CookieOriginNotAllowed, jar.accept(allocator, url, "sid=foreign"));
    }
}

test "cookie paths stay scoped when native URL handling canonicalizes dot segments" {
    const allocator = std.testing.allocator;
    var jar: Jar = .{};
    defer jar.deinit(allocator);
    const url = "https://localhost/session/login";
    try jar.accept(allocator, url, "sid=one; Secure; Path=/session");
    for ([_][]const u8{
        "https://localhost/session/../public",
        "https://localhost/session/%2E/public",
        "https://localhost/session/.%2e/public",
        "https://localhost/session/%2e./public",
        "https://localhost/session/%2E%2e/public",
    }) |ambiguous| {
        try std.testing.expectEqual(null, try jar.header(allocator, ambiguous));
        try std.testing.expectError(error.CookiePathNotAllowed, jar.accept(allocator, ambiguous, "sid=two; Secure"));
    }
    const header_value = (try jar.header(allocator, "https://localhost/session/a.file")).?;
    defer allocator.free(header_value);
    try std.testing.expectEqualStrings("sid=one", header_value);
}

test "session cookie deletion only removes a matching name and path" {
    const allocator = std.testing.allocator;
    var jar: Jar = .{};
    defer jar.deinit(allocator);
    const url = "https://127.0.0.1:8443/sub/item";
    try jar.accept(allocator, url, "sid=base; Path=/");
    try jar.accept(allocator, url, "sid=local; Path=/sub");
    try jar.accept(allocator, url, "sid=; Max-Age=0");
    try jar.accept(allocator, url, "first=\"quoted=ok\"; Path=/");
    const header_value = (try jar.header(allocator, url)).?;
    defer allocator.free(header_value);
    try std.testing.expectEqualStrings("sid=base; first=\"quoted=ok\"", header_value);
    try jar.accept(allocator, url, "sid=; Max-Age=-1; Path=/");
    try jar.accept(allocator, url, "first=; Max-Age=0; Path=/");
    try std.testing.expectEqual(null, try jar.header(allocator, url));
}

test "Configured HTTPS origin response dates and combined fields preserve HTTP-only search cookies" {
    const a = std.testing.allocator;
    var jar: Jar = .{ .scope = .{ .host = "www.archive.example", .parent = "archive.example" } };
    defer jar.deinit(a);
    const url = "https://www.archive.example/photos";
    var combined: []const u8 = "sid=one; expires=Thu, 01-Jan-2099 00:00:00 GMT; domain=.archive.example; Path=/; Secure; HttpOnly; SameSite=Lax, " ++
        "theme=blue; Domain=www.archive.example; Path=/; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Max-Age=120";
    while (nextResponseCookie(&combined)) |field| try jar.accept(a, url, field);
    const sent = (try jar.header(a, "https://www.archive.example/page/2")).?;
    defer a.free(sent);
    try std.testing.expectEqualStrings("sid=one; theme=blue", sent);
    const visible = (try jar.scriptHeader(a, url)).?;
    defer a.free(visible);
    try std.testing.expectEqualStrings("theme=blue", visible);
    try std.testing.expectEqual(null, try jar.header(a, "https://images.archive.example/search"));
    try std.testing.expectError(error.InvalidCookie, jar.accept(a, url, "sid=bad; Domain=com"));
    try std.testing.expectError(error.InvalidCookie, jar.accept(a, url, "sid=bad; Domain=example.org"));
    try std.testing.expectError(error.InvalidCookie, jar.accept(a, url, "__Host-id=bad; Domain=archive.example; Path=/; Secure"));
    try std.testing.expectError(error.InvalidCookie, jar.acceptScript(a, url, "x=1; Domain=.archive.example"));
    try std.testing.expectError(error.InvalidCookie, expirySeconds("Wed, 29 Feb 2023 12:34:56 GMT"));
    try std.testing.expectEqual(@as(u64, 951782400), try expirySeconds("Tue, 29 Feb 2000 00:00:00 GMT"));
    try jar.accept(a, url, "sid=; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Path=/; Domain=archive.example");
    try std.testing.expectEqual(@as(usize, 1), jar.cookies.items.len);
}

test "ambiguous, persistent, and unsafe loopback cookie fields are rejected" {
    const allocator = std.testing.allocator;
    var jar: Jar = .{};
    defer jar.deinit(allocator);
    const url = "https://[::1]/";
    for ([_][]const u8{
        "sid=one, other=two",
        "sid=one\r\nX-Extra: x",
        "sid=one\tbad",
        "bad name=value",
        "sid=a\\b",
        "sid=one; Domain=[::1]",
        "sid=one; Max-Age=decimal",
        "sid=one; Max-Age=+0",
        "sid=one; Expires=Sat, 01 Jan 1972 00:00:00 GMT",
        "sid=one; Path=/; PATH=/two",
        "sid=one; SameSite=None",
        "sid=one; Partitioned",
        "__Host-id=one; Secure",
        "__host-id=one; Secure; Path=/sub",
        "__Secure-id=one; Path=/",
        "__Http-id=one; Secure",
        "__Host-Http-id=one; Secure; Path=/",
    }) |field| try std.testing.expectError(error.InvalidCookie, jar.accept(allocator, url, field));
    try std.testing.expectEqual(null, try jar.header(allocator, url));
    try jar.accept(allocator, url, "__Host-id=one; Secure; Path=/; SameSite=None");
    try jar.accept(allocator, url, "__Host-Http-id=two; Secure; HttpOnly; Path=/");
    const header_value = (try jar.header(allocator, url)).?;
    defer allocator.free(header_value);
    try std.testing.expectEqualStrings("__Host-id=one; __Host-Http-id=two", header_value);
}

test "document cookies are filtered and script writes cannot replace HTTP-only keys" {
    const allocator = std.testing.allocator;
    var jar: Jar = .{};
    defer jar.deinit(allocator);
    const url = "https://localhost:8443/account/form";
    try jar.accept(allocator, url, "sid=server-value; HttpOnly; Secure; Path=/");
    try jar.accept(allocator, url, "private=outside-path; HttpOnly; Secure; Path=/admin");
    try jar.acceptScript(allocator, url, "mode=dark; Secure; SameSite=Strict");
    try jar.acceptScript(allocator, url, "__Host-public=one; Secure; Path=/");

    for ([_][]const u8{
        "sid=replace; Path=/",
        "sid=; Max-Age=0; Path=/",
        "injected=two; HttpOnly; Path=/",
        "private=replace; Path=/admin",
    }) |field| try std.testing.expectError(error.HttpOnlyCookie, jar.acceptScript(allocator, url, field));
    try std.testing.expectError(error.InvalidCookie, jar.acceptScript(allocator, url, "__Host-invalid=one; Path=/"));
    try std.testing.expectError(error.CookieOriginNotAllowed, jar.acceptScript(allocator, "https://localhost:443/account/form", "mode=foreign"));

    const header_value = (try jar.header(allocator, url)).?;
    defer allocator.free(header_value);
    try std.testing.expectEqualStrings("mode=dark; sid=server-value; __Host-public=one", header_value);
    const script_value = (try jar.scriptHeader(allocator, url)).?;
    defer allocator.free(script_value);
    try std.testing.expectEqualStrings("mode=dark; __Host-public=one", script_value);
    try jar.acceptScript(allocator, url, "mode=; Max-Age=0");
    const after_delete = (try jar.scriptHeader(allocator, url)).?;
    defer allocator.free(after_delete);
    try std.testing.expectEqualStrings("__Host-public=one", after_delete);

    const projection = try jar.scriptCookies(allocator, url);
    defer allocator.free(projection);
    try std.testing.expectEqual(@as(usize, 2), projection.len);
    try std.testing.expectEqualStrings("sid", projection[0].name);
    try std.testing.expectEqualStrings("/", projection[0].path);
    try std.testing.expect(projection[0].http_only);
    try std.testing.expectEqualStrings("", projection[0].value);
    try std.testing.expectEqualStrings("one", projection[1].value);
}

test "worker document cookie projection validates and replaces its previous state atomically" {
    const allocator = std.testing.allocator;
    var browser: Jar = .{};
    defer browser.deinit(allocator);
    var worker: Jar = .{};
    defer worker.deinit(allocator);
    const url = "https://127.0.0.1:8443/account/form";
    try browser.accept(allocator, url, "sid=private; HttpOnly; Secure; Path=/");
    try browser.accept(allocator, url, "public=before; Secure; Path=/account");
    {
        const projection = try browser.scriptCookies(allocator, url);
        defer allocator.free(projection);
        try worker.restoreScriptCookies(allocator, url, projection);
    }
    // The worker owns its copy even after the browser's copy is replaced.
    try browser.accept(allocator, url, "public=after; Secure; Path=/account");
    const unchanged = (try worker.scriptHeader(allocator, url)).?;
    defer allocator.free(unchanged);
    try std.testing.expectEqualStrings("public=before", unchanged);
    try std.testing.expectError(error.HttpOnlyCookie, worker.acceptScript(allocator, url, "sid=; Max-Age=0; Path=/"));

    const valid: Cookie = .{ .name = "local", .value = "yes", .path = "/", .http_only = false };
    const too_many: [max_cookies + 1]Cookie = @splat(valid);
    for ([_][]const Cookie{
        &.{ valid, valid },
        &.{.{ .name = "outside", .value = "no", .path = "/another", .http_only = false }},
        &.{.{ .name = "broken", .value = "no", .path = "", .http_only = false }},
        &.{.{ .name = "sid", .value = "exposed", .path = "/", .http_only = true }},
        &.{.{ .name = "__Host-Http-sid", .value = "", .path = "/", .http_only = false }},
        &too_many,
    }) |projection| try std.testing.expectError(error.InvalidCookieProjection, worker.restoreScriptCookies(allocator, url, projection));

    try std.testing.expectError(error.CookieOriginNotAllowed, worker.restoreScriptCookies(allocator, "https://localhost:8443/account", &.{valid}));
    const after_error = (try worker.scriptHeader(allocator, url)).?;
    defer allocator.free(after_error);
    try std.testing.expectEqualStrings("public=before", after_error);
    const replacement = try browser.scriptCookies(allocator, url);
    defer allocator.free(replacement);
    try worker.restoreScriptCookies(allocator, url, replacement);
    const after_sync = (try worker.scriptHeader(allocator, url)).?;
    defer allocator.free(after_sync);
    try std.testing.expectEqualStrings("public=after", after_sync);
    try worker.restoreScriptCookies(allocator, url, &.{});
    try std.testing.expectEqual(null, try worker.scriptHeader(allocator, url));
}

const TestClock = struct {
    var value: u64 = 0;

    fn read() u64 {
        return value;
    }
};

test "Max-Age expires on both sides of the worker projection and frees write protection" {
    const allocator = std.testing.allocator;
    var browser: Jar = .{ .clock = TestClock.read };
    defer browser.deinit(allocator);
    var worker: Jar = .{ .clock = TestClock.read };
    defer worker.deinit(allocator);
    const url = "https://localhost:8443/account";
    const start = 10 * std.time.ns_per_s;
    TestClock.value = start;

    try browser.accept(allocator, url, "session=server; HttpOnly; Max-Age=4");
    try browser.accept(allocator, url, "preference=dark; Max-Age=2");
    try browser.acceptScript(allocator, url, "persistent=only-in-memory; Max-Age=999999999999999999999999999999");
    const before_expiry = try browser.scriptCookies(allocator, url);
    defer allocator.free(before_expiry);
    try std.testing.expectEqual(@as(usize, 3), before_expiry.len);
    try std.testing.expectEqualStrings("", before_expiry[0].value);
    try std.testing.expectEqual(start + 4 * std.time.ns_per_s, before_expiry[0].expires_at.?);
    try std.testing.expectEqual(start + max_age_ns, before_expiry[2].expires_at.?);
    try worker.restoreScriptCookies(allocator, url, before_expiry);

    TestClock.value = start + 2 * std.time.ns_per_s;
    const worker_visible = (try worker.scriptHeader(allocator, url)).?;
    defer allocator.free(worker_visible);
    try std.testing.expectEqualStrings("persistent=only-in-memory", worker_visible);
    const browser_header = (try browser.header(allocator, url)).?;
    defer allocator.free(browser_header);
    try std.testing.expectEqualStrings("session=server; persistent=only-in-memory", browser_header);
    // The same original projection can arrive after some of its entries already expired.
    try worker.restoreScriptCookies(allocator, url, before_expiry);
    try std.testing.expectEqual(@as(usize, 2), worker.cookies.items.len);
    try std.testing.expectError(error.HttpOnlyCookie, worker.acceptScript(allocator, url, "session=change"));

    TestClock.value = start + 4 * std.time.ns_per_s;
    try worker.acceptScript(allocator, url, "session=replaced-by-worker; Max-Age=1");
    try browser.acceptScript(allocator, url, "session=replaced-by-host; Max-Age=1");
    const worker_after = (try worker.scriptHeader(allocator, url)).?;
    defer allocator.free(worker_after);
    try std.testing.expectEqualStrings("persistent=only-in-memory; session=replaced-by-worker", worker_after);
    const browser_after = (try browser.header(allocator, url)).?;
    defer allocator.free(browser_after);
    try std.testing.expectEqualStrings("persistent=only-in-memory; session=replaced-by-host", browser_after);

    TestClock.value = start + max_age_ns;
    try std.testing.expectEqual(null, try worker.scriptHeader(allocator, url));
    try std.testing.expectEqual(null, try browser.header(allocator, url));
}

test "a delayed script write preserves the original Max-Age deadline" {
    const allocator = std.testing.allocator;
    var browser: Jar = .{ .clock = TestClock.read };
    defer browser.deinit(allocator);
    const url = "https://localhost/account";
    const start = 10 * std.time.ns_per_s;
    TestClock.value = start;
    try browser.accept(allocator, url, "visible=before");
    try browser.accept(allocator, url, "locked=secret; HttpOnly");

    TestClock.value += 2 * std.time.ns_per_s;
    try browser.acceptScriptAt(allocator, url, "visible=past; Max-Age=1", start);
    try std.testing.expectError(error.HttpOnlyCookie, browser.acceptScriptAt(allocator, url, "locked=past; Max-Age=1", start));
    try std.testing.expectError(error.InvalidCookieTimestamp, browser.acceptScriptAt(allocator, url, "visible=future", start + 10 * std.time.ns_per_s));
    try std.testing.expectEqual(null, try browser.scriptHeader(allocator, url));

    try browser.acceptScriptAt(allocator, url, "visible=briefly; Max-Age=3", start);
    const before_expiry = (try browser.scriptHeader(allocator, url)).?;
    defer allocator.free(before_expiry);
    try std.testing.expectEqualStrings("visible=briefly", before_expiry);
    TestClock.value += std.time.ns_per_s;
    try std.testing.expectEqual(null, try browser.scriptHeader(allocator, url));
}

test "a public cookie origin requires explicit scope and a parent label boundary" {
    const a = std.testing.allocator;
    const url = "https://notarchive.example/";
    var jar: Jar = .{};
    defer jar.deinit(a);
    try std.testing.expectError(error.CookieOriginNotAllowed, jar.accept(a, url, "value=yes"));
    jar.scope = .{ .host = "notarchive.example", .parent = "archive.example" };
    try std.testing.expectError(error.InvalidCookie, jar.accept(a, url, "value=yes; Domain=archive.example"));
    try std.testing.expectError(error.CookieOriginNotAllowed, jar.accept(a, "https://notarchive.example:9443/", "value=yes"));
}
