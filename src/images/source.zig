const std = @import("std");
const nav = @import("../net/navigation.zig");

pub fn validImage(mime: []const u8, bytes: []const u8) bool {
    return (nav.mimeIs(mime, "image/png") and std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) or
        (nav.mimeIs(mime, "image/jpeg") and std.mem.startsWith(u8, bytes, "\xff\xd8\xff")) or
        (nav.mimeIs(mime, "image/webp") and bytes.len >= 16 and std.mem.eql(u8, bytes[0..4], "RIFF") and
            std.mem.eql(u8, bytes[8..12], "WEBP") and (std.mem.eql(u8, bytes[12..16], "VP8 ") or
            std.mem.eql(u8, bytes[12..16], "VP8L") or std.mem.eql(u8, bytes[12..16], "VP8X")));
}

/// Decodes the raster formats supported by the native image backends.
pub fn inlineImage(allocator: std.mem.Allocator, url: []const u8) ![]u8 {
    const comma = std.mem.indexOfScalar(u8, url, ',') orelse return error.InvalidDataUrl;
    const mime = if (std.ascii.eqlIgnoreCase(url[0..comma], "data:image/png;base64"))
        "image/png"
    else if (std.ascii.eqlIgnoreCase(url[0..comma], "data:image/jpeg;base64"))
        "image/jpeg"
    else if (std.ascii.eqlIgnoreCase(url[0..comma], "data:image/webp;base64"))
        "image/webp"
    else
        return error.UnsupportedMime;
    const encoded = url[comma + 1 ..];
    if (encoded.len == 0 or encoded.len > std.base64.standard.Encoder.calcSize(nav.max_image)) return error.InvalidDataUrl;
    const decoder = if (std.mem.indexOfScalar(u8, encoded, '=') != null)
        std.base64.standard.decoderWithIgnore(" \t\x0c\r\n")
    else
        std.base64.standard_no_pad.decoderWithIgnore(" \t\x0c\r\n");
    const capacity = @min(nav.max_image, decoder.calcSizeUpperBound(encoded.len));
    const bytes = try allocator.alloc(u8, capacity);
    errdefer allocator.free(bytes);
    const length = try decoder.decode(bytes, encoded);
    if (!validImage(mime, bytes[0..length])) return error.InvalidImage;
    return allocator.realloc(bytes, length);
}

test "inline thumbnails check base64, representation and MIME" {
    const a = std.testing.allocator;
    const png = try inlineImage(a, "data:image/png;base64,iVBORw0K\nGgo");
    defer a.free(png);
    try std.testing.expectEqualStrings("\x89PNG\r\n\x1a\n", png);
    try std.testing.expectError(error.InvalidImage, inlineImage(a, "data:image/jpeg;base64,iVBORw0KGgo="));
    try std.testing.expectError(error.UnsupportedMime, inlineImage(a, "data:text/html;base64,AAAA"));
    try std.testing.expectError(error.InvalidCharacter, inlineImage(a, "data:image/png;base64,@@@@"));
}

// Choose the smallest adequate source, or the largest available below it.
// A comma can be part of a URL (including the comma in data URLs).
pub fn srcset(input: []const u8, width: f32) ?[]const u8 {
    var remaining = input;
    var best: ?[]const u8 = null;
    var best_density: f32 = 0;
    const space = " \t\r\n\x0c";
    while (true) {
        remaining = std.mem.trimStart(u8, remaining, space ++ ",");
        if (remaining.len == 0) break;
        const end = std.mem.indexOfAny(u8, remaining, space) orelse remaining.len;
        const candidate = std.mem.trimEnd(u8, remaining[0..end], ",");
        remaining = remaining[end..];
        var density: f32 = 1;
        if (candidate.len == end) {
            const sep = std.mem.indexOfScalar(u8, remaining, ',') orelse remaining.len;
            const descriptor = std.mem.trim(u8, remaining[0..sep], space);
            remaining = remaining[sep..];
            if (descriptor.len != 0) {
                const number = descriptor[0 .. descriptor.len - 1];
                density = switch (descriptor[descriptor.len - 1]) {
                    'w' => @as(f32, @floatFromInt(std.fmt.parseInt(u32, number, 10) catch continue)) / @max(1, width),
                    'x' => std.fmt.parseFloat(f32, number) catch continue,
                    else => continue,
                };
            }
        }
        if (!std.math.isFinite(density) or density <= 0 or candidate.len == 0) continue;
        if (if (best_density < 1) density > best_density else density >= 1 and density < best_density) {
            best = candidate;
            best_density = density;
        }
    }
    return best;
}

test "responsive sources handle widths, densities and commas in data URLs" {
    try std.testing.expectEqualStrings("b", srcset("a 120w, c 640w, b 240w", 200).?);
    try std.testing.expectEqualStrings("c", srcset("a 120w, c 640w, b 240w", 900).?);
    try std.testing.expectEqualStrings("a", srcset("x 2x, a 1x", 210).?);
    try std.testing.expectEqualStrings("data:image/png;base64,AB==", srcset("data:image/png;base64,AB==, x 2x", 100).?);
    try std.testing.expect(srcset("a -2x, b 0w, c 2q, d NaNx", 100) == null);
    try std.testing.expect(validImage("image/webp", "RIFF....WEBPVP8L"));
    try std.testing.expect(!validImage("image/webp", "RIFF....WAVEfmt "));
    try std.testing.expect(!validImage("image/png", "RIFF....WEBPVP8L"));
}
