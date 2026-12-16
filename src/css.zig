const math = @import("css_math.zig");
const std = @import("std");
const Allocator = std.mem.Allocator;
const eql = std.ascii.eqlIgnoreCase;
const tokens = @import("css_tokens.zig");
const whitespace = tokens.whitespace;
const trim = tokens.trim;
const identifierLength = tokens.identifierLength;
const Parts = tokens.Parts;
const selector_parser = @import("css_selectors.zig");
const sheets = @import("css_sheet.zig");
pub const Sheet = sheets.Sheet;
pub const screenMedia = sheets.screenMedia;
pub const parse = sheets.parse;
pub const Selector = selector_parser.Selector;
pub const parseQuery = selector_parser.parseQuery;

pub const Display = enum { none, inline_box, inline_block, inline_table, block, flex, inline_flex, grid };
pub const Family = enum(u8) { sans, serif, monospace };

fn fontFamily(value: []const u8) ?Family {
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

    fn parse(value: []const u8) ?Overflow {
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

    fn parse(value: []const u8) ?LineHeight {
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

    fn parse(value: []const u8) ?Align {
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

    fn computed(self: Length, viewport: f32) Length {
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

    fn parse(value: []const u8) ?FlexBasis {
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
    vector: ?*const @import("svg.zig").Image = null,
};

pub const Inset = struct {
    enabled: bool = true,
    top: Length,
    right: Length,
    bottom: Length,
    left: Length,

    fn parse(value: []const u8) ?Inset {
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

// Keep var() declarations as tokens until the cascade selects a winner for
// each longhand. A shorthand can win only some of its original fields.
const Expression = struct {
    property: Property,
    value: []const u8,

    fn resolve(self: Expression, document: anytype, id: u32, viewport: f32) Style {
        var expansion = Expansion{ .viewport = viewport };
        if (!expansion.expand(document, id, self.value, 0)) return .{};
        var resolved: Declarations = .{};
        const value = trim(expansion.buffer[0..expansion.len]);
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
const Pending = [fields.len]?*const Expression;
const Custom = struct { name: []const u8, value: []const u8, important: bool };

const Variable = struct {
    name: []const u8,
    value: ?[]const u8 = null,
    priority: Priority = .initial,

    pub fn apply(self: *Variable, decl: Declarations, source: Priority) void {
        self.consider(decl.custom, source);
    }

    fn consider(self: *Variable, items: []const Custom, source: Priority) void {
        for (items) |item| {
            if (!std.mem.eql(u8, item.name, self.name)) continue;
            if (self.priority.accept(source, item.important)) self.value = item.value;
        }
    }
};

fn variableStart(text: []const u8) ?usize {
    var quoting: tokens.Quoting = .{};
    for (text, 0..) |c, i| {
        if (quoting.consume(c)) continue;
        if ((c == 'v' or c == 'V') and (i == 0 or identifierLength(text[i - 1 .. i]) == 0) and std.ascii.startsWithIgnoreCase(text[i..], "var(")) return i;
    }
    return null;
}

// Cache the rules defining custom properties, without copying an inherited
// dictionary onto each descendant. Ranges survive backing array growth.
pub const VariableCache = struct {
    const Range = struct { start: usize, end: usize };
    const Match = struct { items: []const Custom, source: Priority };
    ranges: std.AutoHashMapUnmanaged(u32, Range) = .empty,
    matches: std.ArrayList(Match) = .empty,

    pub fn invalidate(self: *VariableCache, id: u32) void {
        _ = self.ranges.remove(id);
    }

    pub fn clear(self: *VariableCache) void {
        self.ranges.clearRetainingCapacity();
        self.matches.clearRetainingCapacity();
    }

    const Collector = struct {
        allocator: Allocator,
        cache: *VariableCache,
        failed: bool = false,

        pub fn apply(self: *Collector, decl: Declarations, source: Priority) void {
            if (decl.custom.len == 0) return;
            self.cache.matches.append(self.allocator, .{ .items = decl.custom, .source = source }) catch {
                self.failed = true;
            };
        }
    };

    fn lookup(self: *VariableCache, document: anytype, id: u32, viewport: f32, query: *Variable) void {
        const range = self.ranges.get(id) orelse blk: {
            const start = self.matches.items.len;
            var collector = Collector{ .cache = self, .allocator = document.allocator };
            applyRules(document, id, viewport, &collector);
            const span = Range{ .start = start, .end = self.matches.items.len };
            if (!collector.failed) {
                self.ranges.put(document.allocator, id, span) catch {
                    collector.failed = true;
                };
            }
            if (collector.failed) {
                self.matches.shrinkRetainingCapacity(start);
                return applyRules(document, id, viewport, query);
            }
            break :blk span;
        };
        for (self.matches.items[range.start..range.end]) |match|
            query.consider(match.items, match.source);
    }
};

// Both regular declarations and custom properties follow this source order.
pub fn applyRules(document: anytype, id: u32, viewport: f32, target: anytype) void {
    for (document.styles.items, 0..) |key, order| {
        const style = document.get(key);
        if (style.style_active) style.sheet.apply(document, id, order, viewport, target);
    }
    target.apply(document.get(id).inline_style, .{ .specificity = std.math.maxInt(u64) });
}

const Expansion = struct {
    const Reference = struct { id: u32, name: []const u8 };
    viewport: f32,
    buffer: [4096]u8 = undefined,
    len: usize = 0,
    // Limit both nesting and work, including expansions that produce no text.
    remaining: usize = 256,
    path: [32]?Reference = @splat(null),
    cycle: ?usize = null,

    fn append(self: *Expansion, text: []const u8) bool {
        if (text.len > self.buffer.len - self.len) return false;
        @memcpy(self.buffer[self.len..][0..text.len], text);
        self.len += text.len;
        return true;
    }

    fn substitute(self: *Expansion, document: anytype, id: u32, name: []const u8, depth: usize) bool {
        var current: ?u32 = id;
        while (current) |index| : (current = document.get(index).parent) {
            var query = Variable{ .name = name };
            if (document.style_cache) |cache|
                cache.variables.lookup(document, index, self.viewport, &query)
            else
                applyRules(document, index, self.viewport, &query);
            const value = query.value orelse continue;
            if (eql(value, "inherit") or eql(value, "unset")) continue;
            if (eql(value, "initial")) return false;
            for (self.path[0..depth], 0..) |entry, i| {
                const ref = entry orelse continue;
                if (ref.id == index and std.mem.eql(u8, ref.name, name)) {
                    self.cycle = i;
                    return false;
                }
            }
            // Aliases resolve on the defining element, before inheritance.
            self.path[depth] = .{ .id = index, .name = name };
            defer self.path[depth] = null;
            return self.expand(document, index, value, depth + 1);
        }
        return false;
    }

    fn expand(self: *Expansion, document: anytype, id: u32, text: []const u8, depth: usize) bool {
        if (depth >= self.path.len) return false;
        var rest = text;
        while (variableStart(rest)) |start| {
            if (self.remaining == 0) return false;
            self.remaining -= 1;
            // Preserve token boundaries. var(--number)px is not a dimension.
            if (!self.append(rest[0..start]) or !self.append(" ")) return false;
            const args = rest[start + 4 ..];
            const close = tokens.delimiter(args, ")");
            if (close == args.len) return false;
            const comma = tokens.delimiter(args[0..close], ",");
            const name = trim(args[0..comma]);
            if (name.len <= 2 or !std.mem.startsWith(u8, name, "--") or identifierLength(name) != name.len) return false;
            const saved = self.len;
            if (!self.substitute(document, id, name, depth)) {
                if (self.cycle) |first| {
                    if (first < depth) return false;
                    self.cycle = null;
                }
                self.len = saved;
                if (comma == close or !self.expand(document, id, args[comma + 1 .. close], depth + 1)) return false;
            }
            if (!self.append(" ")) return false;
            rest = args[close + 1 ..];
        }
        return self.append(rest);
    }
};

const fields = @typeInfo(Style).@"struct".field_names;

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

pub const unlayered = std.math.maxInt(u32);
pub const Priority = struct {
    // Presentational hints precede even a zero-specificity rule in the
    // first layer. A tie goes to the incoming declaration.
    const initial: Priority = .{ .layer = 0 };

    layer: u32 = unlayered,
    important: bool = false,
    specificity: u64 = 0,
    order: u64 = 0,

    fn accept(self: *Priority, source: Priority, important: bool) bool {
        var candidate = source;
        candidate.important = important;
        if (!candidate.atLeast(self.*)) return false;
        self.* = candidate;
        return true;
    }

    fn atLeast(self: Priority, previous: Priority) bool {
        if (self.important != previous.important) return self.important;
        // Inline declarations outrank stylesheet rules of equal importance.
        const inline_style = std.math.maxInt(u64);
        if (self.layer != previous.layer and self.specificity != inline_style and previous.specificity != inline_style)
            return if (self.important) self.layer < previous.layer else self.layer > previous.layer;
        if (self.specificity != previous.specificity) return self.specificity > previous.specificity;
        return self.order >= previous.order;
    }
};

pub const Cascade = struct {
    style: Style = .{},
    pending: Pending = @splat(null),
    priorities: [fields.len]Priority = @splat(.initial),

    pub fn apply(self: *Cascade, decl: Declarations, source: Priority) void {
        inline for (fields, 0..) |field, index| {
            const deferred = if (decl.pending) |values| values[index] else null;
            const value = @field(decl.style, field);
            if ((value != null or deferred != null) and self.priorities[index].accept(source, decl.important[index])) {
                self.pending[index] = deferred;
                @field(self.style, field) = value;
            }
        }
    }

    pub fn compute(self: *const Cascade, document: anytype, id: anytype, viewport: f32) Style {
        var result = self.style;
        var previous: ?*const Expression = null;
        var resolved: Style = .{};
        inline for (fields, 0..) |field, index| {
            if (self.pending[index]) |expr| {
                if (previous != expr) {
                    previous = expr;
                    resolved = expr.resolve(document, id, viewport);
                }
                @field(result, field) = @field(resolved, field);
            }
            if (comptime @TypeOf(@field(result, field)) == ?Length) {
                if (@field(result, field)) |length| @field(result, field) = length.computed(viewport);
            }
        }
        if (result.inherit_color == true) result.color = null;
        inline for (.{ "line_height", "basis" }) |field| {
            if (@field(result, field)) |*value| {
                if (value.* == .length) value.length = value.length.computed(viewport);
            }
        }
        inline for (.{ "width", "height" }) |field| {
            const length = &@field(result, field);
            if (length.* != null and length.*.?.unit == .auto) length.* = null;
        }
        return result;
    }
};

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

pub fn parseDeclarations(allocator: Allocator, input: []const u8) !Declarations {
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
        if (variableStart(value) != null or mathTarget(property, value) != null) {
            try result.deferValue(allocator, property, value, important);
        } else if (property == .background_image or property == .background_shorthand) {
            const url = firstUrl(value);
            if (url == null and !eql(value, "none") and (property != .background_shorthand or color(value) == null)) continue;
            const image = try allocator.create(BackgroundImage);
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
        .family => result.set("family", fontFamily(value), important),
        .italic => {
            if (eql(value, "italic") or eql(value, "oblique")) result.set("italic", true, important);
            if (eql(value, "normal")) result.set("italic", false, important);
        },
        .line_height => result.set("line_height", LineHeight.parse(value), important),
        .vertical_align => result.set("vertical_align", keyword(VerticalAlign, value, .{
            .{ "top", .top }, .{ "middle", .middle }, .{ "bottom", .bottom }, .{ "baseline", .baseline },
        }), important),
        .text_align => {
            result.set("text_align", keyword(TextAlign, value, .{
                .{ "left", .left }, .{ "start", .left }, .{ "center", .center }, .{ "right", .right }, .{ "end", .right },
            }), important);
        },
        .border_box => result.set("border_box", keyword(bool, value, .{ .{ "border-box", true }, .{ "content-box", false } }), important),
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
        .white_space => result.set("white_space", keyword(WhiteSpace, value, .{
            .{ "normal", .normal },   .{ "nowrap", .nowrap }, .{ "pre", .pre },        .{ "pre-wrap", .pre_wrap },
            .{ "inherit", .inherit }, .{ "unset", .inherit }, .{ "initial", .normal },
        }), important),
        .wrap_anywhere => result.set("wrap_anywhere", keyword(bool, value, .{ .{ "anywhere", true }, .{ "normal", false }, .{ "break-word", false } }), important),
        .overflow => {
            var parts = Parts{ .remaining = value };
            const x = Overflow.parse(parts.next() orelse return) orelse return;
            const y = if (parts.next()) |part| Overflow.parse(part) orelse return else x;
            if (parts.next() != null) return;
            result.set("overflow_x", x, important);
            result.set("overflow_y", y, important);
        },
        inline .overflow_x, .overflow_y => |prop| result.set(@tagName(prop), Overflow.parse(value), important),
        .ellipsis => result.set("ellipsis", keyword(bool, value, .{ .{ "ellipsis", true }, .{ "clip", false } }), important),
        .inline_container => result.set("inline_container", keyword(bool, value, .{ .{ "inline-size", true }, .{ "size", true }, .{ "normal", false } }), important),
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
            result.set("display", keyword(Display, value, .{
                .{ "none", .none }, .{ "block", .block }, .{ "inline", .inline_box },       .{ "inline-block", .inline_block },
                .{ "grid", .grid }, .{ "flex", .flex },   .{ "inline-flex", .inline_flex }, .{ "inline-table", .inline_table },
            }), important);
        },
        .position => {
            result.set("position", keyword(Position, value, .{
                .{ "absolute", .absolute }, .{ "fixed", .fixed }, .{ "static", .normal }, .{ "relative", .relative }, .{ "sticky", .relative },
            }), important);
        },
        .fill => result.set("fill", paint(value), important),
        inline .opacity, .grow, .shrink => |prop| result.set(@tagName(prop), factor(value), important),
        .clip_path => result.set("clip_path", Inset.parse(value), important),
        .pointer_events => result.set("pointer_events", keyword(bool, value, .{ .{ "none", false }, .{ "auto", true } }), important),
        .visible => result.set("visible", keyword(bool, value, .{ .{ "hidden", false }, .{ "collapse", false }, .{ "visible", true } }), important),
        .list_marker => result.set("list_marker", keyword(bool, value, .{ .{ "none", false }, .{ "disc", true }, .{ "decimal", true } }), important),
        .order => result.set("order", std.fmt.parseInt(i32, value, 10) catch return, important),
        .direction => result.set("direction", keyword(Direction, value, .{ .{ "row", .row }, .{ "column", .column } }), important),
        .wrap => result.set("wrap", keyword(bool, value, .{ .{ "wrap", true }, .{ "nowrap", false } }), important),
        .align_items => result.set("align_items", Align.parse(value), important),
        .align_self => result.set("align_self", if (eql(value, "auto")) .auto else Align.parse(value), important),
        .justify => {
            result.set("justify", keyword(Justify, value, .{
                .{ "start", .start },               .{ "flex-start", .start },          .{ "center", .center },
                .{ "end", .end },                   .{ "flex-end", .end },              .{ "space-between", .space_between },
                .{ "space-around", .space_around }, .{ "space-evenly", .space_evenly },
            }), important);
        },
        .flex => parseFlex(result, value, important),
        inline .gap, .margin, .padding, .margin_inline, .margin_block, .padding_inline, .padding_block => |prop| setLengths(result, prop, value, important),
        inline .margin_left, .margin_right, .margin_top, .margin_bottom => |prop| result.set(@tagName(prop), marginLength(value), important),
        .basis => result.set("basis", FlexBasis.parse(value), important),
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

fn keyword(comptime T: type, value: []const u8, comptime cases: anytype) ?T {
    inline for (cases) |entry| {
        if (eql(value, entry[0])) return entry[1];
    }
    return null;
}

fn factor(value: []const u8) ?f32 {
    const number = std.fmt.parseFloat(f32, value) catch return null;
    return if (std.math.isFinite(number) and number >= 0) @min(number, 1000) else null;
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
    const grow = factor(first) orelse {
        const basis = FlexBasis.parse(first) orelse return;
        if (parts.next() != null) return;
        decl.set("grow", 1, important);
        decl.set("shrink", 1, important);
        decl.set("basis", basis, important);
        return;
    };
    var shrink: f32 = 1;
    var basis: FlexBasis = .{ .length = .{ .value = 0 } };
    if (parts.next()) |second| {
        if (factor(second)) |parsed| {
            shrink = parsed;
            if (parts.next()) |third| basis = FlexBasis.parse(third) orelse return;
        } else {
            basis = FlexBasis.parse(second) orelse return;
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

pub fn paint(value: []const u8) ?u32 {
    if (eql(value, "none")) return 0;
    return color(value);
}

const color = @import("css_color.zig").parse;
