const std = @import("std");
const win = @import("win32");
const nav = @import("../../net/navigation.zig");
const allocator = std.heap.c_allocator;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;

pub const response_message = win.WM_APP + 1;
const max_set_cookies = 32;
const CacheHeaders = @import("../../browser/cache.zig").Headers;
extern fn browser_network_response(u64, c_uint, ?[*:0]const u8, ?[*:0]const u8, ?[*]const u8, usize, ?[*:0]const u8, ?[*:0]const u8, ?[*]const [*:0]const u8, usize, ?*const CacheHeaders) void;

var active_requests: usize = 0;
var http_session: win.HINTERNET = null;

// The worker transfers ownership to the UI thread through PostMessageW.
pub fn receive(lparam: win.LPARAM) void {
    const result: *Download = @ptrFromInt(@as(usize, @bitCast(lparam)));
    defer result.destroy();
    active_requests -= 1;
    var set_cookies: [max_set_cookies][*:0]const u8 = undefined;
    for (result.set_cookies[0..result.set_cookie_count], 0..) |value, i| set_cookies[i] = value.ptr;
    browser_network_response(
        result.id,
        result.status,
        if (result.location) |value| value.ptr else null,
        if (result.content_type) |value| value.ptr else null,
        result.body.items.ptr,
        result.body.items.len,
        if (result.problem) |value| value.ptr else null,
        if (result.csp) |value| value.ptr else null,
        if (result.set_cookie_count > 0) &set_cookies else null,
        result.set_cookie_count,
        &result.cache_headers,
    );
}

const Download = struct {
    session: win.HINTERNET,
    cache_headers: CacheHeaders = .{},
    validators: ?[:0]u16 = null,
    id: u64,
    limit: usize,
    owner: win.HWND,
    url: [:0]u16,
    form_body: ?[]u8 = null,
    cookie_header: ?[:0]u16 = null,
    status: c_uint = 0,
    body: std.ArrayList(u8) = .empty,
    location: ?[:0]u8 = null,
    content_type: ?[:0]u8 = null,
    csp: ?[:0]u8 = null,
    set_cookies: [max_set_cookies][:0]u8 = undefined,
    set_cookie_count: usize = 0,
    problem: ?[:0]const u8 = null,

    fn destroy(self: *Download) void {
        allocator.free(self.url);
        if (self.validators) |v| allocator.free(v);
        inline for (@typeInfo(CacheHeaders).@"struct".field_names) |name| {
            if (@field(self.cache_headers, name)) |value| allocator.free(std.mem.span(value));
        }
        if (self.form_body) |data| allocator.free(data);
        if (self.cookie_header) |value| allocator.free(value);
        self.body.deinit(allocator);
        if (self.location) |value| allocator.free(value);
        if (self.content_type) |value| allocator.free(value);
        if (self.csp) |value| allocator.free(value);
        for (self.set_cookies[0..self.set_cookie_count]) |value| allocator.free(value);
        allocator.destroy(self);
    }

    fn fetch(self: *Download) !void {
        const started = win.GetTickCount64();
        var components: win.URL_COMPONENTS = std.mem.zeroes(win.URL_COMPONENTS);
        components.dwStructSize = @sizeOf(win.URL_COMPONENTS);
        components.dwSchemeLength = 1;
        components.dwHostNameLength = 1;
        components.dwUserNameLength = 1;
        components.dwPasswordLength = 1;
        components.dwUrlPathLength = 1;
        components.dwExtraInfoLength = 1;
        if (win.WinHttpCrackUrl(self.url.ptr, @intCast(self.url.len), win.ICU_REJECT_USERPWD, &components) == 0 or
            components.nScheme != win.INTERNET_SCHEME_HTTPS or components.dwHostNameLength == 0 or
            components.dwUserNameLength != 0 or components.dwPasswordLength != 0)
            return error.Address;
        const host = try allocator.dupeSentinel(u16, components.lpszHostName[0..components.dwHostNameLength], 0);
        defer allocator.free(host);
        var request_path: std.ArrayList(u16) = .empty;
        defer request_path.deinit(allocator);
        try request_path.appendSlice(allocator, if (components.dwUrlPathLength == 0)
            wide("/")
        else
            components.lpszUrlPath[0..components.dwUrlPathLength]);
        if (components.dwExtraInfoLength != 0)
            try request_path.appendSlice(allocator, components.lpszExtraInfo[0..components.dwExtraInfoLength]);
        try request_path.append(allocator, 0);
        const connection = win.WinHttpConnect(self.session, host.ptr, components.nPort, 0) orelse return error.Transport;
        defer _ = win.WinHttpCloseHandle(connection);
        const request = win.WinHttpOpenRequest(connection, if (self.form_body != null) wide("POST") else wide("GET"), @ptrCast(request_path.items.ptr), null, null, null, win.WINHTTP_FLAG_SECURE) orelse return error.Transport;
        defer _ = win.WinHttpCloseHandle(request);
        var flags: win.DWORD = win.WINHTTP_DISABLE_REDIRECTS | win.WINHTTP_DISABLE_COOKIES | win.WINHTTP_DISABLE_AUTHENTICATION;
        if (win.WinHttpSetOption(request, win.WINHTTP_OPTION_DISABLE_FEATURE, &flags, @sizeOf(win.DWORD)) == 0)
            return error.Transport;
        var decompress: win.DWORD = win.WINHTTP_DECOMPRESSION_FLAG_GZIP | win.WINHTTP_DECOMPRESSION_FLAG_DEFLATE;
        if (win.WinHttpSetOption(request, win.WINHTTP_OPTION_DECOMPRESSION, &decompress, @sizeOf(win.DWORD)) == 0)
            return error.Transport;
        for ([_]?[:0]u16{ self.cookie_header, self.validators }) |field| {
            const value = field orelse continue;
            if (win.WinHttpAddRequestHeaders(request, value.ptr, @intCast(value.len), win.WINHTTP_ADDREQ_FLAG_ADD) == 0)
                return error.Transport;
        }
        const content_header = wide("Content-Type: application/x-www-form-urlencoded\r\n");
        const body = self.form_body;
        const length: win.DWORD = if (body) |data| @intCast(data.len) else 0;
        const outgoing: win.LPVOID = if (body != null and length != 0) @ptrCast(body.?.ptr) else null;
        if (win.WinHttpSendRequest(request, if (body != null) content_header else null, if (body != null) content_header.len else 0, outgoing, length, length, 0) == 0 or win.WinHttpReceiveResponse(request, null) == 0) {
            return switch (win.GetLastError()) {
                win.ERROR_WINHTTP_SECURE_FAILURE, win.ERROR_WINHTTP_SECURE_CERT_DATE_INVALID, win.ERROR_WINHTTP_SECURE_CERT_CN_INVALID, win.ERROR_WINHTTP_SECURE_INVALID_CA => error.Certificate,
                win.ERROR_WINHTTP_TIMEOUT => error.Timeout,
                else => error.Transport,
            };
        }
        var size: win.DWORD = @sizeOf(win.DWORD);
        if (win.WinHttpQueryHeaders(request, win.WINHTTP_QUERY_STATUS_CODE | win.WINHTTP_QUERY_FLAG_NUMBER, null, &self.status, &size, null) == 0) return error.Transport;
        try self.readSetCookies(request);
        if (nav.isRedirect(self.status)) {
            self.location = try header(request, win.WINHTTP_QUERY_LOCATION);
            return;
        }
        if (self.status == 200 or self.status == 304) {
            inline for (@typeInfo(CacheHeaders).@"struct".field_names, .{
                win.WINHTTP_QUERY_CACHE_CONTROL, win.WINHTTP_QUERY_VARY, win.WINHTTP_QUERY_ETAG,
                win.WINHTTP_QUERY_LAST_MODIFIED, win.WINHTTP_QUERY_DATE, win.WINHTTP_QUERY_AGE,
                win.WINHTTP_QUERY_EXPIRES,
            }) |name, field| {
                const value = cacheHeader(request, field) catch {
                    // Ambiguous or oversized metadata makes this response uncacheable.
                    if (self.cache_headers.control) |old| allocator.free(std.mem.span(old));
                    self.cache_headers.control = null;
                    self.cache_headers.control = (try allocator.dupeSentinel(u8, "no-store", 0)).ptr;
                    break;
                };
                if (value) |v| @field(self.cache_headers, name) = v.ptr;
            }
        }
        if (self.status == 304) return;
        self.content_type = try header(request, win.WINHTTP_QUERY_CONTENT_TYPE);
        self.csp = try contentSecurityPolicy(request);
        var buffer: [16 * 1024]u8 = undefined;
        while (true) {
            if (win.GetTickCount64() - started > 30_000) return error.Timeout;
            var bytes: win.DWORD = 0;
            if (win.WinHttpReadData(request, &buffer, buffer.len, &bytes) == 0) return error.Transport;
            if (bytes == 0) break;
            if (bytes > self.limit - self.body.items.len) return error.TooLarge;
            try self.body.appendSlice(allocator, buffer[0..bytes]);
        }
    }

    fn readSetCookies(self: *Download, request: win.HINTERNET) !void {
        var index: win.DWORD = 0;
        var buffer: [4097]u16 = undefined;
        while (index < max_set_cookies) {
            const requested = index;
            var size: win.DWORD = @sizeOf(@TypeOf(buffer));
            if (win.WinHttpQueryHeaders(request, win.WINHTTP_QUERY_SET_COOKIE, null, &buffer, &size, &index) == 0) {
                if (win.GetLastError() != win.ERROR_INSUFFICIENT_BUFFER) break;
                index = requested + 1;
                continue;
            }
            const value = buffer[0 .. size / @sizeOf(u16)];
            if (std.mem.indexOfScalar(u16, value, 0) != null) continue;
            const cookie = std.unicode.utf16LeToUtf8AllocZ(allocator, value) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            self.set_cookies[self.set_cookie_count] = cookie;
            self.set_cookie_count += 1;
        }
    }
};

fn cacheHeader(request: win.HINTERNET, field: win.DWORD) !?[:0]u8 {
    var buffer: [2048]u16 = undefined;
    var size: win.DWORD = @sizeOf(@TypeOf(buffer));
    var index: win.DWORD = 0;
    if (win.WinHttpQueryHeaders(request, field, null, &buffer, &size, &index) == 0) {
        if (win.GetLastError() == win.ERROR_WINHTTP_HEADER_NOT_FOUND) return null;
        return error.InvalidHeader;
    }
    const len = size / 2;
    size = 0;
    if (win.WinHttpQueryHeaders(request, field, null, null, &size, &index) != 0 or win.GetLastError() != win.ERROR_WINHTTP_HEADER_NOT_FOUND)
        return error.DuplicateHeader;
    return try std.unicode.utf16LeToUtf8AllocZ(allocator, buffer[0..len]);
}

fn header(request: win.HINTERNET, field: win.DWORD) !?[:0]u8 {
    var buffer: [nav.max_url + 1]u16 = undefined;
    var size: win.DWORD = @sizeOf(@TypeOf(buffer));
    if (win.WinHttpQueryHeaders(request, field, null, &buffer, &size, null) == 0) return null;
    const value = buffer[0 .. size / @sizeOf(u16)];
    if (value.len > 0 and value[value.len - 1] == 0)
        return try std.unicode.utf16LeToUtf8AllocZ(allocator, value[0 .. value.len - 1]);
    return try std.unicode.utf16LeToUtf8AllocZ(allocator, value);
}

fn contentSecurityPolicy(request: win.HINTERNET) !?[:0]u8 {
    const name = wide("Content-Security-Policy");
    var buffer: [4096]u16 = undefined;
    var size: win.DWORD = @sizeOf(@TypeOf(buffer));
    var index: win.DWORD = 0;
    if (win.WinHttpQueryHeaders(request, win.WINHTTP_QUERY_CUSTOM, name, &buffer, &size, &index) == 0) {
        if (win.GetLastError() == win.ERROR_WINHTTP_HEADER_NOT_FOUND) return null;
        return try allocator.dupeSentinel(u8, "unsupported", 0);
    }
    const value = try std.unicode.utf16LeToUtf8AllocZ(allocator, buffer[0 .. size / @sizeOf(u16)]);
    errdefer allocator.free(value);
    size = 0;
    if (win.WinHttpQueryHeaders(request, win.WINHTTP_QUERY_CUSTOM, name, null, &size, &index) == 0 and
        win.GetLastError() == win.ERROR_WINHTTP_HEADER_NOT_FOUND) return value;
    const unsupported = try allocator.dupeSentinel(u8, "unsupported", 0);
    allocator.free(value);
    return unsupported;
}

fn worker(pointer: ?*anyopaque) callconv(.winapi) win.DWORD {
    const request: *Download = @ptrCast(@alignCast(pointer.?));
    request.fetch() catch |err| {
        request.problem = switch (err) {
            error.Address => "The HTTPS address is not valid.",
            error.Certificate => "The connection failed certificate validation.",
            error.Timeout => "The HTTPS connection timed out.",
            error.TooLarge => "The response exceeded the download limit.",
            else => "The HTTPS request could not complete.",
        };
    };
    if (win.PostMessageW(request.owner, response_message, 0, @bitCast(@intFromPtr(request))) == 0)
        request.destroy();
    return 0;
}

fn sessionHandle() !win.HINTERNET {
    if (http_session != null) return http_session;
    const session = win.WinHttpOpen(wide("Stardust/0.1"), win.WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, null, null, 0) orelse return error.Transport;
    errdefer _ = win.WinHttpCloseHandle(session);
    if (win.WinHttpSetTimeouts(session, 5000, 12000, 12000, 12000) == 0) return error.Transport;
    var protocols: win.DWORD = win.WINHTTP_PROTOCOL_FLAG_HTTP2;
    _ = win.WinHttpSetOption(session, win.WINHTTP_OPTION_ENABLE_HTTP_PROTOCOL, &protocols, @sizeOf(win.DWORD));
    http_session = session;
    return session;
}

pub fn start(owner: win.HWND, id: u64, url: [*:0]const u8, limit: usize, body: ?[]const u8, cookie: ?[*:0]const u8, etag: ?[*:0]const u8, modified: ?[*:0]const u8) !void {
    if (active_requests >= 24 or owner == null) return error.Unavailable;
    const session = try sessionHandle();
    const request = try allocator.create(Download);
    request.* = .{
        .owner = owner,
        .session = session,
        .id = id,
        .limit = limit,
        .url = std.unicode.utf8ToUtf16LeAllocZ(allocator, std.mem.span(url)) catch |err| {
            allocator.destroy(request);
            return err;
        },
    };
    errdefer request.destroy();
    if (body) |data| request.form_body = try allocator.dupe(u8, data);
    if (cookie) |value| {
        const field = try std.fmt.allocPrint(allocator, "Cookie: {s}\r\n", .{std.mem.span(value)});
        defer allocator.free(field);
        request.cookie_header = try std.unicode.utf8ToUtf16LeAllocZ(allocator, field);
    }
    if (etag != null or modified != null) {
        var buf: [2200]u8 = undefined;
        var headers = std.Io.Writer.fixed(&buf);
        if (etag) |value| try headers.print("If-None-Match: {s}\r\n", .{std.mem.span(value)});
        if (modified) |value| try headers.print("If-Modified-Since: {s}\r\n", .{std.mem.span(value)});
        request.validators = try std.unicode.utf8ToUtf16LeAllocZ(allocator, headers.buffered());
    }
    const task = win.CreateThread(null, 0, worker, request, 0, null) orelse return error.Transport;
    active_requests += 1;
    _ = win.CloseHandle(task);
}
