//! Parse one declaration block, including inline styles. Borrowed tokens
//! stay valid for as long as the source CSS is alive.
const std = @import("std");
const tokens = @import("tokens.zig");
const trim = tokens.trim;
const eql = std.ascii.eqlIgnoreCase;
const Allocator = std.mem.Allocator;
const css = @import("style.zig");
const math = @import("math.zig");
const color = @import("color.zig").parse;
const Style = css.Style;
const Length = css.Length;
const Parts = tokens.Parts;

pub const fields = @typeInfo(Style).@"struct".field_names;

pub const Declarations = struct {
    custom: []const Custom = &.{},
    pending: ?*Pending = null,
    style: Style = .{},
    important: [fields.len]bool = @splat(false),

    fn set(self: *Declarations, comptime field: []const u8, value: @FieldType(Style, field), important: bool) void {
        if (value == null) return;
        const index = comptime std.meta.fieldIndex(Style, field).?;
        if (important or !self.important[index]) {
            if (self.pending) |pending| pending[index] = null;
            @field(self.style, field) = value;
            self.important[index] = important;
        }
    }

    fn deferValue(self: *Declarations, allocator: Allocator, property: Property, value: []const u8, important: bool) !void {
        if (self.pending == null) {
            self.pending = try allocator.create(Pending);
            self.pending.?.* = @splat(null);
        }
        const expression = try allocator.create(Expression);
        expression.* = .{ .property = property, .value = value };
        for (propertyTargets(property)) |field| {
            const i = @backingInt(field);
            if (!important and self.important[i]) continue;
            self.pending.?[i] = expression;
            switch (field) {
                inline else => |target| @field(self.style, @tagName(target)) = null,
            }
            self.important[i] = important;
        }
    }

    pub fn empty(self: Declarations) bool {
        if (self.custom.len != 0 or self.pending != null) return false;
        inline for (fields) |name| {
            if (@field(self.style, name) != null) return false;
        }
        return true;
    }
};

// Keep var() declarations as tokens until the cascade selects a winner for
// each longhand. A shorthand can win only some of its original fields.
pub const Expression = struct {
    property: Property,
    value: []const u8,

    pub fn resolve(self: Expression, value: []const u8, viewport: f32) Style {
        var resolved: Declarations = .{};
        if (mathTarget(self.property, value)) |field| {
            if (math.evaluate(value, viewport)) |computed| {
                const px = Length{ .value = std.math.clamp(computed.n, 0, 10000) };
                if (self.property == .line_height) {
                    return .{ .line_height = if (computed.length) .{ .length = px } else .{ .multiple = @min(px.value, 100) } };
                }
                if (computed.length or computed.n == 0) {
                    switch (field) {
                        inline else => |key| {
                            const dest = &@field(resolved.style, @tagName(key));
                            if (@TypeOf(dest.*) == ?Length) dest.* = px else unreachable;
                        },
                    }
                    return resolved.style;
                }
            }
        }
        parseProperty(&resolved, self.property, value, false);
        return resolved.style;
    }
};
pub const Pending = [fields.len]?*const Expression;
pub const Custom = struct { name: []const u8, value: []const u8, important: bool };

fn stripImportant(value: *[]const u8) bool {
    const bang = std.mem.lastIndexOfScalar(u8, value.*, '!') orelse return false;
    if (!eql(trim(value.*[bang + 1 ..]), "important")) return false;
    value.* = trim(value.*[0..bang]);
    return true;
}

const Field = std.meta.FieldEnum(Style);

// The parser and the lookup table share one list of supported spellings.
const properties = .{
    .align_items = .{"align-items"},
    .align_self = .{"align-self"},
    .background_shorthand = .{"background"},
    .background_image = .{"background-image"},
    .background_size = .{"background-size"},
    .background = .{"background-color"},
    .height = .{ "block-size", "height" },
    .border = .{"border"},
    .border_color = .{"border-color"},
    .radius = .{"border-radius"},
    .border_width = .{"border-width"},
    .border_box = .{"box-sizing"},
    .color = .{"color"},
    .column_gap = .{"column-gap"},
    .display = .{"display"},
    .inline_container = .{"container-type"},
    .grid_columns = .{"grid-template-columns"},
    .grid_column = .{"grid-column"},
    .grid_row = .{"grid-row-start"},
    .grid_start = .{"grid-column-start"},
    .fill = .{"fill"},
    .flex = .{"flex"},
    .basis = .{"flex-basis"},
    .direction = .{"flex-direction"},
    .grow = .{"flex-grow"},
    .shrink = .{"flex-shrink"},
    .wrap = .{"flex-wrap"},
    .family = .{"font-family"},
    .size = .{"font-size"},
    .italic = .{"font-style"},
    .bold = .{"font-weight"},
    .gap = .{"gap"},
    .width = .{ "inline-size", "width" },
    .justify = .{"justify-content"},
    .left = .{"left"},
    .line_height = .{"line-height"},
    .list_marker = .{ "list-style", "list-style-type" },
    .margin = .{"margin"},
    .margin_block = .{"margin-block"},
    .margin_bottom = .{ "margin-block-end", "margin-bottom" },
    .margin_top = .{ "margin-block-start", "margin-top" },
    .margin_inline = .{"margin-inline"},
    .margin_right = .{ "margin-inline-end", "margin-right" },
    .margin_left = .{ "margin-inline-start", "margin-left" },
    .max_width = .{ "max-inline-size", "max-width" },
    .min_width = .{ "min-inline-size", "min-width" },
    .order = .{"order"},
    .overflow = .{"overflow"},
    .wrap_anywhere = .{ "overflow-wrap", "word-wrap" },
    .overflow_x = .{"overflow-x"},
    .overflow_y = .{"overflow-y"},
    .padding = .{"padding"},
    .padding_block = .{"padding-block"},
    .padding_bottom = .{ "padding-block-end", "padding-bottom" },
    .padding_top = .{ "padding-block-start", "padding-top" },
    .padding_inline = .{"padding-inline"},
    .padding_right = .{ "padding-inline-end", "padding-right" },
    .padding_left = .{ "padding-inline-start", "padding-left" },
    .position = .{"position"},
    .right = .{"right"},
    .row_gap = .{"row-gap"},
    .text_align = .{"text-align"},
    .underline = .{ "text-decoration", "text-decoration-line" },
    .ellipsis = .{"text-overflow"},
    .top = .{"top"},
    .vertical_align = .{"vertical-align"},
    .visible = .{"visibility"},
    .opacity = .{"opacity"},
    .pointer_events = .{"pointer-events"},
    .clip_path = .{"clip-path"},
    .white_space = .{"white-space"},
};
const Property = std.meta.FieldEnum(@TypeOf(properties));

fn parsePropertyName(name: []const u8) ?Property {
    const names = comptime blk: {
        const tags = @typeInfo(@TypeOf(properties)).@"struct".field_names;
        var count = 0;
        for (tags) |tag| count += @field(properties, tag).len;
        var entries: [count]struct { []const u8, Property } = undefined;
        var i = 0;
        for (tags) |tag| {
            for (@field(properties, tag)) |spelling| {
                entries[i] = .{ spelling, @field(Property, tag) };
                i += 1;
            }
        }
        break :blk std.StaticStringMap(Property).initComptime(entries);
    };
    var lower: [32]u8 = undefined;
    if (name.len > lower.len) return null;
    return names.get(std.ascii.lowerString(&lower, name));
}

fn propertyTargets(self: Property) []const Field {
    return switch (self) {
        .grid_column => &.{ .grid_start, .grid_span },
        .border => &.{ .border_width, .border_color },
        .background_shorthand => &.{ .background, .background_image, .background_size },
        .color => &.{ .color, .inherit_color },
        .overflow => &.{ .overflow_x, .overflow_y },
        .flex => &.{ .grow, .shrink, .basis },
        .gap => &.{ .row_gap, .column_gap },
        .padding => &.{ .padding_top, .padding_right, .padding_bottom, .padding_left },
        .padding_inline => &.{ .padding_left, .padding_right },
        .padding_block => &.{ .padding_top, .padding_bottom },
        .margin => &.{ .margin_top, .margin_right, .margin_bottom, .margin_left },
        .margin_inline => &.{ .margin_left, .margin_right },
        .margin_block => &.{ .margin_top, .margin_bottom },
        inline else => |property| &.{@field(Field, @tagName(property))},
    };
}

fn firstUrl(value: []const u8) ?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(value, "url(")) return null;
    const args = value[4..];
    const end = tokens.delimiter(args, ")");
    if (end == args.len) return null;
    const raw = trim(args[0..end]);
    if (raw.len >= 2 and (raw[0] == '\'' or raw[0] == '"') and raw[raw.len - 1] == raw[0]) return raw[1 .. raw.len - 1];
    return raw;
}

fn mathTarget(property: Property, value: []const u8) ?Field {
    if (!math.recognized(value)) return null;
    // Resolve single longhands here. Shorthands still parse each component.
    const targets = propertyTargets(property);
    if (targets.len != 1) return null;
    const field = targets[0];
    if (field == .line_height) return field;
    switch (field) {
        inline else => |key| return if (@FieldType(Style, @tagName(key)) == ?Length) field else null,
    }
}

pub fn parse(allocator: Allocator, input: []const u8) !Declarations {
    var result: Declarations = .{};
    var custom: std.ArrayList(Custom) = .empty;
    var items = Parts{ .remaining = input, .separators = ";" };
    while (items.next()) |item| {
        const colon = std.mem.indexOfScalar(u8, item, ':') orelse continue;
        const name = trim(item[0..colon]);
        var value = trim(item[colon + 1 ..]);
        const important = stripImportant(&value);
        if (std.mem.startsWith(u8, name, "--")) {
            try custom.append(allocator, .{ .name = name, .value = value, .important = important });
            continue;
        }
        const property = parsePropertyName(name) orelse continue;
        if (tokens.variableStart(value) != null or mathTarget(property, value) != null) {
            try result.deferValue(allocator, property, value, important);
        } else if (property == .background_image or property == .background_shorthand) {
            const url = firstUrl(value);
            if (url == null and !eql(value, "none") and (property != .background_shorthand or color(value) == null)) continue;
            const image = try allocator.create(css.BackgroundImage);
            image.* = .{ .url = url orelse "" };
            result.set("background_image", image, important);
            if (property == .background_shorthand) {
                result.set("background", color(value) orelse 0, important);
                result.set("background_size", .{ .unit = .auto, .value = 0 }, important);
            }
        } else {
            parseProperty(&result, property, value, important);
        }
    }
    result.custom = try custom.toOwnedSlice(allocator);
    return result;
}

fn sizeValue(value: []const u8) ?Length {
    if (eql(value, "auto")) return .{ .value = 0, .unit = .auto };
    return Length.parse(value);
}

fn parseProperty(result: *Declarations, property: Property, value: []const u8, important: bool) void {
    switch (property) {
        inline .width, .height, .min_width, .background_size => |prop| result.set(@tagName(prop), sizeValue(value), important),
        .color => {
            if (eql(value, "inherit") or eql(value, "unset") or eql(value, "currentcolor")) {
                result.set("inherit_color", true, important);
            } else if (color(value)) |rgba| {
                result.set("color", rgba, important);
                result.set("inherit_color", false, important);
            }
        },
        .background, .background_shorthand => result.set("background", color(value), important),
        .background_image => {},
        .border_color => result.set("border_color", color(value), important),
        inline .border_width, .radius, .size, .column_gap, .row_gap, .top, .right, .left => |prop| result.set(@tagName(prop), Length.parse(value), important),
        inline .padding_left, .padding_right, .padding_top, .padding_bottom => |prop| result.set(@tagName(prop), Length.parse(value), important),
        .border => {
            if (eql(value, "none")) result.set("border_width", .{ .value = 0 }, important);
            var parts = Parts{ .remaining = value };
            while (parts.next()) |part| {
                result.set("border_width", Length.parse(part), important);
                result.set("border_color", color(part), important);
            }
        },
        .family => result.set("family", css.fontFamily(value), important),
        .italic => {
            if (eql(value, "italic") or eql(value, "oblique")) result.set("italic", true, important);
            if (eql(value, "normal")) result.set("italic", false, important);
        },
        .line_height => result.set("line_height", css.LineHeight.parse(value), important),
        .vertical_align => result.set("vertical_align", css.keyword(css.VerticalAlign, value, .{
            .{ "top", .top }, .{ "middle", .middle }, .{ "bottom", .bottom }, .{ "baseline", .baseline },
        }), important),
        .text_align => {
            result.set("text_align", css.keyword(css.TextAlign, value, .{
                .{ "left", .left }, .{ "start", .left }, .{ "center", .center }, .{ "right", .right }, .{ "end", .right },
            }), important);
        },
        .border_box => result.set("border_box", css.keyword(bool, value, .{ .{ "border-box", true }, .{ "content-box", false } }), important),
        .max_width => result.set("max_width", if (eql(value, "none")) .{ .value = 0, .unit = .auto } else Length.parse(value), important),
        .bold => {
            if (eql(value, "bold")) result.set("bold", true, important) else if (eql(value, "normal")) result.set("bold", false, important) else if (std.fmt.parseInt(u16, value, 10)) |weight| {
                result.set("bold", weight >= 600, important);
            } else |_| {}
        },
        .underline => {
            var decorations = Parts{ .remaining = value };
            while (decorations.next()) |part| {
                if (eql(part, "inherit")) result.set("underline", .inherit, important);
                if (eql(part, "none")) result.set("underline", .none, important);
                if (eql(part, "underline")) result.set("underline", .underline, important);
            }
        },
        .white_space => result.set("white_space", css.keyword(css.WhiteSpace, value, .{
            .{ "normal", .normal },   .{ "nowrap", .nowrap }, .{ "pre", .pre },        .{ "pre-wrap", .pre_wrap },
            .{ "inherit", .inherit }, .{ "unset", .inherit }, .{ "initial", .normal },
        }), important),
        .wrap_anywhere => result.set("wrap_anywhere", css.keyword(bool, value, .{ .{ "anywhere", true }, .{ "normal", false }, .{ "break-word", false } }), important),
        .overflow => {
            var parts = Parts{ .remaining = value };
            const x = css.Overflow.parse(parts.next() orelse return) orelse return;
            const y = if (parts.next()) |part| css.Overflow.parse(part) orelse return else x;
            if (parts.next() != null) return;
            result.set("overflow_x", x, important);
            result.set("overflow_y", y, important);
        },
        inline .overflow_x, .overflow_y => |prop| result.set(@tagName(prop), css.Overflow.parse(value), important),
        .ellipsis => result.set("ellipsis", css.keyword(bool, value, .{ .{ "ellipsis", true }, .{ "clip", false } }), important),
        .inline_container => result.set("inline_container", css.keyword(bool, value, .{ .{ "inline-size", true }, .{ "size", true }, .{ "normal", false } }), important),
        .grid_columns => result.set("grid_columns", trackCount(value), important),
        inline .grid_row, .grid_start => |prop| result.set(@tagName(prop), if (eql(value, "auto")) 0 else positiveIndex(value), important),
        .grid_column => {
            const slash = std.mem.indexOfScalar(u8, value, '/') orelse value.len;
            const left = trim(value[0..slash]);
            const right = if (slash == value.len) "auto" else trim(value[slash + 1 ..]);
            // Zero denotes an automatic start or a span to the final line.
            if (std.ascii.startsWithIgnoreCase(left, "span ")) {
                const span = positiveIndex(trim(left[5..])) orelse return;
                if (!eql(right, "auto") and !eql(left, right)) return;
                result.set("grid_start", 0, important);
                result.set("grid_span", span, important);
            } else {
                const start = if (eql(left, "auto")) 0 else positiveIndex(left) orelse return;
                const span: u16 = if (std.ascii.startsWithIgnoreCase(right, "span "))
                    positiveIndex(trim(right[5..])) orelse return
                else if (eql(right, "-1")) 0 else if (eql(right, "auto")) 1 else blk: {
                    const end = positiveIndex(right) orelse return;
                    if (start == 0 or end <= start) return;
                    break :blk end - start;
                };
                result.set("grid_start", start, important);
                result.set("grid_span", span, important);
            }
        },
        .display => {
            result.set("display", css.keyword(css.Display, value, .{
                .{ "none", .none }, .{ "block", .block }, .{ "inline", .inline_box },       .{ "inline-block", .inline_block },
                .{ "grid", .grid }, .{ "flex", .flex },   .{ "inline-flex", .inline_flex }, .{ "inline-table", .inline_table },
            }), important);
        },
        .position => {
            result.set("position", css.keyword(css.Position, value, .{
                .{ "absolute", .absolute }, .{ "fixed", .fixed }, .{ "static", .normal }, .{ "relative", .relative }, .{ "sticky", .relative },
            }), important);
        },
        .fill => result.set("fill", css.paint(value), important),
        inline .opacity, .grow, .shrink => |prop| result.set(@tagName(prop), css.factor(value), important),
        .clip_path => result.set("clip_path", css.Inset.parse(value), important),
        .pointer_events => result.set("pointer_events", css.keyword(bool, value, .{ .{ "none", false }, .{ "auto", true } }), important),
        .visible => result.set("visible", css.keyword(bool, value, .{ .{ "hidden", false }, .{ "collapse", false }, .{ "visible", true } }), important),
        .list_marker => result.set("list_marker", css.keyword(bool, value, .{ .{ "none", false }, .{ "disc", true }, .{ "decimal", true } }), important),
        .order => result.set("order", std.fmt.parseInt(i32, value, 10) catch return, important),
        .direction => result.set("direction", css.keyword(css.Direction, value, .{ .{ "row", .row }, .{ "column", .column } }), important),
        .wrap => result.set("wrap", css.keyword(bool, value, .{ .{ "wrap", true }, .{ "nowrap", false } }), important),
        .align_items => result.set("align_items", css.Align.parse(value), important),
        .align_self => result.set("align_self", if (eql(value, "auto")) .auto else css.Align.parse(value), important),
        .justify => {
            result.set("justify", css.keyword(css.Justify, value, .{
                .{ "start", .start },               .{ "flex-start", .start },          .{ "center", .center },
                .{ "end", .end },                   .{ "flex-end", .end },              .{ "space-between", .space_between },
                .{ "space-around", .space_around }, .{ "space-evenly", .space_evenly },
            }), important);
        },
        .flex => parseFlex(result, value, important),
        inline .gap, .margin, .padding, .margin_inline, .margin_block, .padding_inline, .padding_block => |prop| setLengths(result, prop, value, important),
        inline .margin_left, .margin_right, .margin_top, .margin_bottom => |prop| result.set(@tagName(prop), marginLength(value), important),
        .basis => result.set("basis", css.FlexBasis.parse(value), important),
    }
}

// Parse the whole shorthand before committing any part of it. The targets
// are in CSS order, so omitted bottom and left repeat top and right.
fn setLengths(decl: *Declarations, comptime property: Property, value: []const u8, important: bool) void {
    const targets = comptime propertyTargets(property);
    const parseLength = switch (property) {
        .margin, .margin_inline, .margin_block => marginLength,
        else => Length.parse,
    };
    var parts = Parts{ .remaining = value };
    var lengths: [targets.len]Length = undefined;
    inline for (0..targets.len) |i| {
        lengths[i] = if (parts.next()) |part| parseLength(part) orelse return else switch (i) {
            0 => return,
            1, 2 => lengths[0],
            3 => lengths[1],
            else => unreachable,
        };
    }
    if (parts.next() != null) return;
    inline for (targets, 0..) |field, i| decl.set(@tagName(field), lengths[i], important);
}

fn positiveIndex(value: []const u8) ?u16 {
    const n = std.fmt.parseInt(u16, value, 10) catch return null;
    return if (n > 0) n else null;
}

fn equalTrack(value: []const u8) bool {
    if (eql(value, "1fr")) return true;
    if (!std.ascii.startsWithIgnoreCase(value, "minmax(") or value[value.len - 1] != ')') return false;
    const args = value[7 .. value.len - 1];
    const comma = std.mem.indexOfScalar(u8, args, ',') orelse return false;
    return eql(trim(args[0..comma]), "0") and eql(trim(args[comma + 1 ..]), "1fr");
}

fn trackCount(value: []const u8) ?u16 {
    if (std.ascii.startsWithIgnoreCase(value, "repeat(") and value[value.len - 1] == ')') {
        const args = value[7 .. value.len - 1];
        const comma = std.mem.indexOfScalar(u8, args, ',') orelse return null;
        if (!equalTrack(trim(args[comma + 1 ..]))) return null;
        return positiveIndex(trim(args[0..comma]));
    }
    var parts = Parts{ .remaining = value };
    var count: u16 = 0;
    while (parts.next()) |part| {
        if (!equalTrack(part)) return null;
        count +|= 1;
    }
    return if (count == 0) null else count;
}

fn parseFlex(decl: *Declarations, value: []const u8, important: bool) void {
    if (eql(value, "none") or eql(value, "auto") or eql(value, "initial")) {
        decl.set("grow", if (eql(value, "auto")) 1 else 0, important);
        decl.set("shrink", if (eql(value, "none")) 0 else 1, important);
        decl.set("basis", .auto, important);
        return;
    }
    var parts = Parts{ .remaining = value };
    const first = parts.next() orelse return;
    const grow = css.factor(first) orelse {
        const basis = css.FlexBasis.parse(first) orelse return;
        if (parts.next() != null) return;
        decl.set("grow", 1, important);
        decl.set("shrink", 1, important);
        decl.set("basis", basis, important);
        return;
    };
    var shrink: f32 = 1;
    var basis: css.FlexBasis = .{ .length = .{ .value = 0 } };
    if (parts.next()) |second| {
        if (css.factor(second)) |parsed| {
            shrink = parsed;
            if (parts.next()) |third| basis = css.FlexBasis.parse(third) orelse return;
        } else {
            basis = css.FlexBasis.parse(second) orelse return;
        }
    }
    if (parts.next() != null) return;
    decl.set("grow", grow, important);
    decl.set("shrink", shrink, important);
    decl.set("basis", basis, important);
}

fn marginLength(value: []const u8) ?Length {
    if (!std.mem.startsWith(u8, value, "-")) return sizeValue(value);
    var length = Length.parse(value[1..]) orelse return null;
    length.value = -length.value;
    return length;
}

test "spacing shorthands expand in order and reject invalid declarations atomically" {
    const decl = try parse(std.testing.allocator, "margin-left: -4px !important; margin: 6px 7px 8px;" ++
        "padding: 1px 2px 3px 4px; padding: 9px -1px; gap: 2px; gap: 3px 4px 5px;");
    const style = decl.style;
    try std.testing.expectEqual(css.Sides{ .top = 6, .right = 7, .bottom = 8, .left = -4 }, style.margins(16, 100, 0));
    try std.testing.expectEqual(css.Sides{ .top = 1, .right = 2, .bottom = 3, .left = 4 }, style.padding(16, 100, 0));
    try std.testing.expectEqual(2, style.row_gap.?.value);
    try std.testing.expectEqual(2, style.column_gap.?.value);
}
