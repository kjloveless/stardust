const std = @import("std");
const nav = @import("navigation.zig");

pub fn checkOrigin(value: []const u8) !void {
    const uri = try nav.checked(value);
    const path = uri.path.percent_encoded;
    if ((path.len != 0 and !std.mem.eql(u8, path, "/")) or uri.query != null or uri.fragment != null)
        return error.ExpectedOrigin;
    const host = uri.host.?.percent_encoded;
    if (!std.ascii.eqlIgnoreCase(host, "localhost") and !std.mem.eql(u8, host, "127.0.0.1") and
        !std.mem.eql(u8, host, "[::1]")) return error.ExpectedLoopbackOrigin;
}

pub fn javascriptMime(value: []const u8) bool {
    return nav.mimeIs(value, "text/javascript") or nav.mimeIs(value, "application/javascript");
}

pub const Policy = struct {
    pub const denied: Policy = .{ .scripts = false, .images = false, .styles = false, .connect = false };

    scripts: bool,
    external_scripts: bool = false,
    images: bool,
    styles: bool,
    connect: bool,
    inline_sources: ScriptSources = .{},
    search_startup: bool = false,
    marked_inline: bool = false,

    pub fn allowsInline(self: *const Policy, nonce: []const u8) bool {
        if (self.marked_inline) return nonce.len <= 128 and base64Value(nonce);
        for (self.inline_sources.nonces[0..self.inline_sources.count]) |*allowed| {
            if (std.mem.eql(u8, allowed.bytes[0..allowed.len], nonce)) return true;
        }
        return false;
    }

    /// The public startup worker permits string evaluation. Only run when
    /// the response explicitly allows it in script-src as well.
    pub fn searchStartup(header: []const u8) ?Policy {
        // Without an enforced policy the explicit search command still
        // restricts its startup to marked, parser-inserted classic scripts.
        if (header.len == 0) return .{
            .scripts = true,
            .images = false,
            .styles = false,
            .connect = false,
            .marked_inline = true,
            .search_startup = true,
        };
        var policy = parse(header) catch return null;
        if (!policy.search_startup) return null;
        policy.connect = false;
        policy.images = false;
        policy.styles = false;
        return policy;
    }

    pub fn parse(header: []const u8) !Policy {
        const spaces = " \t\r\n";
        var fallback: ?bool = null;
        var scripts: ?ScriptSources = null;
        var script_elements: ?ScriptSources = null;
        var images: ?bool = null;
        var styles: ?bool = null;
        var connect: ?bool = null;
        var bases: ?bool = null;
        var objects: ?bool = null;
        var report_uri = false;
        var directives = std.mem.splitScalar(u8, header, ';');
        while (directives.next()) |directive| {
            var words = std.mem.tokenizeAny(u8, directive, spaces);
            const name = words.next() orelse continue;
            const value = words.next() orelse return error.UnsupportedCsp;
            if (std.ascii.eqlIgnoreCase(name, "script-src") or std.ascii.eqlIgnoreCase(name, "script-src-elem")) {
                const field = if (std.ascii.eqlIgnoreCase(name, "script-src")) &scripts else &script_elements;
                if (field.* != null) return error.UnsupportedCsp;
                field.* = try ScriptSources.parse(value, &words);
                continue;
            }
            if (words.next() != null) return error.UnsupportedCsp;
            if (std.ascii.eqlIgnoreCase(name, "report-uri")) {
                if (report_uri or std.mem.indexOfScalar(u8, value, ',') != null) return error.UnsupportedCsp;
                _ = nav.checked(value) catch return error.UnsupportedCsp;
                report_uri = true;
                continue;
            }
            const self = if (std.ascii.eqlIgnoreCase(value, "'self'"))
                true
            else if (std.ascii.eqlIgnoreCase(value, "'none'"))
                false
            else
                return error.UnsupportedCsp;
            const field = if (std.ascii.eqlIgnoreCase(name, "default-src"))
                &fallback
            else if (std.ascii.eqlIgnoreCase(name, "img-src"))
                &images
            else if (std.ascii.eqlIgnoreCase(name, "style-src"))
                &styles
            else if (std.ascii.eqlIgnoreCase(name, "connect-src"))
                &connect
            else if (std.ascii.eqlIgnoreCase(name, "object-src") and !self)
                &objects
            else if (std.ascii.eqlIgnoreCase(name, "base-uri"))
                &bases
            else
                return error.UnsupportedCsp;
            if (field.* != null) return error.UnsupportedCsp;
            field.* = self;
        }
        const sources = script_elements orelse scripts orelse ScriptSources{ .external = fallback orelse true };
        return .{
            .scripts = sources.external or sources.count > 0,
            .external_scripts = sources.external,
            .images = images orelse fallback orelse true,
            .styles = styles orelse fallback orelse true,
            .connect = connect orelse fallback orelse true,
            .inline_sources = sources,
            .search_startup = script_elements == null and sources.strict and sources.eval and sources.count > 0,
        };
    }
};

const ScriptSources = struct {
    // Keep authorization independent of the network callback's header buffer.
    const Nonce = struct { len: u8, bytes: [128]u8 };

    external: bool = false,
    strict: bool = false,
    eval: bool = false,
    count: usize = 0,
    nonces: [8]Nonce = undefined,

    fn parse(first: []const u8, words: *std.mem.TokenIterator(u8, .any)) !ScriptSources {
        if (std.ascii.eqlIgnoreCase(first, "'none'")) {
            if (words.next() != null) return error.UnsupportedCsp;
            return .{};
        }
        var sources: ScriptSources = .{};
        var fallback_sources = false;
        var current: ?[]const u8 = first;
        while (current) |word| : (current = words.next()) {
            if (std.ascii.eqlIgnoreCase(word, "'self'")) {
                sources.external = true;
                continue;
            }
            if (std.ascii.eqlIgnoreCase(word, "'strict-dynamic'")) {
                sources.strict = true;
                continue;
            }
            if (std.ascii.eqlIgnoreCase(word, "'report-sample'")) continue;
            if (std.ascii.eqlIgnoreCase(word, "'unsafe-eval'")) {
                sources.eval = true;
                continue;
            }
            if (std.ascii.eqlIgnoreCase(word, "'unsafe-inline'") or std.ascii.eqlIgnoreCase(word, "https:") or
                std.ascii.eqlIgnoreCase(word, "http:"))
            {
                fallback_sources = true;
                continue;
            }
            const prefix = "'nonce-";
            if (word.len <= prefix.len + 1 or word[word.len - 1] != '\'' or
                !std.ascii.eqlIgnoreCase(word[0..prefix.len], prefix))
                return error.UnsupportedCsp;
            const nonce = word[prefix.len .. word.len - 1];
            if (!base64Value(nonce) or nonce.len > 128 or sources.count == sources.nonces.len)
                return error.UnsupportedCsp;
            const allowed = &sources.nonces[sources.count];
            @memcpy(allowed.bytes[0..nonce.len], nonce);
            allowed.len = @intCast(nonce.len);
            sources.count += 1;
        }
        if (sources.strict and sources.count == 0) return error.UnsupportedCsp;
        if (fallback_sources and !sources.strict) return error.UnsupportedCsp;
        // Dynamic insertion is unsupported. Parser-inserted URL loads stay
        // blocked in this subset even when fallback sources are present.
        if (sources.strict) sources.external = false;
        return sources;
    }
};

fn base64Value(value: []const u8) bool {
    const body = std.mem.trimEnd(u8, value, "=");
    if (body.len == 0 or value.len - body.len > 2) return false;
    for (body) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '+' and byte != '/' and byte != '-' and byte != '_')
            return false;
    }
    return true;
}

test "the experiment requires a loopback HTTPS origin" {
    try checkOrigin("https://localhost:8443");
    try checkOrigin("https://127.0.0.1:8443/");
    try checkOrigin("https://[::1]:8443");
    try std.testing.expectError(error.ExpectedLoopbackOrigin, checkOrigin("https://example.org"));
    try std.testing.expectError(error.ExpectedOrigin, checkOrigin("https://localhost:8443/a"));
}

test "CSP inherits defaults and rejects unsupported policies" {
    const policy = try Policy.parse("default-src 'none'; script-src 'self'; base-uri 'none'");
    try std.testing.expect(policy.scripts and !policy.images and !policy.styles);
    try std.testing.expect(!(try Policy.parse("script-src 'none'; img-src 'self'")).scripts);
    try std.testing.expectError(error.UnsupportedCsp, Policy.parse("script-src *"));
    try std.testing.expectError(error.UnsupportedCsp, Policy.parse("script-src 'self'; script-src 'none'"));
    try std.testing.expectError(error.UnsupportedCsp, Policy.parse("script-src 'self', script-src 'none'"));
}

test "CSP connect sources override the default and reject ambiguous policies" {
    try std.testing.expect((try Policy.parse("")).connect);
    try std.testing.expect((try Policy.parse("default-src 'self'")).connect);
    try std.testing.expect(!(try Policy.parse("default-src 'none'; script-src 'self'")).connect);
    try std.testing.expect((try Policy.parse("default-src 'none'; CONNECT-SRC 'SELF'")).connect);
    try std.testing.expect(!(try Policy.parse("default-src 'self'; connect-src 'none'")).connect);
    try std.testing.expect(!Policy.denied.connect);
    try std.testing.expectError(error.UnsupportedCsp, Policy.parse("connect-src"));
    try std.testing.expectError(error.UnsupportedCsp, Policy.parse("connect-src *"));
    try std.testing.expectError(error.UnsupportedCsp, Policy.parse("connect-src https://example.com"));
    try std.testing.expectError(error.UnsupportedCsp, Policy.parse("connect-src 'self' 'none'"));
    try std.testing.expectError(error.UnsupportedCsp, Policy.parse("connect-src 'self'; CONNECT-SRC 'none'"));
    try std.testing.expectError(error.UnsupportedCsp, Policy.parse("connect-src 'self', connect-src 'none'"));
}

test "CSP nonces authorize matching inline scripts without authorizing URL loads" {
    var header = "default-src 'none'; script-src 'nonce-Cat+/' 'nonce-dog_='; img-src 'self'".*;
    const policy = try Policy.parse(&header);
    @memset(&header, 0);
    try std.testing.expect(policy.scripts and !policy.external_scripts and policy.images and !policy.styles);
    try std.testing.expect(policy.allowsInline("Cat+/"));
    try std.testing.expect(policy.allowsInline("dog_="));
    try std.testing.expect(!policy.allowsInline("cat+/"));
    try std.testing.expect(!policy.allowsInline("dog/="));
    try std.testing.expect(!policy.allowsInline(""));
    try std.testing.expect(!(try Policy.parse("")).allowsInline("Cat+/"));
}

test "CSP script-src-elem overrides script-src and ambiguous policies are rejected" {
    const policy = try Policy.parse("script-src 'nonce-old'; script-src-elem 'self' 'nonce-new'");
    try std.testing.expect(policy.scripts and policy.external_scripts);
    try std.testing.expect(policy.allowsInline("new"));
    try std.testing.expect(!policy.allowsInline("old"));
    try std.testing.expectError(error.UnsupportedCsp, Policy.parse("script-src 'strict-dynamic' https:"));
    try std.testing.expectError(error.UnsupportedCsp, Policy.parse("script-src 'none' 'nonce-Cat'"));
    try std.testing.expectError(error.UnsupportedCsp, Policy.parse("script-src 'nonce-Cat===='"));
    try std.testing.expectError(error.UnsupportedCsp, Policy.parse("style-src 'nonce-Cat'"));
    try std.testing.expectError(error.UnsupportedCsp, Policy.parse("script-src 'nonce-Cat', script-src 'none'"));
}

test "strict dynamic startup policy accepts only explicitly nonced inline scripts" {
    const policy = try Policy.parse("object-src 'none'; base-uri 'self'; " ++
        "script-src 'nonce-startup' 'strict-dynamic' 'report-sample' 'unsafe-eval' 'unsafe-inline' https: http:; " ++
        "report-uri https://example.org/report");
    try std.testing.expect(policy.scripts and !policy.external_scripts);
    try std.testing.expect(policy.allowsInline("startup"));
    try std.testing.expect(!policy.allowsInline(""));
    try std.testing.expectError(error.UnsupportedCsp, Policy.parse("script-src 'unsafe-inline' https:"));
}

test "public search startup distinguishes absent policy from restrictions" {
    const absent = Policy.searchStartup("").?;
    try std.testing.expect(absent.allowsInline("cat") and !absent.allowsInline("") and !absent.external_scripts);
    for ([_][]const u8{
        "script-src 'self'",
        "script-src 'nonce-cat' 'strict-dynamic'",
        "script-src 'nonce-cat' 'unsafe-eval'",
        "script-src 'none'; script-src-elem 'nonce-cat' 'strict-dynamic' 'unsafe-eval'",
        "script-src 'nonce-cat' 'strict-dynamic' 'unsafe-eval'; sandbox",
    }) |header| try std.testing.expect(Policy.searchStartup(header) == null);
    const policy = Policy.searchStartup("script-src 'nonce-cat' 'strict-dynamic' 'unsafe-eval'").?;
    try std.testing.expect(policy.allowsInline("cat"));
    try std.testing.expect(!policy.external_scripts and !policy.images and !policy.styles and !policy.connect);
}
