// Static filled SVG paths. Convert to cubic segments once during layout so
// both native painters consume the same geometry, including compound paths.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Point = @Vector(2, f64);
const zero: Point = @splat(0);
fn pair(a: f64) Point {
    return @splat(a);
}

pub const Segment = extern struct {
    kind: enum(u32) { move, line, cubic, close },
    x: f32 = 0,
    y: f32 = 0,
    x1: f32 = 0,
    y1: f32 = 0,
    x2: f32 = 0,
    y2: f32 = 0,
};

pub const Path = struct {
    segments: []const Segment,
    fill: u32,
};

pub const Image = struct {
    pub const Shape = struct { data: []const u8, fill: u32 };
    view: ViewBox,
    width: f32,
    height: f32,
    shapes: []const Shape,
};

const Reader = struct {
    rest: []const u8,

    fn skip(self: *Reader) void {
        self.rest = std.mem.trimStart(u8, self.rest, " \n\r\t,");
    }

    fn flag(self: *Reader) !bool {
        self.skip();
        if (self.rest.len == 0) return error.InvalidPath;
        const value = self.rest[0];
        self.rest = self.rest[1..];
        return switch (value) {
            '0' => false,
            '1' => true,
            else => error.InvalidPath,
        };
    }

    // Signs and a second decimal point can begin the next coordinate
    // without whitespace. A sign after an exponent belongs to that number.
    fn number(self: *Reader) !f64 {
        self.skip();
        const s = self.rest;
        var i: usize = 0;
        if (i < s.len and (s[i] == '-' or s[i] == '+')) i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i < s.len and s[i] == '.') {
            i += 1;
            while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        }
        if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
            i += 1;
            if (i < s.len and (s[i] == '-' or s[i] == '+')) i += 1;
            while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        }
        if (i == 0) return error.InvalidPath;
        const value = std.fmt.parseFloat(f64, s[0..i]) catch return error.InvalidPath;
        if (!std.math.isFinite(value)) return error.InvalidPath;
        self.rest = s[i..];
        return value;
    }
    fn point(self: *Reader) !Point {
        const x = try self.number();
        return .{ x, try self.number() };
    }
};

pub const ViewBox = struct {
    origin: Point,
    size: Point,

    pub fn parse(value: []const u8) !ViewBox {
        var reader = Reader{ .rest = value };
        const origin = try reader.point();
        const size = try reader.point();
        reader.skip();
        if (reader.rest.len != 0 or size[0] <= 0 or size[1] <= 0) return error.InvalidViewBox;
        return .{ .origin = origin, .size = size };
    }
};

const Builder = struct {
    allocator: Allocator,
    segments: std.ArrayList(Segment) = .empty,
    scale: f64,
    offset: Point,

    fn map(self: *const Builder, p: Point) ![2]f32 {
        const xy = p * pair(self.scale) + self.offset;
        inline for (0..2) |i| if (!std.math.isFinite(xy[i]) or @abs(xy[i]) > 1e7) return error.InvalidPath;
        return .{ @floatCast(xy[0]), @floatCast(xy[1]) };
    }

    fn draw(self: *Builder, kind: @FieldType(Segment, "kind"), to: Point) !void {
        const xy = try self.map(to);
        try self.segments.append(self.allocator, .{ .kind = kind, .x = xy[0], .y = xy[1] });
    }

    fn cubic(self: *Builder, a: Point, b: Point, to: Point) !void {
        const c1 = try self.map(a);
        const c2 = try self.map(b);
        const xy = try self.map(to);
        try self.segments.append(self.allocator, .{ .kind = .cubic, .x = xy[0], .y = xy[1], .x1 = c1[0], .y1 = c1[1], .x2 = c2[0], .y2 = c2[1] });
    }

    // SVG 2 Appendix B.2.4: map the endpoints into a unit circle,
    // choose the prescribed center and sweep, then transform back.
    fn arc(self: *Builder, from: Point, to: Point, radii: Point, rotation: f64, large: bool, sweep: bool) !void {
        if (@reduce(.And, from == to)) return;
        if (radii[0] == 0 or radii[1] == 0) return self.draw(.line, to);
        const phi = @mod(rotation, 360) * (std.math.pi / 180.0);
        const cos = @cos(phi);
        const sin = @sin(phi);
        const axis_x: Point = .{ cos, sin };
        const axis_y: Point = .{ -sin, cos };
        const half = (from - to) * pair(0.5);
        var radius = @abs(radii);
        var p = Point{ @reduce(.Add, half * axis_x), @reduce(.Add, half * axis_y) } / radius;
        var length2 = @reduce(.Add, p * p);
        if (length2 <= 0 or !std.math.isFinite(length2)) return error.InvalidPath;
        if (length2 > 1) {
            const adjust = pair(@sqrt(length2));
            p /= adjust;
            radius *= adjust;
            length2 = 1;
        }
        const sign: f64 = if (large == sweep) -1 else 1;
        const c = Point{ p[1], -p[0] } * pair(sign * @sqrt((1 - length2) / length2));
        const x = axis_x * pair(radius[0]);
        const y = axis_y * pair(radius[1]);
        const center = (from + to) * pair(0.5) + x * pair(c[0]) + y * pair(c[1]);
        const start = p - c;
        const end = -p - c;
        var angle = std.math.atan2(start[1], start[0]);
        var delta = std.math.atan2(end[1], end[0]) - angle;
        if (!std.math.isFinite(delta)) return error.InvalidPath;
        if (sweep and delta < 0) delta += std.math.tau;
        if (!sweep and delta > 0) delta -= std.math.tau;
        const count: usize = @intFromFloat(@max(1, @ceil(@abs(delta) / (std.math.pi / 2.0))));
        const step = delta / @as(f64, @floatFromInt(count));
        const k = pair(4.0 / 3.0 * @tan(step / 4));
        var current = from;
        for (0..count) |i| {
            const tangent = y * pair(@cos(angle)) - x * pair(@sin(angle));
            angle += step;
            const tangent_end = y * pair(@cos(angle)) - x * pair(@sin(angle));
            const dest = if (i + 1 == count) to else center + x * pair(@cos(angle)) + y * pair(@sin(angle));
            try self.cubic(current + tangent * k, dest - tangent_end * k, dest);
            current = dest;
        }
    }
};

pub fn parse(allocator: Allocator, data: []const u8, view: ViewBox, width: f32, height: f32) ![]Segment {
    const size: Point = .{ width, height };
    const scale = @reduce(.Min, size / view.size);
    var out = Builder{ .allocator = allocator, .scale = scale, .offset = (size - view.size * pair(scale)) * pair(0.5) - view.origin * pair(scale) };
    errdefer out.segments.deinit(allocator);
    var reader = Reader{ .rest = data };
    var cmd: u8 = 0;
    var current = zero;
    var start = zero;
    var last: u8 = 0;
    var control = zero;
    while (true) {
        reader.skip();
        if (reader.rest.len == 0) break;
        if (std.ascii.isAlphabetic(reader.rest[0])) {
            cmd = reader.rest[0];
            reader.rest = reader.rest[1..];
        }
        const relative = std.ascii.isLower(cmd);
        const base = if (relative) current else zero;
        const op = std.ascii.toUpper(cmd);
        if (last == 0 and op != 'M') return error.InvalidPath;
        switch (op) {
            'M' => {
                current = base + try reader.point();
                start = current;
                try out.draw(.move, current);
                cmd = if (relative) 'l' else 'L';
            },
            'L', 'H', 'V' => {
                if (op == 'L') current = base + try reader.point() else if (op == 'H') current[0] = base[0] + try reader.number() else current[1] = base[1] + try reader.number();
                try out.draw(.line, current);
            },
            'C', 'S' => {
                const a = if (op == 'C') base + try reader.point() else if (last == 'C' or last == 'S') current * pair(2) - control else current;
                control = base + try reader.point();
                current = base + try reader.point();
                try out.cubic(a, control, current);
            },
            'Q', 'T' => {
                control = if (op == 'Q') base + try reader.point() else if (last == 'Q' or last == 'T') current * pair(2) - control else current;
                const end = base + try reader.point();
                try out.cubic((current + control * pair(2)) / pair(3), (end + control * pair(2)) / pair(3), end);
                current = end;
            },
            'A' => {
                const radius = try reader.point();
                const rotation = try reader.number();
                const large = try reader.flag();
                const sweep = try reader.flag();
                const end = base + try reader.point();
                try out.arc(current, end, radius, rotation, large, sweep);
                current = end;
            },
            'Z' => {
                current = start;
                try out.draw(.close, start);
                cmd = 0;
            },
            else => return error.InvalidPath,
        }
        last = op;
    }
    if (last == 0) return error.InvalidPath;
    return out.segments.toOwnedSlice(allocator);
}

test "SVG path commands support compact numbers, smooth curves, arcs and subpaths" {
    const a = std.testing.allocator;
    const view = try ViewBox.parse("0 0 24 24");
    const path = try parse(a, "M2 4h.5l-.5-.5A6 6 0 0 1 14 3.5C14 4 16 6 16 8S14 12 10 12z m1 2 2 3z", view, 48, 24);
    defer a.free(path);
    try std.testing.expectEqual(@as(f32, 14), path[0].x);
    try std.testing.expectEqual(@as(f32, 26), path[4].x);
    try std.testing.expectEqual(@as(f32, 10), path[6].y1);
    try std.testing.expectEqual(@as(f32, 15), path[8].x);
    try std.testing.expectEqual(@as(f32, 6), path[8].y);
    for ([_][]const u8{ "M0 0Z1", "L10 10", "M1e400 0", "M2 2A1 1 1 2 3 4 5" }) |bad|
        try std.testing.expectError(error.InvalidPath, parse(a, bad, view, 24, 24));
}
