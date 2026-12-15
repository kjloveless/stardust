const std = @import("std");
const eql = std.ascii.eqlIgnoreCase;
const whitespace = " \t\r\n\x0c";

// The native painters consume unpremultiplied sRGB in AARRGGBB order.
pub fn parse(value: []const u8) ?u32 {
    if (value.len == 0) return null;
    if (value[0] == '#') {
        if (value.len > 9) return null;
        for (value[1..]) |c| if (!std.ascii.isHex(c)) return null;
        const rgb = std.fmt.parseInt(u32, value[1..], 16) catch return null;
        return switch (value.len) {
            4 => (((rgb & 0xf00) * 17) << 8) | (((rgb & 0x0f0) * 17) << 4) | ((rgb & 0xf) * 17) | 0xff000000,
            5 => (((rgb & 15) * 17) << 24) | (((rgb & 0xf000) * 17) << 4) | ((rgb & 0xf00) * 17) | (((rgb & 0xf0) * 17) >> 4),
            7 => rgb | 0xff000000,
            9 => (rgb >> 8) | (rgb << 24),
            else => null,
        };
    }
    if (value[value.len - 1] == ')') {
        const open = std.mem.indexOfScalar(u8, value, '(') orelse return null;
        return functional(value[0..open], value[open + 1 .. value.len - 1]);
    }
    var lowercase: [20]u8 = undefined;
    if (value.len > lowercase.len) return null;
    return named.get(std.ascii.lowerString(&lowercase, value));
}

fn number(value: []const u8) ?f64 {
    const v = std.fmt.parseFloat(f64, value) catch return null;
    return if (std.math.isFinite(v)) v else null;
}

fn channel(value: []const u8, scale: f64) ?f64 {
    if (std.mem.endsWith(u8, value, "%"))
        return (number(value[0 .. value.len - 1]) orelse return null) / 100;
    return (number(value) orelse return null) / scale;
}

fn degrees(value: []const u8) ?f64 {
    inline for (.{ "grad", "deg", "rad", "turn", "" }, .{ 400.0, 360.0, 2 * std.math.pi, 1.0, 360.0 }) |suffix, turn| {
        if (std.ascii.endsWithIgnoreCase(value, suffix)) {
            const n = number(value[0 .. value.len - suffix.len]) orelse return null;
            return @mod(n, turn) / turn * 360;
        }
    }
    return null;
}

fn byte(value: f64) u32 {
    return @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
}

fn functional(name: []const u8, body: []const u8) ?u32 {
    const rgb = eql(name, "rgb") or eql(name, "rgba");
    const hsl = eql(name, "hsl") or eql(name, "hsla");
    const polar = eql(name, "oklch");
    if (!rgb and !hsl and !polar and !eql(name, "oklab")) return null;
    var parts: [3][]const u8 = undefined;
    var alpha: f64 = 1;
    if (std.mem.indexOfScalar(u8, body, ',') != null) {
        if (!rgb and !hsl) return null;
        var list = std.mem.splitScalar(u8, body, ',');
        for (&parts) |*part| part.* = std.mem.trim(u8, list.next() orelse return null, whitespace);
        if (list.next()) |a| alpha = channel(std.mem.trim(u8, a, whitespace), 1) orelse return null;
        if (list.next() != null) return null;
    } else {
        const split = std.mem.indexOfScalar(u8, body, '/') orelse body.len;
        var list = std.mem.tokenizeAny(u8, body[0..split], whitespace);
        for (&parts) |*part| part.* = list.next() orelse return null;
        if (list.next() != null) return null;
        if (split < body.len) alpha = channel(std.mem.trim(u8, body[split + 1 ..], whitespace), 1) orelse return null;
    }
    var channels: [3]f64 = undefined;
    if (rgb) {
        for (&channels, parts) |*c, part| c.* = channel(part, 255) orelse return null;
    } else if (hsl) {
        const hue = degrees(parts[0]) orelse return null;
        const sat = std.math.clamp(channel(parts[1], 100) orelse return null, 0, 1);
        const light = std.math.clamp(channel(parts[2], 100) orelse return null, 0, 1);
        const amplitude = sat * @min(light, 1 - light);
        inline for (&channels, .{ 0.0, 8.0, 4.0 }) |*c, phase| {
            const k = @mod(phase + hue / 30, 12);
            c.* = light - amplitude * std.math.clamp(@min(k - 3, 9 - k), -1, 1);
        }
    } else {
        const light = std.math.clamp(channel(parts[0], 1) orelse return null, 0, 1);
        const second = channel(parts[1], 0.4) orelse return null;
        if (polar) {
            const angle = (degrees(parts[2]) orelse return null) * (std.math.pi / 180.0);
            const chroma = @max(0, second) * 0.4;
            channels = fromOklab(light, chroma * @cos(angle), chroma * @sin(angle));
        } else {
            const third = channel(parts[2], 0.4) orelse return null;
            channels = fromOklab(light, second * 0.4, third * 0.4);
        }
    }
    for (channels) |c| if (!std.math.isFinite(c)) return null;
    return (byte(alpha) << 24) | (byte(channels[0]) << 16) | (byte(channels[1]) << 8) | byte(channels[2]);
}

// CSS Color 4 conversion to linear sRGB, then encode for the display.
// Out-of-gamut colors are clipped to the sRGB channel range.
fn fromOklab(light: f64, a: f64, b: f64) [3]f64 {
    const l = cube(light + 0.3963377774 * a + 0.2158037573 * b);
    const m = cube(light - 0.1055613458 * a - 0.0638541728 * b);
    const s = cube(light - 0.0894841775 * a - 1.2914855480 * b);
    return .{
        encode(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s),
        encode(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s),
        encode(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s),
    };
}

fn cube(x: f64) f64 {
    return x * x * x;
}

fn encode(x: f64) f64 {
    return if (x <= 0.0031308) 12.92 * x else 1.055 * std.math.pow(f64, x, 1.0 / 2.4) - 0.055;
}

// https://www.w3.org/TR/css-color-4/#named-colors
const named = std.StaticStringMap(u32).initComptime(.{
    .{ "transparent", 0x00000000 },
    .{ "aliceblue", 0xfff0f8ff },
    .{ "antiquewhite", 0xfffaebd7 },
    .{ "aqua", 0xff00ffff },
    .{ "aquamarine", 0xff7fffd4 },
    .{ "azure", 0xfff0ffff },
    .{ "beige", 0xfff5f5dc },
    .{ "bisque", 0xffffe4c4 },
    .{ "black", 0xff000000 },
    .{ "blanchedalmond", 0xffffebcd },
    .{ "blue", 0xff0000ff },
    .{ "blueviolet", 0xff8a2be2 },
    .{ "brown", 0xffa52a2a },
    .{ "burlywood", 0xffdeb887 },
    .{ "cadetblue", 0xff5f9ea0 },
    .{ "chartreuse", 0xff7fff00 },
    .{ "chocolate", 0xffd2691e },
    .{ "coral", 0xffff7f50 },
    .{ "cornflowerblue", 0xff6495ed },
    .{ "cornsilk", 0xfffff8dc },
    .{ "crimson", 0xffdc143c },
    .{ "cyan", 0xff00ffff },
    .{ "darkblue", 0xff00008b },
    .{ "darkcyan", 0xff008b8b },
    .{ "darkgoldenrod", 0xffb8860b },
    .{ "darkgray", 0xffa9a9a9 },
    .{ "darkgreen", 0xff006400 },
    .{ "darkgrey", 0xffa9a9a9 },
    .{ "darkkhaki", 0xffbdb76b },
    .{ "darkmagenta", 0xff8b008b },
    .{ "darkolivegreen", 0xff556b2f },
    .{ "darkorange", 0xffff8c00 },
    .{ "darkorchid", 0xff9932cc },
    .{ "darkred", 0xff8b0000 },
    .{ "darksalmon", 0xffe9967a },
    .{ "darkseagreen", 0xff8fbc8f },
    .{ "darkslateblue", 0xff483d8b },
    .{ "darkslategray", 0xff2f4f4f },
    .{ "darkslategrey", 0xff2f4f4f },
    .{ "darkturquoise", 0xff00ced1 },
    .{ "darkviolet", 0xff9400d3 },
    .{ "deeppink", 0xffff1493 },
    .{ "deepskyblue", 0xff00bfff },
    .{ "dimgray", 0xff696969 },
    .{ "dimgrey", 0xff696969 },
    .{ "dodgerblue", 0xff1e90ff },
    .{ "firebrick", 0xffb22222 },
    .{ "floralwhite", 0xfffffaf0 },
    .{ "forestgreen", 0xff228b22 },
    .{ "fuchsia", 0xffff00ff },
    .{ "gainsboro", 0xffdcdcdc },
    .{ "ghostwhite", 0xfff8f8ff },
    .{ "gold", 0xffffd700 },
    .{ "goldenrod", 0xffdaa520 },
    .{ "gray", 0xff808080 },
    .{ "green", 0xff008000 },
    .{ "greenyellow", 0xffadff2f },
    .{ "grey", 0xff808080 },
    .{ "honeydew", 0xfff0fff0 },
    .{ "hotpink", 0xffff69b4 },
    .{ "indianred", 0xffcd5c5c },
    .{ "indigo", 0xff4b0082 },
    .{ "ivory", 0xfffffff0 },
    .{ "khaki", 0xfff0e68c },
    .{ "lavender", 0xffe6e6fa },
    .{ "lavenderblush", 0xfffff0f5 },
    .{ "lawngreen", 0xff7cfc00 },
    .{ "lemonchiffon", 0xfffffacd },
    .{ "lightblue", 0xffadd8e6 },
    .{ "lightcoral", 0xfff08080 },
    .{ "lightcyan", 0xffe0ffff },
    .{ "lightgoldenrodyellow", 0xfffafad2 },
    .{ "lightgray", 0xffd3d3d3 },
    .{ "lightgreen", 0xff90ee90 },
    .{ "lightgrey", 0xffd3d3d3 },
    .{ "lightpink", 0xffffb6c1 },
    .{ "lightsalmon", 0xffffa07a },
    .{ "lightseagreen", 0xff20b2aa },
    .{ "lightskyblue", 0xff87cefa },
    .{ "lightslategray", 0xff778899 },
    .{ "lightslategrey", 0xff778899 },
    .{ "lightsteelblue", 0xffb0c4de },
    .{ "lightyellow", 0xffffffe0 },
    .{ "lime", 0xff00ff00 },
    .{ "limegreen", 0xff32cd32 },
    .{ "linen", 0xfffaf0e6 },
    .{ "magenta", 0xffff00ff },
    .{ "maroon", 0xff800000 },
    .{ "mediumaquamarine", 0xff66cdaa },
    .{ "mediumblue", 0xff0000cd },
    .{ "mediumorchid", 0xffba55d3 },
    .{ "mediumpurple", 0xff9370db },
    .{ "mediumseagreen", 0xff3cb371 },
    .{ "mediumslateblue", 0xff7b68ee },
    .{ "mediumspringgreen", 0xff00fa9a },
    .{ "mediumturquoise", 0xff48d1cc },
    .{ "mediumvioletred", 0xffc71585 },
    .{ "midnightblue", 0xff191970 },
    .{ "mintcream", 0xfff5fffa },
    .{ "mistyrose", 0xffffe4e1 },
    .{ "moccasin", 0xffffe4b5 },
    .{ "navajowhite", 0xffffdead },
    .{ "navy", 0xff000080 },
    .{ "oldlace", 0xfffdf5e6 },
    .{ "olive", 0xff808000 },
    .{ "olivedrab", 0xff6b8e23 },
    .{ "orange", 0xffffa500 },
    .{ "orangered", 0xffff4500 },
    .{ "orchid", 0xffda70d6 },
    .{ "palegoldenrod", 0xffeee8aa },
    .{ "palegreen", 0xff98fb98 },
    .{ "paleturquoise", 0xffafeeee },
    .{ "palevioletred", 0xffdb7093 },
    .{ "papayawhip", 0xffffefd5 },
    .{ "peachpuff", 0xffffdab9 },
    .{ "peru", 0xffcd853f },
    .{ "pink", 0xffffc0cb },
    .{ "plum", 0xffdda0dd },
    .{ "powderblue", 0xffb0e0e6 },
    .{ "purple", 0xff800080 },
    .{ "rebeccapurple", 0xff663399 },
    .{ "red", 0xffff0000 },
    .{ "rosybrown", 0xffbc8f8f },
    .{ "royalblue", 0xff4169e1 },
    .{ "saddlebrown", 0xff8b4513 },
    .{ "salmon", 0xfffa8072 },
    .{ "sandybrown", 0xfff4a460 },
    .{ "seagreen", 0xff2e8b57 },
    .{ "seashell", 0xfffff5ee },
    .{ "sienna", 0xffa0522d },
    .{ "silver", 0xffc0c0c0 },
    .{ "skyblue", 0xff87ceeb },
    .{ "slateblue", 0xff6a5acd },
    .{ "slategray", 0xff708090 },
    .{ "slategrey", 0xff708090 },
    .{ "snow", 0xfffffafa },
    .{ "springgreen", 0xff00ff7f },
    .{ "steelblue", 0xff4682b4 },
    .{ "tan", 0xffd2b48c },
    .{ "teal", 0xff008080 },
    .{ "thistle", 0xffd8bfd8 },
    .{ "tomato", 0xffff6347 },
    .{ "turquoise", 0xff40e0d0 },
    .{ "violet", 0xffee82ee },
    .{ "wheat", 0xfff5deb3 },
    .{ "white", 0xffffffff },
    .{ "whitesmoke", 0xfff5f5f5 },
    .{ "yellow", 0xffffff00 },
    .{ "yellowgreen", 0xff9acd32 },
});

test "CSS colors use sRGB bytes and alpha independent of notation" {
    try std.testing.expectEqual(@as(u32, 0xff663399), parse("RebeccaPurple").?);
    try std.testing.expectEqual(@as(u32, 0xfffafad2), parse("LightGoldenrodYellow").?);
    try std.testing.expectEqual(@as(u32, 0x8000ffff), parse("hsl(-0.5turn 100% 50% / 50%)").?);
    try std.testing.expectEqual(@as(u32, 0x4000ff00), parse("hsla(120deg, 100%, 50%, .25)").?);
    try std.testing.expectEqual(@as(u32, 0xffff0000), parse("oklch(62.796% 0.25768 29.234)").?);
    try std.testing.expectEqual(@as(u32, 0x807f7f7f), parse("oklab(59.65% 0 0 / .5)").?);
    try std.testing.expect(parse("hsl(2turn 2% / 4%)") == null);
    try std.testing.expect(parse("oklch(1 1e300 90)") == null);
    try std.testing.expect(parse("rgb(0 0 0 0)") == null);
}
