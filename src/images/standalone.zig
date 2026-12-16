const std = @import("std");
const Allocator = std.mem.Allocator;
const eql = std.ascii.eqlIgnoreCase;
const tokens = @import("../html/tokens.zig");
const trim = tokens.trim;
const htmlSpace = tokens.htmlSpace;
const Attributes = tokens.Attributes;
const tagEnd = tokens.tagEnd;
const svg = @import("svg.zig");
const css = @import("../css/style.zig");

// Parse an inert subset of standalone SVG images. No DOM, nested resource
// loads, scripts, XML entities or stylesheet evaluation are involved.
pub fn parse(allocator: Allocator, data: []const u8) !?*const svg.Image {
    var source = trim(data);
    if (std.mem.startsWith(u8, source, "<?xml")) {
        const end = std.mem.indexOf(u8, source, "?>") orelse return null;
        source = trim(source[end + 2 ..]);
    }
    if (!std.mem.startsWith(u8, source, "<svg") or source.len <= 4 or !htmlSpace(source[4])) return null;
    const end = tagEnd(source, 4) orelse return null;
    var attrs = Attributes{ .input = source[4..end] };
    var view: ?svg.ViewBox = null;
    var width: ?f32 = null;
    var height: ?f32 = null;
    var fill: u32 = 0xff000000;
    while (attrs.next()) |attr| {
        if (eql(attr.name, "viewBox")) view = svg.ViewBox.parse(attr.value) catch return null;
        if (eql(attr.name, "width")) width = std.fmt.parseFloat(f32, attr.value) catch null;
        if (eql(attr.name, "height")) height = std.fmt.parseFloat(f32, attr.value) catch null;
        if (eql(attr.name, "fill")) fill = css.paint(attr.value) orelse return null;
    }
    const box = view orelse return null;
    const w = width orelse @as(f32, @floatCast(box.size[0]));
    const h = height orelse @as(f32, @floatCast(box.size[1]));
    if (!(w > 0 and w <= 10000 and h > 0 and h <= 10000)) return null;
    source = trim(source[end + 1 ..]);
    var shapes: std.ArrayList(svg.Image.Shape) = .empty;
    while (std.mem.startsWith(u8, source, "<path")) {
        if (source.len <= 5 or !htmlSpace(source[5])) return null;
        const close = tagEnd(source, 5) orelse return null;
        var path_attrs = Attributes{ .input = source[5..close] };
        var path: ?[]const u8 = null;
        var color = fill;
        while (path_attrs.next()) |attr| {
            if (eql(attr.name, "d")) path = attr.value;
            if (eql(attr.name, "fill")) color = css.paint(attr.value) orelse return null;
            if (eql(attr.name, "transform")) return null;
        }
        const empty = source[close - 1] == '/';
        source = trim(source[close + 1 ..]);
        if (!empty) {
            if (!std.mem.startsWith(u8, source, "</path>")) return null;
            source = trim(source[7..]);
        }
        if (color >> 24 != 0) try shapes.append(allocator, .{ .data = try allocator.dupe(u8, path orelse return null), .fill = color });
    }
    if (!std.mem.eql(u8, source, "</svg>") or shapes.items.len == 0) return null;
    const image = try allocator.create(svg.Image);
    image.* = .{ .width = w, .height = h, .view = box, .shapes = try shapes.toOwnedSlice(allocator) };
    return image;
}

test "standalone vector images only accept inert filled paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const input = "<svg viewBox='0 0 16 12'><path fill='#123' d='M0 0L8 8L16 0Z'/></svg>";
    const vector = (try parse(a, input)).?;
    try std.testing.expectEqual(@as(f32, 16), vector.width);
    try std.testing.expectEqual(@as(f32, 12), vector.height);
    try std.testing.expectEqual(@as(u32, 0xff112233), vector.shapes[0].fill);
    try std.testing.expect(try parse(a, "<svg viewBox='0 0 1 1'><script>run()</script></svg>") == null);
    try std.testing.expect(try parse(a, "<svg viewBox='0 0 1 1'><image href='remote.png'/></svg>") == null);
}
