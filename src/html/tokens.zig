//! Tokens borrow slices from the input. The tree builder decides when a
//! tag's contents should be read as raw text instead of nested markup.
const std = @import("std");
const Allocator = std.mem.Allocator;
const eql = std.ascii.eqlIgnoreCase;

pub const StartTag = struct { name: []const u8, attributes: []const u8 };
pub const Token = union(enum) { text: []const u8, start: StartTag, end: []const u8 };

pub const Reader = struct {
    remaining: []const u8,

    fn take(self: *Reader, length: usize) []const u8 {
        const value = self.remaining[0..length];
        self.remaining = self.remaining[length..];
        return value;
    }

    pub fn next(self: *Reader) ?Token {
        while (self.remaining.len != 0) {
            const source = self.remaining;
            if (source[0] != '<') {
                const length = std.mem.indexOfScalar(u8, source, '<') orelse source.len;
                return .{ .text = self.take(length) };
            }
            if (std.mem.startsWith(u8, source, "<!--")) {
                _ = self.take(if (std.mem.indexOf(u8, source[4..], "-->")) |end| end + 7 else source.len);
                continue;
            }
            if (source.len > 1 and (source[1] == '!' or source[1] == '?')) {
                _ = self.take(if (std.mem.indexOfScalar(u8, source, '>')) |end| end + 1 else source.len);
                continue;
            }
            const closing = std.mem.startsWith(u8, source, "</");
            const start: usize = if (closing) 2 else 1;
            if (source.len <= start or !std.ascii.isAlphabetic(source[start]))
                return .{ .text = self.take(1) };
            var name_end = start;
            while (name_end < source.len and nameChar(source[name_end])) name_end += 1;
            const end = tagEnd(source, name_end) orelse return .{ .text = self.take(source.len) };
            const name = source[start..name_end];
            _ = self.take(end + 1);
            if (closing) return .{ .end = name };
            return .{ .start = .{ .name = name, .attributes = source[name_end..end] } };
        }
        return null;
    }

    pub fn skipInitialNewline(self: *Reader) void {
        if (std.mem.startsWith(u8, self.remaining, "\r")) _ = self.take(1);
        if (std.mem.startsWith(u8, self.remaining, "\n")) _ = self.take(1);
    }

    pub fn rawText(self: *Reader, name: []const u8) []const u8 {
        const source = self.remaining;
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, source, i, '<')) |offset| {
            i = offset + 1;
            const limit = offset + 2 + name.len;
            if (limit >= source.len or source[offset + 1] != '/' or
                !eql(source[offset + 2 .. limit], name)) continue;
            if (source[limit] != '>' and !std.ascii.isWhitespace(source[limit])) continue;
            if (tagEnd(source, limit)) |end| {
                _ = self.take(end + 1);
                return source[0..offset];
            }
        }
        return self.take(source.len);
    }
};

pub fn trim(value: []const u8) []const u8 {
    return std.mem.trim(u8, value, " \t\r\n\x0c");
}

pub fn htmlSpace(byte: u8) bool {
    return std.mem.indexOfScalar(u8, " \t\n\r\x0c", byte) != null;
}

fn nameChar(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == ':' or byte == '_';
}

pub fn tagEnd(source: []const u8, start: usize) ?usize {
    var quote: u8 = 0;
    for (source[start..], start..) |byte, index| {
        if (quote != 0) {
            if (byte == quote) quote = 0;
        } else switch (byte) {
            '\'', '"' => quote = byte,
            '>' => return index,
            else => {},
        }
    }
    return null;
}

pub const Attributes = struct {
    input: []const u8,
    malformed: bool = false,

    pub fn next(self: *Attributes) ?struct { name: []const u8, value: []const u8 } {
        while (self.input.len != 0 and (std.ascii.isWhitespace(self.input[0]) or self.input[0] == '/' or self.input[0] == '=')) {
            if (!htmlSpace(self.input[0])) self.malformed = true;
            self.input = self.input[1..];
        }
        if (self.input.len == 0) return null;
        var end: usize = 0;
        while (end < self.input.len and !std.ascii.isWhitespace(self.input[end]) and
            self.input[end] != '=' and self.input[end] != '/') : (end += 1)
        {}
        const name = self.input[0..end];
        if (std.mem.indexOfAny(u8, name, "\x00<\"'") != null or
            (end < self.input.len and self.input[end] == '\x0b'))
            self.malformed = true;
        self.input = trim(self.input[end..]);
        if (self.input.len == 0 or self.input[0] != '=') return .{ .name = name, .value = "" };
        self.input = trim(self.input[1..]);
        if (self.input.len == 0) return .{ .name = name, .value = "" };
        const quote = self.input[0];
        const value = if (quote == '\'' or quote == '"') quoted: {
            self.input = self.input[1..];
            end = std.mem.indexOfScalar(u8, self.input, quote) orelse self.input.len;
            if (end == self.input.len or (end + 1 < self.input.len and !htmlSpace(self.input[end + 1])))
                self.malformed = true;
            break :quoted self.input[0..end];
        } else unquoted: {
            end = 0;
            while (end < self.input.len and !std.ascii.isWhitespace(self.input[end])) : (end += 1) {}
            if (std.mem.indexOfAny(u8, self.input[0..end], "\x00\"'<=`") != null or
                (end < self.input.len and self.input[end] == '\x0b'))
                self.malformed = true;
            break :unquoted self.input[0..end];
        };
        if (end < self.input.len and (quote == '\'' or quote == '"')) end += 1;
        self.input = self.input[end..];
        return .{ .name = name, .value = value };
    }
};

fn entityCode(entity: []const u8) ?u21 {
    if (std.ascii.startsWithIgnoreCase(entity, "#x")) return std.fmt.parseInt(u21, entity[2..], 16) catch null;
    if (std.mem.startsWith(u8, entity, "#")) return std.fmt.parseInt(u21, entity[1..], 10) catch null;
    const named = std.StaticStringMap(u21).initComptime(.{
        .{ "amp", '&' },      .{ "lt", '<' },       .{ "gt", '>' },       .{ "quot", '"' },      .{ "apos", '\'' },
        .{ "nbsp", 160 },     .{ "copy", 169 },     .{ "mdash", 0x2014 }, .{ "ndash", 0x2013 },  .{ "lsquo", 0x2018 },
        .{ "rsquo", 0x2019 }, .{ "ldquo", 0x201c }, .{ "rdquo", 0x201d }, .{ "hellip", 0x2026 },
    });
    return named.get(entity);
}

pub fn decode(allocator: Allocator, input: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, input, '&') == null) return allocator.dupe(u8, input);
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    var start: usize = 0;
    var cursor: usize = 0;
    while (std.mem.indexOfScalarPos(u8, input, cursor, '&')) |amp| {
        cursor = amp + 1;
        const tail = input[cursor..@min(input.len, amp + 20)];
        const end = std.mem.indexOfScalar(u8, tail, ';') orelse continue;
        const code = entityCode(tail[0..end]) orelse continue;
        var encoded: [4]u8 = undefined;
        const length = std.unicode.utf8Encode(if (code == 0) 0xfffd else code, &encoded) catch continue;
        try output.appendSlice(allocator, input[start..amp]);
        try output.appendSlice(allocator, encoded[0..length]);
        cursor += end + 1;
        start = cursor;
    }
    try output.appendSlice(allocator, input[start..]);
    return output.toOwnedSlice(allocator);
}

test "raw text ends at a matching name even after quoted markup and comments" {
    var reader = Reader{ .remaining = "<!--skip--><Script title='a > b'>a < b</scripted></SCRIPT ><i>" };
    const tag = reader.next().?.start;
    try std.testing.expectEqualStrings("Script", tag.name);
    try std.testing.expectEqualStrings(" title='a > b'", tag.attributes);
    try std.testing.expectEqualStrings("a < b</scripted>", reader.rawText(tag.name));
    try std.testing.expectEqualStrings("i", reader.next().?.start.name);
    try std.testing.expect(reader.next() == null);
}

test "malformed and unknown character references survive adjacent valid references" {
    const value = try decode(std.testing.allocator, "a&&amp;&not-known;&#x732b;&#0; b&");
    defer std.testing.allocator.free(value);
    try std.testing.expectEqualStrings("a&&&not-known;猫� b&", value);
}
