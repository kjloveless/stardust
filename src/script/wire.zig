//! Messages shared by the browser and worker. Numbers are little-endian u32s.
//! Decoded strings borrow their bytes from the incoming message.
const std = @import("std");
const cookies = @import("../net/cookies.zig");
const nav = @import("../net/navigation.zig");

pub const max_message = 64 * 1024;
pub const max_page_message = nav.max_document + nav.max_url + 8;
pub const version = 8;
pub const max_fetch_jobs = 8;
pub const max_fetch_body = 24 * 1024;
pub const max_cookie_writes = 32;
pub const max_cookie_field = 4096;
pub const max_timer_delay_ms: u32 = 2147483647;
// Explicit IDs keep the native hosts and worker in sync. The load command
// also selects the larger page limit in platform/script_platform.h.
pub const Command = enum(u32) {
    click = 2,
    load_page = 5,
    evaluate_script = 6,
    document_ready = 7,
    timer_tick = 8,
    fetch_result = 9,
    evaluate_inline = 10,
    window_load = 11,
    document_interactive = 12,
};

pub const Change = struct { node: u32, text: []const u8 };
pub const Image = struct { parent: u32, src: []const u8, alt: []const u8 };
pub const Navigation = struct { url: []const u8, replace: bool };
pub const CookieWrite = struct { field: []const u8, written_at: u64 };
pub const FetchRequest = struct { id: u32, url: []const u8 };
pub const Snapshot = struct { handlers: []const u32, changes: []const Change, images: []const Image, timer_delay_ms: ?u32, cookie_writes: []const CookieWrite, navigation: ?Navigation, fetches: []const FetchRequest, diagnostic: []const u8 };

pub const Encoder = struct {
    bytes: []u8,
    offset: usize = 0,

    pub fn number(self: *Encoder, value: u32) !void {
        if (self.offset + 4 > self.bytes.len) return error.MessageTooLarge;
        std.mem.writeInt(u32, self.bytes[self.offset..][0..4], value, .little);
        self.offset += 4;
    }

    pub fn string(self: *Encoder, value: []const u8) !void {
        try self.number(std.math.cast(u32, value.len) orelse return error.MessageTooLarge);
        if (value.len > self.bytes.len - self.offset) return error.MessageTooLarge;
        @memcpy(self.bytes[self.offset..][0..value.len], value);
        self.offset += value.len;
    }
};

const Decoder = struct {
    bytes: []const u8,

    fn number(self: *Decoder) !u32 {
        if (self.bytes.len < 4) return error.InvalidMessage;
        const value = std.mem.readInt(u32, self.bytes[0..4], .little);
        self.bytes = self.bytes[4..];
        return value;
    }

    fn blob(self: *Decoder) ![]const u8 {
        const len = try self.number();
        if (len > self.bytes.len) return error.InvalidMessage;
        const value = self.bytes[0..len];
        self.bytes = self.bytes[len..];
        return value;
    }

    fn string(self: *Decoder) ![]const u8 {
        const value = try self.blob();
        if (!std.unicode.utf8ValidateSlice(value) or std.mem.indexOfScalar(u8, value, 0) != null)
            return error.InvalidMessage;
        return value;
    }
};

pub const PageLoad = struct { url: []const u8, html: []const u8 };

/// The caller owns the returned frame. Each string starts with a u32 length.
pub fn encodePage(allocator: std.mem.Allocator, url: []const u8, source: []const u8) ![]u8 {
    if (url.len > nav.max_url or source.len > nav.max_document) return error.MessageTooLarge;
    if (url.len == 0 or std.mem.indexOfScalar(u8, source, 0) != null) return error.InvalidMessage;
    const frame = try allocator.alloc(u8, url.len + source.len + 8);
    errdefer allocator.free(frame);
    var wire: Encoder = .{ .bytes = frame };
    try wire.string(url);
    try wire.string(source);
    return frame;
}

pub fn decodePage(bytes: []const u8) !PageLoad {
    if (bytes.len > max_page_message) return error.InvalidMessage;
    var wire: Decoder = .{ .bytes = bytes };
    const url = try wire.string();
    const source = try wire.string();
    if (url.len == 0 or url.len > nav.max_url or source.len > nav.max_document or wire.bytes.len != 0) return error.InvalidMessage;
    return .{ .url = url, .html = source };
}

pub const Task = struct { url: []const u8, source: []const u8, cookies: []const cookies.Cookie };

pub fn encodeTask(buffer: []u8, url: []const u8, source: []const u8, entries: []const cookies.Cookie) ![]const u8 {
    if (entries.len > max_cookie_writes) return error.InvalidMessage;
    var wire: Encoder = .{ .bytes = buffer[0..@min(max_message, buffer.len)] };
    try wire.string(url);
    try wire.string(source);
    try wire.number(@intCast(entries.len));
    for (entries) |cookie| {
        try wire.string(cookie.name);
        try wire.string(if (cookie.http_only) "" else cookie.value);
        try wire.string(cookie.path);
        try wire.number(@intFromBool(cookie.http_only));
        const expiry = cookie.expires_at orelse 0;
        try wire.number(@truncate(expiry));
        try wire.number(@intCast(expiry >> 32));
    }
    return wire.bytes[0..wire.offset];
}

pub fn decodeTask(allocator: std.mem.Allocator, bytes: []const u8) !Task {
    if (bytes.len > max_message) return error.InvalidMessage;
    var wire: Decoder = .{ .bytes = bytes };
    const url = try wire.string();
    if (url.len == 0 or url.len > nav.max_url) return error.InvalidMessage;
    const source = try wire.blob();
    const count = try wire.number();
    if (count > max_cookie_writes or count > wire.bytes.len / 24) return error.InvalidMessage;
    const entries = try allocator.alloc(cookies.Cookie, count);
    errdefer allocator.free(entries);
    for (entries) |*cookie| {
        const name = try wire.string();
        const value = try wire.string();
        const path = try wire.string();
        const flag = try wire.number();
        const expiry_low = try wire.number();
        const expiry_high = try wire.number();
        const expiry = (@as(u64, expiry_high) << 32) | expiry_low;
        if (name.len == 0 or name.len > max_cookie_field or value.len > max_cookie_field or
            path.len == 0 or path.len > nav.max_url or flag > 1 or (flag == 1 and value.len != 0))
            return error.InvalidMessage;
        cookie.* = .{
            .name = name,
            .value = value,
            .path = path,
            .http_only = flag == 1,
            .expires_at = if (expiry == 0) null else expiry,
        };
    }
    if (wire.bytes.len != 0) return error.InvalidMessage;
    return .{ .url = url, .source = source, .cookies = entries };
}

pub const FetchResult = struct { status: u32, url: []const u8, body: []const u8, failed: bool };

pub fn encodeFetchResult(buffer: []u8, result: FetchResult) ![]const u8 {
    var wire: Encoder = .{ .bytes = buffer[0..@min(max_message, buffer.len)] };
    try wire.number(if (result.failed) 0 else result.status);
    try wire.string(result.url);
    try wire.string(result.body);
    return wire.bytes[0..wire.offset];
}

pub fn decodeFetchResult(bytes: []const u8) !FetchResult {
    var wire: Decoder = .{ .bytes = bytes };
    const status = try wire.number();
    const url = try wire.string();
    const body = try wire.blob();
    if (url.len > nav.max_url or body.len > max_fetch_body or !std.unicode.utf8ValidateSlice(body) or
        wire.bytes.len != 0 or (status != 0 and (status < 200 or status > 599 or url.len == 0)) or
        (status == 0 and (url.len != 0 or body.len != 0))) return error.InvalidMessage;
    return .{ .status = status, .url = url, .body = body, .failed = status == 0 };
}

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8, node_count: usize) !Snapshot {
    if (bytes.len > max_message) return error.InvalidMessage;
    var wire: Decoder = .{ .bytes = bytes };
    if (try wire.number() != version) return error.InvalidMessage;
    const handlers_count = try wire.number();
    if (handlers_count > node_count or handlers_count > wire.bytes.len / 4) return error.InvalidMessage;
    const handlers = try allocator.alloc(u32, handlers_count);
    errdefer allocator.free(handlers);
    for (handlers) |*id| {
        id.* = try wire.number();
        if (id.* == 0 or id.* >= node_count) return error.InvalidMessage;
    }
    const changes_count = try wire.number();
    if (changes_count > node_count or changes_count > wire.bytes.len / 8) return error.InvalidMessage;
    const changes = try allocator.alloc(Change, changes_count);
    errdefer allocator.free(changes);
    for (changes) |*change| {
        const id = try wire.number();
        if (id == 0 or id >= node_count) return error.InvalidMessage;
        change.* = .{ .node = id, .text = try wire.string() };
    }
    const image_count = try wire.number();
    if (image_count > 32 or image_count > wire.bytes.len / 12) return error.InvalidMessage;
    const images = try allocator.alloc(Image, image_count);
    errdefer allocator.free(images);
    for (images) |*image| {
        const parent = try wire.number();
        if (parent == 0 or parent >= node_count) return error.InvalidMessage;
        const src = try wire.string();
        const alt = try wire.string();
        if (src.len == 0 or src.len > 8192 or alt.len > 1024) return error.InvalidMessage;
        image.* = .{ .parent = parent, .src = src, .alt = alt };
    }
    const timer = try wire.number();
    if (timer > max_timer_delay_ms + 1) return error.InvalidMessage;
    const cookie_count = try wire.number();
    if (cookie_count > max_cookie_writes or cookie_count > wire.bytes.len / 12) return error.InvalidMessage;
    const cookie_writes = try allocator.alloc(CookieWrite, cookie_count);
    errdefer allocator.free(cookie_writes);
    for (cookie_writes) |*write| {
        const field = try wire.string();
        if (field.len == 0 or field.len > max_cookie_field) return error.InvalidMessage;
        const low = try wire.number();
        const high = try wire.number();
        write.* = .{ .field = field, .written_at = (@as(u64, high) << 32) | low };
    }
    const navigation: ?Navigation = switch (try wire.number()) {
        0 => null,
        1, 2 => |mode| blk: {
            const url = try wire.string();
            if (url.len == 0 or url.len > nav.max_url) return error.InvalidMessage;
            break :blk .{ .url = url, .replace = mode == 2 };
        },
        else => return error.InvalidMessage,
    };
    const fetch_count = try wire.number();
    if (fetch_count > max_fetch_jobs or fetch_count > wire.bytes.len / 8) return error.InvalidMessage;
    const fetches = try allocator.alloc(FetchRequest, fetch_count);
    errdefer allocator.free(fetches);
    for (fetches, 0..) |*fetch, index| {
        const id = try wire.number();
        const url = try wire.string();
        if (id == 0 or url.len == 0 or url.len > nav.max_url) return error.InvalidMessage;
        for (fetches[0..index]) |prior| {
            if (prior.id == id) return error.InvalidMessage;
        }
        fetch.* = .{ .id = id, .url = url };
    }
    const diagnosis = try wire.string();
    if (wire.bytes.len != 0) return error.InvalidMessage;
    return .{ .handlers = handlers, .changes = changes, .images = images, .timer_delay_ms = if (timer == 0) null else timer - 1, .cookie_writes = cookie_writes, .navigation = navigation, .fetches = fetches, .diagnostic = diagnosis };
}

test "script replies reject truncated data and node IDs from another document" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var buffer: [128]u8 = undefined;
    var wire: Encoder = .{ .bytes = &buffer };
    try wire.number(version);
    try wire.number(1);
    try wire.number(3);
    try wire.number(1);
    try wire.number(2);
    try wire.string("Hello");
    try wire.number(0);
    try wire.number(1);
    try wire.number(1);
    try wire.string("view=cats; Path=/");
    try wire.number(42);
    try wire.number(1);
    try wire.number(2);
    try wire.string("#cats");
    try wire.number(0);
    try wire.string("");
    const bytes = buffer[0..wire.offset];
    const reply = try decode(arena.allocator(), bytes, 4);
    try std.testing.expectEqualSlices(u32, &.{3}, reply.handlers);
    try std.testing.expectEqualStrings("Hello", reply.changes[0].text);
    try std.testing.expectEqual(@as(?u32, 0), reply.timer_delay_ms);
    try std.testing.expectEqualStrings("view=cats; Path=/", reply.cookie_writes[0].field);
    try std.testing.expectEqual(@as(u64, 0x1_0000002a), reply.cookie_writes[0].written_at);
    try std.testing.expectEqualStrings("#cats", reply.navigation.?.url);
    try std.testing.expect(reply.navigation.?.replace);
    try std.testing.expectError(error.InvalidMessage, decode(arena.allocator(), bytes, 3));
    try std.testing.expectError(error.InvalidMessage, decode(arena.allocator(), bytes[0 .. bytes.len - 1], 4));
}

test "controlled page frames preserve navigation URL and reject extra bytes" {
    const allocator = std.testing.allocator;
    const data = try encodePage(allocator, "https://localhost:8443/index.html?cats#preview", "<p>Cats</p>");
    defer allocator.free(data);
    const page = try decodePage(data);
    try std.testing.expectEqualStrings("https://localhost:8443/index.html?cats#preview", page.url);
    try std.testing.expectEqualStrings("<p>Cats</p>", page.html);
    const extra = try std.mem.concat(allocator, u8, &.{ data, "\x00" });
    defer allocator.free(extra);
    try std.testing.expectError(error.InvalidMessage, decodePage(extra));
    try std.testing.expectError(error.InvalidMessage, encodePage(allocator, page.url, "a\x00b"));
    try std.testing.expectError(error.InvalidMessage, decodePage(data[0 .. data.len - 1]));
}

test "controlled tasks keep HttpOnly values out of the wire frame" {
    const allocator = std.testing.allocator;
    var buffer: [256]u8 = undefined;
    const task = try encodeTask(&buffer, "https://localhost:8443/", "code", &.{
        .{ .name = "visible", .value = "cats", .path = "/", .http_only = false, .expires_at = 0x1_23456789 },
        .{ .name = "secret", .value = "must-not-cross-ipc", .path = "/", .http_only = true },
    });
    try std.testing.expect(std.mem.indexOf(u8, task, "must-not-cross-ipc") == null);
    const decoded = try decodeTask(allocator, task);
    defer allocator.free(decoded.cookies);
    try std.testing.expectEqualStrings("code", decoded.source);
    try std.testing.expectEqualStrings("cats", decoded.cookies[0].value);
    try std.testing.expectEqual(@as(?u64, 0x1_23456789), decoded.cookies[0].expires_at);
    try std.testing.expect(decoded.cookies[1].http_only);
    try std.testing.expectEqualStrings("", decoded.cookies[1].value);
    try std.testing.expectError(error.InvalidMessage, decodeTask(allocator, task[0 .. task.len - 1]));
}

test "fetch results preserve HTTP errors and reject malformed results" {
    var buffer: [256]u8 = undefined;
    const data = try encodeFetchResult(&buffer, .{
        .status = 404,
        .url = "https://localhost:8443/missing",
        .body = "{\"message\":\"missing\"}",
        .failed = false,
    });
    const response = try decodeFetchResult(data);
    try std.testing.expect(!response.failed);
    try std.testing.expectEqual(@as(u32, 404), response.status);
    try std.testing.expectEqualStrings("{\"message\":\"missing\"}", response.body);
    try std.testing.expectError(error.InvalidMessage, decodeFetchResult(data[0 .. data.len - 1]));
}
