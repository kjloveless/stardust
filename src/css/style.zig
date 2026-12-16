//! CSS values shared by the declaration parser, cascade and layout.
//! A null Style field means this element has no value for that property.
const std = @import("std");
const tokens = @import("tokens.zig");
const trim = tokens.trim;
const eql = std.ascii.eqlIgnoreCase;
const Parts = tokens.Parts;
const color = @import("color.zig").parse;

pub const Display = enum { none, inline_box, inline_block, inline_table, block, flex, inline_flex, grid };
pub const Family = enum(u8) { sans, serif, monospace };

pub fn fontFamily(value: []const u8) ?Family {
    var list = std.mem.splitScalar(u8, value, ',');
    while (list.next()) |entry| {
        const name = trim(entry);
        if (eql(name, "sans-serif") or eql(name, "system-ui") or eql(name, "ui-sans-serif")) return .sans;
        if (eql(name, "serif") or eql(name, "ui-serif")) return .serif;
        if (eql(name, "monospace") or eql(name, "ui-monospace")) return .monospace;
    }
    return null;
}

pub const Overflow = enum {
    visible,
    hidden,
    clip,
    auto,
    scroll,

    pub fn clips(self: Overflow) bool {
        return self == .hidden or self == .clip;
    }

    pub fn scrollable(self: Overflow) bool {
        return self == .auto or self == .scroll or self == .hidden;
    }

    pub fn parse(value: []const u8) ?Overflow {
        inline for (@typeInfo(Overflow).@"enum".field_names) |key| {
            if (eql(value, key)) return @field(Overflow, key);
        }
        return null;
    }
};
pub const WhiteSpace = enum { normal, nowrap, pre, pre_wrap, inherit };
pub const VerticalAlign = enum { top, middle, bottom, baseline };
pub const TextAlign = enum { left, center, right };
pub const LineHeight = union(enum) {
    normal,
    multiple: f32,
    length: Length,

    pub fn parse(value: []const u8) ?LineHeight {
        if (eql(value, "normal")) return .normal;
        if (product(value)) |operation| {
            if (factor(operation.left)) |left| {
                if (factor(operation.right)) |right| {
                    if (operation.divide and right == 0) return null;
                    return .{ .multiple = @min(100, if (operation.divide) left / right else left * right) };
                }
            }
        }
        if (std.fmt.parseFloat(f32, value)) |n| {
            if (!std.math.isFinite(n) or n < 0) return null;
            return .{ .multiple = @min(n, 100) };
        } else |_| {}
        return .{ .length = Length.parse(value) orelse return null };
    }
};
pub const Direction = enum { row, column };
pub const Justify = enum { start, center, end, space_between, space_around, space_evenly };
pub const Align = enum {
    start,
    center,
    end,
    stretch,
    auto,

    pub fn parse(value: []const u8) ?Align {
        return keyword(Align, value, .{
            .{ "start", .start },    .{ "flex-start", .start }, .{ "center", .center },
            .{ "end", .end },        .{ "flex-end", .end },     .{ "stretch", .stretch },
            .{ "normal", .stretch },
        });
    }

    pub fn offset(self: Align, extra: f32) f32 {
        return switch (self) {
            .center => extra / 2,
            .end => extra,
            else => 0,
        };
    }
};
pub const Position = enum { normal, relative, absolute, fixed };

const Product = struct { left: []const u8, right: []const u8, divide: bool };

fn product(value: []const u8) ?Product {
    if (!std.ascii.startsWithIgnoreCase(value, "calc(") or value[value.len - 1] != ')') return null;
    const body = trim(value[5 .. value.len - 1]);
    const pos = tokens.delimiter(body, "*/");
    if (pos == body.len) return null;
    return .{ .left = trim(body[0..pos]), .right = trim(body[pos + 1 ..]), .divide = body[pos] == '/' };
}

pub const Length = struct {
    value: f32,
    unit: enum { px, em, rem, percent, vw, auto } = .px,

    pub fn resolve(self: Length, font: f32, reference: f32) f32 {
        return switch (self.unit) {
            .auto => 0,
            .vw => unreachable, // Converted at computed-value time.
            .px => self.value,
            .em => self.value * font,
            .rem => self.value * 16,
            .percent => self.value * reference / 100,
        };
    }

    pub fn computed(self: Length, viewport: f32) Length {
        return if (self.unit == .vw) .{ .value = self.value * viewport / 100 } else self;
    }

    pub fn parse(value: []const u8) ?Length {
        const operation = product(value) orelse return literal(value);
        const lhs = operation.left;
        const rhs = operation.right;
        var length: Length = undefined;
        if (factor(rhs)) |scale| {
            length = literal(lhs) orelse return null;
            if (operation.divide and scale == 0) return null;
            length.value = if (!operation.divide) length.value * scale else length.value / scale;
        } else {
            if (operation.divide) return null;
            length = literal(rhs) orelse return null;
            length.value *= factor(lhs) orelse return null;
        }
        length.value = @min(10000, length.value);
        return length;
    }

    fn literal(value: []const u8) ?Length {
        if (std.mem.eql(u8, value, "0")) return .{ .value = 0 };
        if (std.ascii.endsWithIgnoreCase(value, "pt")) {
            const points = std.fmt.parseFloat(f32, value[0 .. value.len - 2]) catch return null;
            if (!std.math.isFinite(points) or points < 0) return null;
            return .{ .value = @min(10000, points * (96.0 / 72.0)) };
        }
        inline for (.{ "rem", "em", "px", "%", "vw" }, .{ .rem, .em, .px, .percent, .vw }) |suffix, unit| {
            if (std.mem.endsWith(u8, value, suffix)) {
                const number = std.fmt.parseFloat(f32, value[0 .. value.len - suffix.len]) catch return null;
                if (!std.math.isFinite(number) or number < 0) return null;
                return .{ .value = @min(number, 10000), .unit = unit };
            }
        }
        return null;
    }
};

pub const FlexBasis = union(enum) {
    auto,
    length: Length,

    pub fn parse(value: []const u8) ?FlexBasis {
        if (eql(value, "auto")) return .auto;
        return .{ .length = Length.parse(value) orelse return null };
    }
};

pub const Sides = struct {
    top: f32,
    right: f32,
    bottom: f32,
    left: f32,

    pub const zero: Sides = .{ .top = 0, .right = 0, .bottom = 0, .left = 0 };
};

pub const BackgroundImage = struct {
    url: []const u8,
    base: ?[]const u8 = null,
    requested: bool = false,
    vector: ?*const @import("../images/svg.zig").Image = null,
};

pub const Inset = struct {
    enabled: bool = true,
    top: Length,
    right: Length,
    bottom: Length,
    left: Length,

    pub fn parse(value: []const u8) ?Inset {
        if (eql(value, "none")) return zero;
        if (!std.ascii.startsWithIgnoreCase(value, "inset(") or value[value.len - 1] != ')') return null;
        var parts = Parts{ .remaining = value[6 .. value.len - 1] };
        var values: [4]Length = undefined;
        var n: usize = 0;
        while (parts.next()) |part| {
            if (n == 4) return null;
            values[n] = Length.parse(part) orelse return null;
            if (values[n].unit == .vw) return null;
            n += 1;
        }
        if (n == 0) return null;
        return .{ .top = values[0], .right = values[1 % n], .bottom = if (n > 2) values[2] else values[0], .left = if (n == 4) values[3] else values[1 % n] };
    }

    const zero: Inset = .{ .enabled = false, .top = .{ .value = 0 }, .right = .{ .value = 0 }, .bottom = .{ .value = 0 }, .left = .{ .value = 0 } };

    fn percent(n: Length) f32 {
        return if (n.unit == .percent) n.value else 0;
    }

    pub fn empty(self: Inset) bool {
        return percent(self.top) + percent(self.bottom) >= 100 or percent(self.left) + percent(self.right) >= 100;
    }
};

pub const Style = struct {
    color: ?u32 = null,
    inherit_color: ?bool = null,
    background: ?u32 = null,
    background_image: ?*BackgroundImage = null,
    background_size: ?Length = null,
    border_color: ?u32 = null,
    border_width: ?Length = null,
    size: ?Length = null,
    family: ?Family = null,
    italic: ?bool = null,
    white_space: ?WhiteSpace = null,
    line_height: ?LineHeight = null,
    text_align: ?TextAlign = null,
    vertical_align: ?VerticalAlign = null,
    bold: ?bool = null,
    underline: ?enum { inherit, none, underline } = null,
    overflow_x: ?Overflow = null,
    overflow_y: ?Overflow = null,
    wrap_anywhere: ?bool = null,
    ellipsis: ?bool = null,
    margin_top: ?Length = null,
    margin_right: ?Length = null,
    margin_bottom: ?Length = null,
    margin_left: ?Length = null,
    padding_top: ?Length = null,
    padding_right: ?Length = null,
    padding_bottom: ?Length = null,
    padding_left: ?Length = null,
    display: ?Display = null,
    inline_container: ?bool = null,
    grid_columns: ?u16 = null,
    grid_row: ?u16 = null,
    grid_start: ?u16 = null,
    grid_span: ?u16 = null,
    visible: ?bool = null,
    opacity: ?f32 = null,
    clip_path: ?Inset = null,
    pointer_events: ?bool = null,
    list_marker: ?bool = null,
    position: ?Position = null,
    top: ?Length = null,
    right: ?Length = null,
    left: ?Length = null,
    height: ?Length = null,
    fill: ?u32 = null,
    order: ?i32 = null,
    direction: ?Direction = null,
    wrap: ?bool = null,
    column_gap: ?Length = null,
    row_gap: ?Length = null,
    basis: ?FlexBasis = null,
    width: ?Length = null,
    min_width: ?Length = null,
    max_width: ?Length = null,
    border_box: ?bool = null,
    radius: ?Length = null,
    grow: ?f32 = null,
    shrink: ?f32 = null,
    justify: ?Justify = null,
    align_items: ?Align = null,
    align_self: ?Align = null,

    pub fn suppressed(self: Style) bool {
        if (self.display == .none) return true;
        if (self.position != .absolute and self.position != .fixed) return false;
        return self.visible == false or (self.opacity == 0 and self.pointer_events == false) or
            (self.clip_path != null and self.clip_path.?.empty());
    }

    pub fn margins(self: Style, font: f32, reference: f32, fallback: f32) Sides {
        return self.sides("margin_", font, reference, fallback);
    }

    pub fn padding(self: Style, font: f32, reference: f32, fallback: f32) Sides {
        return self.sides("padding_", font, reference, fallback);
    }

    fn sides(self: Style, comptime prefix: []const u8, font: f32, reference: f32, fallback: f32) Sides {
        var result: Sides = undefined;
        inline for (@typeInfo(Sides).@"struct".field_names) |side| {
            const value = @field(self, prefix ++ side);
            @field(result, side) = if (value) |length| @min(reference, length.resolve(font, reference)) else fallback;
        }
        return result;
    }
};

pub fn keyword(comptime T: type, value: []const u8, comptime cases: anytype) ?T {
    inline for (cases) |entry| {
        if (eql(value, entry[0])) return entry[1];
    }
    return null;
}

pub fn factor(value: []const u8) ?f32 {
    const number = std.fmt.parseFloat(f32, value) catch return null;
    return if (std.math.isFinite(number) and number >= 0) @min(number, 1000) else null;
}

pub fn paint(value: []const u8) ?u32 {
    if (eql(value, "none")) return 0;
    return color(value);
}
