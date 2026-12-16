const std = @import("std");
const Allocator = std.mem.Allocator;
const nav = @import("../net/navigation.zig");

const Encoding = enum { utf8, western, utf16le, utf16be };
const spaces = " \t\r\n\x0c";

fn charset(input: []const u8) ?Encoding {
    var offset: usize = 0;
    while (std.ascii.findIgnoreCasePos(input, offset, "charset")) |i| {
        offset = i + "charset".len;
        if (i > 0 and std.mem.indexOfScalar(u8, spaces ++ ";", input[i - 1]) == null) continue;
        var rest = std.mem.trimStart(u8, input[offset..], spaces);
        if (rest.len == 0 or rest[0] != '=') continue;
        rest = std.mem.trimStart(u8, rest[1..], spaces);
        if (rest.len != 0 and (rest[0] == '"' or rest[0] == '\'')) rest = rest[1..];
        const label = rest[0 .. std.mem.indexOfAny(u8, rest, spaces ++ "'\";/>") orelse rest.len];
        const eq = std.ascii.eqlIgnoreCase;
        if (eq(label, "utf-8") or eq(label, "utf8")) return .utf8;
        if (eq(label, "utf-16le") or eq(label, "utf-16")) return .utf16le;
        if (eq(label, "utf-16be")) return .utf16be;
        for ([_][]const u8{ "iso-8859-1", "iso8859-1", "latin1", "windows-1252", "cp1252", "us-ascii" }) |alias| {
            if (eq(label, alias)) return .western;
        }
    }
    return null;
}

fn metaCharset(input: []const u8) ?Encoding {
    var rest = input[0..@min(input.len, 1024)];
    while (std.mem.indexOfScalar(u8, rest, '<')) |i| {
        rest = rest[i..];
        if (std.mem.startsWith(u8, rest, "<!--")) {
            const end = std.mem.indexOf(u8, rest, "-->") orelse return null;
            rest = rest[end + 3 ..];
            continue;
        }
        const end = std.mem.indexOfScalar(u8, rest, '>') orelse return null;
        const tag = rest[0..end];
        rest = rest[end + 1 ..];
        if (tag.len <= 5 or !std.ascii.startsWithIgnoreCase(tag, "<meta") or !std.ascii.isWhitespace(tag[5])) continue;
        if (charset(tag[5..])) |encoding| return switch (encoding) {
            .utf16le, .utf16be => .utf8,
            else => encoding,
        };
    }
    return null;
}

const western_controls = [_]u21{
    0x20ac, 0x81,   0x201a, 0x0192, 0x201e, 0x2026, 0x2020, 0x2021,
    0x02c6, 0x2030, 0x0160, 0x2039, 0x0152, 0x8d,   0x017d, 0x8f,
    0x90,   0x2018, 0x2019, 0x201c, 0x201d, 0x2022, 0x2013, 0x2014,
    0x02dc, 0x2122, 0x0161, 0x203a, 0x0153, 0x9d,   0x017e, 0x0178,
};

fn append(out: *std.ArrayList(u8), allocator: Allocator, cp: u21) !void {
    var buffer: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buffer) catch unreachable;
    try out.appendSlice(allocator, buffer[0..n]);
}

// Keep the parser's UTF-8 invariant, even when an individual sequence is bad.
pub fn decode(allocator: Allocator, content_type: []const u8, bytes: []const u8) ![]u8 {
    var source = bytes;
    const encoding: Encoding = if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bom: {
        source = bytes[3..];
        break :bom .utf8;
    } else if (std.mem.startsWith(u8, bytes, "\xff\xfe") or std.mem.startsWith(u8, bytes, "\xfe\xff")) bom: {
        source = bytes[2..];
        break :bom if (bytes[0] == 0xff) .utf16le else .utf16be;
    } else charset(content_type) orelse (if (nav.mimeIs(content_type, "text/html")) metaCharset(bytes) else null) orelse
        if (std.unicode.utf8ValidateSlice(bytes)) Encoding.utf8 else Encoding.western;
    if (encoding == .utf8 and std.unicode.utf8ValidateSlice(source)) return allocator.dupe(u8, source);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, source.len);
    switch (encoding) {
        .western => for (source) |byte| {
            try append(&out, allocator, if (byte >= 0x80 and byte < 0xa0) western_controls[byte - 0x80] else byte);
        },
        .utf8 => while (source.len != 0) {
            const n = std.unicode.utf8ByteSequenceLength(source[0]) catch 0;
            if (n > 0 and source.len >= n and std.unicode.utf8ValidateSlice(source[0..n])) {
                try out.appendSlice(allocator, source[0..n]);
                source = source[n..];
            } else {
                try append(&out, allocator, 0xfffd);
                source = source[1..];
            }
        },
        .utf16le, .utf16be => {
            const order: std.builtin.Endian = if (encoding == .utf16le) .little else .big;
            while (source.len >= 2) {
                const first = std.mem.readInt(u16, source[0..2], order);
                source = source[2..];
                if (first >= 0xd800 and first <= 0xdbff and source.len >= 2) {
                    const second = std.mem.readInt(u16, source[0..2], order);
                    if (second >= 0xdc00 and second <= 0xdfff) {
                        try append(&out, allocator, 0x10000 + (@as(u21, first - 0xd800) << 10) + (second - 0xdc00));
                        source = source[2..];
                        continue;
                    }
                }
                try append(&out, allocator, if (first >= 0xd800 and first <= 0xdfff) 0xfffd else first);
            }
            if (source.len > 0) try append(&out, allocator, 0xfffd);
        },
    }
    return out.toOwnedSlice(allocator);
}

test "HTML decoding honors BOM, response charset, meta and unlabelled Western HTML" {
    const a = std.testing.allocator;
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "text/html; CHARSET = \"ISO-8859-1\"", "<meta charset=utf-8>Cat\x92s caf\xe9", "<meta charset=utf-8>Cat’s café" },
        .{ "text/html", "<META charset='windows-1252'>\x80", "<META charset='windows-1252'>€" },
        .{ "text/html", "cats \x96 dogs", "cats – dogs" },
        .{ "text/html", "猫", "猫" },
        .{ "text/plain", "<meta charset=latin1>猫", "<meta charset=latin1>猫" },
        .{ "text/html; charset=utf-8", "🐈\xff<img>", "🐈�<img>" },
        .{ "text/html; charset=latin1", "\xef\xbb\xbf猫", "猫" },
        .{ "text/html", "\xff\xfe\x3d\xd8\x08\xdc", "🐈" },
        .{ "text/html", "\xfe\xff\x00A", "A" },
    };
    for (cases) |item| {
        const result = try decode(a, item[0], item[1]);
        defer a.free(result);
        try std.testing.expectEqualStrings(item[2], result);
    }
}
