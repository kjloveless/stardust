// Private cache for anonymous static subresources. The caller checks resource
// permissions before every lookup, including after navigation.
const std = @import("std");
const dates = @import("session_cookies.zig");
const css = @import("css.zig");
const nav = @import("navigation.zig");
const Allocator = std.mem.Allocator;
const Hash = std.crypto.hash.sha2.Sha256;
pub const Key = [32]u8;
const max_bytes = 64 * 1024 * 1024;
const max_record = 1024 * 1024 + 8192;
const io = std.Io.Threaded.global_single_threaded.io();

pub fn now() u64 {
    return @intCast(@max(0, std.Io.Clock.real.now(io).toSeconds()));
}

pub fn key(document: []const u8, url: []const u8, kind: []const u8) Key {
    const origin_end = std.mem.indexOfAnyPos(u8, document, @min(8, document.len), "/?#") orelse document.len;
    var h = Hash.init(.{});
    h.update(document[0..origin_end]);
    h.update("\x00");
    h.update(kind);
    h.update("\x00");
    h.update(nav.withoutFragment(url));
    return h.finalResult();
}

pub const Headers = extern struct {
    control: ?[*:0]const u8 = null,
    vary: ?[*:0]const u8 = null,
    etag: ?[*:0]const u8 = null,
    modified: ?[*:0]const u8 = null,
    date: ?[*:0]const u8 = null,
    age: ?[*:0]const u8 = null,
    expires: ?[*:0]const u8 = null,

    pub fn isPublic(self: Headers) bool {
        var directives = std.mem.splitScalar(u8, field(self.control), ',');
        while (directives.next()) |part| {
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, part, " \t"), "public")) return true;
        }
        return false;
    }
};

fn field(raw: ?[*:0]const u8) []const u8 {
    return if (raw) |p| std.mem.trim(u8, std.mem.span(p), " \t") else "";
}

fn safe(value: []const u8) bool {
    if (value.len > 1024) return false;
    for (value) |b| if (b < 32 or b > 126) return false;
    return true;
}

fn decimal(value: []const u8) ?u64 {
    for (value) |b| if (!std.ascii.isDigit(b)) return null;
    return std.fmt.parseInt(u64, value, 10) catch null;
}

const Policy = struct {
    until: u64,
    disk: bool,
    etag: []const u8,
    modified: []const u8,

    fn parse(headers: Headers, sent: u64, received: u64) ?Policy {
        const eq = std.ascii.eqlIgnoreCase;
        const vary = field(headers.vary);
        if (vary.len != 0 and !eq(vary, "accept-encoding")) return null;
        var controls = std.mem.splitScalar(u8, field(headers.control), ',');
        var lifetime: ?u64 = null;
        var validate = false;
        while (controls.next()) |part| {
            const end = std.mem.indexOfScalar(u8, part, '=') orelse part.len;
            const name = std.mem.trim(u8, part[0..end], " \t");
            if (eq(name, "no-store") or eq(name, "private")) return null;
            if (eq(name, "no-cache")) validate = true;
            if (eq(name, "max-age")) {
                if (lifetime != null or end == part.len) return null;
                lifetime = decimal(std.mem.trim(u8, part[end + 1 ..], " \t\"")) orelse return null;
            }
        }
        const date = if (headers.date != null) dates.expirySeconds(field(headers.date)) catch return null else received;
        const age = if (headers.age != null) decimal(field(headers.age)) orelse return null else 0;
        const current_age = @max(received -| date, age +| (received -| sent));
        if (lifetime == null and headers.expires != null)
            lifetime = (dates.expirySeconds(field(headers.expires)) catch 0) -| date;
        const ttl = if (validate) 0 else (lifetime orelse 0) -| current_age;
        const tag = field(headers.etag);
        const modified = field(headers.modified);
        if (!safe(tag) or !safe(modified)) return null;
        if (ttl == 0 and tag.len == 0 and modified.len == 0) return null;
        return .{ .until = received +| ttl, .disk = headers.isPublic(), .etag = tag, .modified = modified };
    }
};

// Retained by outstanding conditional requests and pages that use a parsed
// stylesheet. Eviction cannot invalidate a live page's selectors.
pub const Entry = struct {
    arena: std.heap.ArenaAllocator,
    refs: usize = 1,
    id: Key,
    stored: u64,
    until: u64,
    mime: []const u8,
    bytes: []const u8,
    etag: [:0]const u8,
    modified: [:0]const u8,
    sheet: ?css.Sheet = null,

    fn create(a: Allocator, id: Key, stored: u64, policy: Policy, mime: []const u8, bytes: []const u8) !*Entry {
        const e = try a.create(Entry);
        errdefer a.destroy(e);
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const storage = arena.allocator();
        const tag = try storage.dupeSentinel(u8, policy.etag, 0);
        const modified = try storage.dupeSentinel(u8, policy.modified, 0);
        const content_type = try storage.dupe(u8, mime);
        const data = try storage.dupe(u8, bytes);
        e.* = .{ .arena = arena, .id = id, .stored = stored, .until = policy.until, .mime = content_type, .bytes = data, .etag = tag, .modified = modified };
        return e;
    }

    pub fn fresh(self: *const Entry, time: u64) bool {
        return time >= self.stored and time < self.until;
    }

    pub fn retain(self: *Entry) *Entry {
        self.refs += 1;
        return self;
    }

    pub fn release(self: *Entry) void {
        self.refs -= 1;
        if (self.refs > 0) return;
        const a = self.arena.child_allocator;
        self.arena.deinit();
        a.destroy(self);
    }

    // Layer order and background loading state belong to a document.
    pub fn stylesheet(self: *Entry, a: Allocator) !css.Sheet {
        if (self.sheet == null) self.sheet = try css.parse(self.arena.allocator(), self.bytes);
        var sheet = self.sheet.?;
        sheet.layers = try a.dupe(@TypeOf(sheet.layers[0]), sheet.layers);
        var declarations: ?[]css.Declarations = null;
        for (sheet.declarations, 0..) |decl, i| {
            if (decl.style.background_image) |image| {
                if (declarations == null) declarations = try a.dupe(css.Declarations, sheet.declarations);
                const copy = try a.create(css.BackgroundImage);
                copy.* = image.*;
                declarations.?[i].style.background_image = copy;
            }
        }
        if (declarations) |list| sheet.declarations = list;
        return sheet;
    }
};

pub const Cache = struct {
    items: std.ArrayList(*Entry) = .empty,
    dir: ?std.Io.Dir = null,

    pub fn open(self: *Cache, path: []const u8) void {
        if (self.dir != null or !std.fs.path.isAbsolute(path)) return;
        self.dir = std.Io.Dir.cwd().createDirPathOpen(io, path, .{}) catch null;
    }

    pub fn deinit(self: *Cache, a: Allocator) void {
        for (self.items.items) |item| item.release();
        self.items.deinit(a);
        if (self.dir) |dir| dir.close(io);
        self.* = .{};
    }

    fn index(self: *Cache, id: Key) ?usize {
        for (self.items.items, 0..) |item, i| if (std.mem.eql(u8, &item.id, &id)) return i;
        return null;
    }

    pub fn trim(self: *Cache) void {
        var size: usize = 0;
        for (self.items.items) |item| size += item.arena.queryCapacity();
        while (self.items.items.len > 512 or size > max_bytes) {
            const item = self.items.orderedRemove(0);
            size -= item.arena.queryCapacity();
            item.release();
        }
    }

    // The return value is borrowed until the next cache operation.
    pub fn lookup(self: *Cache, a: Allocator, id: Key) ?*Entry {
        if (self.index(id)) |i| {
            const entry = self.items.orderedRemove(i);
            self.items.appendAssumeCapacity(entry);
            return entry;
        }
        const dir = self.dir orelse return null;
        const entry = read(dir, a, id) catch return null;
        self.items.append(a, entry) catch {
            entry.release();
            return null;
        };
        self.trim();
        return entry;
    }

    pub fn discard(self: *Cache, id: Key) void {
        if (self.index(id)) |i| self.items.orderedRemove(i).release();
        if (self.dir) |dir| dir.deleteFile(io, &slot(id)) catch {};
    }

    pub fn store(self: *Cache, a: Allocator, id: Key, headers: Headers, sent: u64, received: u64, mime: []const u8, data: []const u8) ?*Entry {
        const policy = Policy.parse(headers, sent, received) orelse {
            self.discard(id);
            return null;
        };
        if (!safe(mime) or data.len == 0 or data.len > nav.max_image) {
            self.discard(id);
            return null;
        }
        const entry = Entry.create(a, id, received, policy, mime, data) catch return null;
        if (self.index(id)) |i| self.items.orderedRemove(i).release();
        self.items.append(a, entry) catch {
            entry.release();
            return null;
        };
        self.trim();
        if (self.dir) |dir| {
            if (policy.disk and data.len <= 1024 * 1024) {
                write(dir, a, entry) catch dir.deleteFile(io, &slot(id)) catch {};
            } else dir.deleteFile(io, &slot(id)) catch {};
        }
        return entry;
    }

    // Direct mapped slots bound disk use and require no shared index or
    // directory scan. A collision is a miss, never a different URL's bytes.
    fn slot(id: Key) [2]u8 {
        return std.fmt.bytesToHex(id[0..1], .lower);
    }

    fn write(dir: std.Io.Dir, a: Allocator, item: *Entry) !void {
        const name = slot(item.id);
        const meta = try std.fmt.allocPrint(a, "{d}\n{d}\n{s}\n{s}\n{s}\n", .{ item.stored, item.until, item.mime, item.etag, item.modified });
        defer a.free(meta);
        var digest = Hash.init(.{});
        digest.update(&item.id);
        digest.update(meta);
        digest.update(item.bytes);
        var file = try dir.createFileAtomic(io, &name, .{ .replace = true });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, &digest.finalResult());
        try file.file.writeStreamingAll(io, meta);
        try file.file.writeStreamingAll(io, item.bytes);
        try file.replace(io);
    }

    fn read(dir: std.Io.Dir, a: Allocator, id: Key) !*Entry {
        const raw = try dir.readFileAlloc(io, &slot(id), a, .limited(max_record));
        defer a.free(raw);
        if (raw.len <= 32) return error.Invalid;
        var digest = Hash.init(.{});
        digest.update(&id);
        digest.update(raw[32..]);
        if (!std.mem.eql(u8, raw[0..32], &digest.finalResult())) return error.Invalid;
        var parts = std.mem.splitScalar(u8, raw[32..], '\n');
        const stored = decimal(parts.next() orelse return error.Invalid) orelse return error.Invalid;
        const until = decimal(parts.next() orelse return error.Invalid) orelse return error.Invalid;
        const mime = parts.next() orelse return error.Invalid;
        const tag = parts.next() orelse return error.Invalid;
        const modified = parts.next() orelse return error.Invalid;
        if (!safe(mime) or !safe(tag) or !safe(modified) or parts.rest().len == 0) return error.Invalid;
        return Entry.create(a, id, stored, .{ .until = until, .etag = tag, .modified = modified, .disk = true }, mime, parts.rest());
    }
};

test "anonymous freshness accounts for age, validators and origin partition" {
    const a = std.testing.allocator;
    var cache: Cache = .{};
    defer cache.deinit(a);
    const id = key("https://one.test/a", "https://cdn.test/article.css#x", "css");
    const item = cache.store(a, id, .{ .control = "max-age=120", .age = "20", .etag = "\"tag\"" }, 98, 100, "text/css", "main{color:red}").?;
    try std.testing.expect(item.fresh(197));
    try std.testing.expect(!item.fresh(198));
    try std.testing.expect(cache.lookup(a, key("https://one.test/b", "https://cdn.test/article.css", "css")) == item);
    try std.testing.expect(cache.lookup(a, key("https://two.test/a", "https://cdn.test/article.css", "css")) == null);
    try std.testing.expect(cache.store(a, id, .{ .control = "no-cache", .modified = "Wed, 21 Oct 2015 07:28:00 GMT" }, 0, 10, "text/css", "a{}").?.fresh(10) == false);
    for ([_]Headers{ .{ .control = "no-store, max-age=300" }, .{ .control = "private", .etag = "abc" }, .{ .control = "max-age=10", .vary = "Cookie" }, .{ .etag = "bad\r\nheader" }, .{ .control = "max-age=1, max-age=3" } }) |bad| {
        try std.testing.expect(cache.store(a, id, bad, 10, 10, "text/css", "a{}") == null);
        try std.testing.expect(cache.lookup(a, id) == null);
    }
}

test "disk cache checks the partitioned key and isolates parsed stylesheet state" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = std.testing.allocator;
    var cache: Cache = .{ .dir = tmp.dir };
    defer {
        cache.dir = null;
        cache.deinit(a);
    }
    const id = key("https://one.test/", "https://one.test/a", "css");
    const item = cache.store(a, id, .{ .control = "public, max-age=600", .etag = "W/\"a\"" }, 10, 10, "text/css", "@layer x{.one{background-image:url(/img.svg)}}").?;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const first = try item.stylesheet(arena.allocator());
    const second = try item.stylesheet(arena.allocator());
    first.layers[0].order = 88;
    first.declarations[0].style.background_image.?.requested = true;
    try std.testing.expect(second.layers[0].order != 88);
    try std.testing.expect(!second.declarations[0].style.background_image.?.requested);
    cache.items.pop().?.release();
    var other = id;
    other[30] ^= 1;
    try std.testing.expect(cache.lookup(a, other) == null);
    const found = cache.lookup(a, id) orelse return error.DiskMiss;
    try std.testing.expect(found.fresh(50));
    try std.testing.expectEqualStrings("W/\"a\"", found.etag);
    cache.discard(id);
    try std.testing.expect(cache.lookup(a, id) == null);
}
