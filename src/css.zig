const math = @import("css_math.zig");
const std = @import("std");
const Allocator = std.mem.Allocator;
const eql = std.ascii.eqlIgnoreCase;
const whitespace = " \t\r\n\x0c";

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
    const pos = selectorEnd(body, "*/");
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

    fn parse(value: []const u8) ?Length {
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
    priority: Priority = .{},

    fn apply(self: *Variable, decl: Declarations, specificity: u64, order: u64, layer: u32) void {
        self.consider(decl.custom, specificity, order, layer);
    }

    fn consider(self: *Variable, items: []const Custom, specificity: u64, order: u64, layer: u32) void {
        for (items) |item| {
            if (!std.mem.eql(u8, item.name, self.name)) continue;
            const priority = Priority{ .specificity = specificity, .order = order, .layer = layer, .important = item.important };
            if (self.value == null or priority.atLeast(self.priority)) {
                self.value = item.value;
                self.priority = priority;
            }
        }
    }
};

// Split at top-level separators, keeping quoted strings and functions intact.
const Parts = struct {
    remaining: []const u8,
    separators: []const u8 = whitespace,

    fn next(self: *Parts) ?[]const u8 {
        const text = std.mem.trimStart(u8, self.remaining, self.separators);
        if (text.len == 0) return null;
        const end = selectorEnd(text, self.separators);
        self.remaining = text[end..];
        return text[0..end];
    }
};

fn variableStart(text: []const u8) ?usize {
    var quote: u8 = 0;
    var escaped = false;
    for (text, 0..) |c, i| {
        if (escaped) {
            escaped = false;
        } else if (c == '\\') {
            escaped = true;
        } else if (quote != 0) {
            if (quote == c) quote = 0;
        } else if (c == '\'' or c == '"') {
            quote = c;
        } else if ((c == 'v' or c == 'V') and (i == 0 or identifierLength(text[i - 1 .. i]) == 0) and std.ascii.startsWithIgnoreCase(text[i..], "var(")) return i;
    }
    return null;
}

// Cache the rules defining custom properties, without copying an inherited
// dictionary onto each descendant. Ranges survive backing array growth.
pub const VariableCache = struct {
    const Range = struct { start: usize, end: usize };
    const Match = struct { items: []const Custom, specificity: u64, order: u64, layer: u32 };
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

        fn apply(self: *Collector, decl: Declarations, specificity: u64, order: u64, layer: u32) void {
            if (decl.custom.len == 0) return;
            self.cache.matches.append(self.allocator, .{ .items = decl.custom, .specificity = specificity, .order = order, .layer = layer }) catch {
                self.failed = true;
            };
        }
    };

    fn lookup(self: *VariableCache, document: anytype, id: u32, viewport: f32, query: *Variable) void {
        const range = self.ranges.get(id) orelse blk: {
            const start = self.matches.items.len;
            var collector = Collector{ .cache = self, .allocator = document.allocator };
            collect(document, id, viewport, &collector);
            const span = Range{ .start = start, .end = self.matches.items.len };
            if (!collector.failed) {
                self.ranges.put(document.allocator, id, span) catch {
                    collector.failed = true;
                };
            }
            if (collector.failed) {
                self.matches.shrinkRetainingCapacity(start);
                return collect(document, id, viewport, query);
            }
            break :blk span;
        };
        for (self.matches.items[range.start..range.end]) |match|
            query.consider(match.items, match.specificity, match.order, match.layer);
    }

    fn collect(document: anytype, id: u32, viewport: f32, target: anytype) void {
        for (document.styles.items, 0..) |key, order| {
            const style = document.get(key);
            if (style.style_active) style.sheet.apply(document, id, order, viewport, target);
        }
        target.apply(document.get(id).inline_style, std.math.maxInt(u64), 0, unlayered);
    }
};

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
                VariableCache.collect(document, index, self.viewport, &query);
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
            const close = selectorEnd(args, ")");
            if (close == args.len) return false;
            const comma = selectorEnd(args[0..close], ",");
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
        for (property.targets()) |field| {
            const i = @backingInt(field);
            if (!important and self.important[i]) continue;
            self.pending.?[i] = expression;
            switch (field) {
                inline else => |target| @field(self.style, @tagName(target)) = null,
            }
            self.important[i] = important;
        }
    }

    fn empty(self: Declarations) bool {
        if (self.custom.len != 0 or self.pending != null) return false;
        inline for (fields) |name| {
            if (@field(self.style, name) != null) return false;
        }
        return true;
    }
};

const unlayered = std.math.maxInt(u32);
const Priority = struct {
    hint: bool = false,
    layer: u32 = unlayered,
    important: bool = false,
    specificity: u64 = 0,
    order: u64 = 0,

    fn atLeast(self: Priority, previous: Priority) bool {
        if (self.hint != previous.hint) return previous.hint;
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
    priorities: [fields.len]Priority = @splat(.{ .hint = true }),

    fn apply(self: *Cascade, decl: Declarations, specificity: u64, order: u64, layer: u32) void {
        inline for (fields, 0..) |field, index| {
            const deferred = if (decl.pending) |values| values[index] else null;
            if (deferred != null or @field(decl.style, field) != null) {
                const priority: Priority = .{ .layer = layer, .important = decl.important[index], .specificity = specificity, .order = order };
                if ((@field(self.style, field) == null and self.pending[index] == null) or priority.atLeast(self.priorities[index])) {
                    self.pending[index] = deferred;
                    @field(self.style, field) = @field(decl.style, field);
                    self.priorities[index] = priority;
                }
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
        if (result.line_height) |*line| {
            if (line.* == .length) line.length = line.length.computed(viewport);
        }
        if (result.basis) |*basis| {
            if (basis.* == .length) basis.length = basis.length.computed(viewport);
        }
        if (result.width) |w| if (w.unit == .auto) {
            result.width = null;
        };
        if (result.height) |h| if (h.unit == .auto) {
            result.height = null;
        };
        return result;
    }

    pub fn applyInline(self: *Cascade, decl: Declarations) void {
        self.apply(decl, std.math.maxInt(u64), 0, unlayered);
    }
};

const AttributeTest = struct {
    name: []const u8,
    operator: enum { present, equal, prefix, suffix, contains, word, language } = .present,
    value: []const u8 = "",

    fn parse(input: []const u8) ?AttributeTest {
        const text = trim(input);
        const length = identifierLength(text);
        if (length == 0) return null;
        var attr: AttributeTest = .{ .name = text[0..length] };
        var rest = trim(text[length..]);
        if (rest.len == 0) return attr;
        attr.operator = switch (rest[0]) {
            '=' => .equal,
            '^' => .prefix,
            '$' => .suffix,
            '*' => .contains,
            '~' => .word,
            '|' => .language,
            else => return null,
        };
        if (attr.operator != .equal) rest = rest[1..];
        if (rest.len == 0 or rest[0] != '=') return null;
        const value = trim(rest[1..]);
        if (value.len == 0) return null;
        if (value[0] == '"' or value[0] == '\'') {
            if (value.len < 2 or std.mem.indexOfScalar(u8, value[1..], value[0]) != value.len - 2) return null;
            attr.value = value[1 .. value.len - 1];
        } else {
            if (identifierLength(value) != value.len) return null;
            attr.value = value;
        }
        return attr;
    }

    fn matches(self: AttributeTest, node: anytype) bool {
        const actual = node.getAttribute(self.name) orelse return false;
        const value = self.value;
        return switch (self.operator) {
            .present => true,
            .equal => std.mem.eql(u8, actual, value),
            .prefix => value.len != 0 and std.mem.startsWith(u8, actual, value),
            .suffix => value.len != 0 and std.mem.endsWith(u8, actual, value),
            .contains => value.len != 0 and std.mem.indexOf(u8, actual, value) != null,
            .word => hasClass(actual, value),
            .language => std.mem.startsWith(u8, actual, value) and (actual.len == value.len or actual[value.len] == '-'),
        };
    }
};

const Test = union(enum) { alternatives: struct { selectors: []const Selector, negate: bool }, attribute: AttributeTest, tag: []const u8, class: []const u8, id: []const u8, root, link };
const Term = struct {
    tests: []const Test,
    relation: enum { start, descendant, child, sibling, adjacent },

    fn matches(self: Term, document: anytype, id: anytype) bool {
        const node = document.get(id);
        if (node.name.len == 0) return false;
        for (self.tests) |item| {
            const match = switch (item) {
                .alternatives => |list| for (list.selectors) |selector| {
                    if (selector.matches(document, id)) break !list.negate;
                } else list.negate,
                .attribute => |test_value| test_value.matches(node),
                .tag => |value| eql(node.name, value),
                .class => |value| hasClass(node.class, value),
                .id => |value| std.mem.eql(u8, node.id, value),
                .root => eql(node.name, "html") and node.parent != null,
                .link => (eql(node.name, "a") or eql(node.name, "area")) and node.getAttribute("href") != null,
            };
            if (!match) return false;
        }
        return true;
    }
};

pub const Selector = struct {
    terms: []const Term,
    specificity: u64,

    pub fn matches(self: Selector, document: anytype, id: anytype) bool {
        var end = self.terms.len;
        var ancestor: ?@TypeOf(id) = id;
        while (end > 0) {
            var start = end - 1;
            while (self.terms[start].relation == .child or self.terms[start].relation == .adjacent) start -= 1;
            const siblings = end != self.terms.len and self.terms[end].relation == .sibling;
            const anchored = end == self.terms.len;
            while (ancestor) |candidate| {
                if (self.matchChain(document, candidate, start, end)) |leftmost| {
                    const node = document.get(leftmost);
                    ancestor = if (self.terms[start].relation == .sibling) node.previous_element else node.parent;
                    break;
                }
                if (anchored) return false;
                const node = document.get(candidate);
                ancestor = if (siblings) node.previous_element else node.parent;
            } else return false;
            end = start;
        }
        return true;
    }

    fn matchChain(self: Selector, document: anytype, id: anytype, start: usize, end: usize) ?@TypeOf(id) {
        var node_id = id;
        var index = end;
        while (index > start) {
            index -= 1;
            const node = document.get(node_id);
            if (!self.terms[index].matches(document, node_id)) return null;
            if (index == start) return node_id;
            node_id = (if (self.terms[index].relation == .adjacent) node.previous_element else node.parent) orelse return null;
        }
        unreachable;
    }
};

// Screen media matching shared by linked and embedded sheets. Preserve
// the previous behavior for media features we do not yet understand.
pub fn screenMedia(value: []const u8, width: f32) bool {
    var alternatives = Parts{ .remaining = value, .separators = "," };
    while (alternatives.next()) |part| {
        var query = trim(part);
        const negate = Media.consumeWord(&query, "not");
        if (Media.consumeWord(&query, "print") or Media.consumeWord(&query, "speech")) {
            if (negate) return true;
            continue;
        }
        const bounds = Media.parseConditions(query) orelse return true;
        if (bounds.matches(width) != negate) return true;
    }
    return trim(value).len == 0;
}

const Media = struct {
    min: f32 = 0,
    max: f32 = std.math.inf(f32),
    min_inclusive: bool = true,
    max_inclusive: bool = true,

    fn matches(self: Media, width: f32) bool {
        return (width > self.min or (self.min_inclusive and width == self.min)) and
            (width < self.max or (self.max_inclusive and width == self.max));
    }

    fn intersect(self: Media, other: Media) Media {
        return .{
            .min = @max(self.min, other.min),
            .max = @min(self.max, other.max),
            .min_inclusive = if (self.min == other.min)
                self.min_inclusive and other.min_inclusive
            else if (self.min > other.min) self.min_inclusive else other.min_inclusive,
            .max_inclusive = if (self.max == other.max)
                self.max_inclusive and other.max_inclusive
            else if (self.max < other.max) self.max_inclusive else other.max_inclusive,
        };
    }

    fn parse(prelude: []const u8) ?Media {
        if (!std.ascii.startsWithIgnoreCase(prelude, "@media")) return null;
        return parseConditions(trim(prelude["@media".len..]));
    }

    fn parseContainer(raw: []const u8) ?Media {
        var query = raw;
        const negate = consumeWord(&query, "not");
        if (query.len == 0 or query[0] != '(') return null;
        const bounds = parseConditions(query) orelse return null;
        if (!negate) return bounds;
        // A single half-open range has a representable complement.
        if (bounds.max == std.math.inf(f32)) return .{ .max = bounds.min, .max_inclusive = !bounds.min_inclusive };
        if (bounds.min == 0 and bounds.min_inclusive) return .{ .min = bounds.max, .min_inclusive = !bounds.max_inclusive };
        return null;
    }

    fn parseConditions(raw: []const u8) ?Media {
        var query = raw;
        const only = consumeWord(&query, "only");
        if (consumeWord(&query, "screen") or consumeWord(&query, "all")) {
            if (query.len == 0) return .{};
            if (!consumeWord(&query, "and")) return null;
        } else if (only) return null;
        var combined: Media = .{};
        while (query.len > 0 and query[0] == '(') {
            const args = query[1..];
            const close = selectorEnd(args, ")");
            if (close == args.len) return null;
            combined = combined.intersect(parseFeature(trim(args[0..close])) orelse return null);
            query = trim(args[close + 1 ..]);
            if (query.len == 0) return combined;
            if (!consumeWord(&query, "and")) return null;
        }
        return null;
    }

    fn consumeWord(input: *[]const u8, word: []const u8) bool {
        if (!std.ascii.startsWithIgnoreCase(input.*, word)) return false;
        if (input.len > word.len and !std.ascii.isWhitespace(input.*[word.len])) return false;
        input.* = trim(input.*[word.len..]);
        return true;
    }

    fn parseFeature(condition: []const u8) ?Media {
        const operator_start = std.mem.indexOfAny(u8, condition, ":<>=") orelse return null;
        const feature = trim(condition[0..operator_start]);
        var operator_end = operator_start + 1;
        if (operator_end < condition.len and condition[operator_end] == '=') operator_end += 1;
        const operator = condition[operator_start..operator_end];
        const length = Length.parse(trim(condition[operator_end..])) orelse return null;
        if (length.unit == .percent or length.unit == .vw) return null;
        const amount = length.resolve(16, 16);
        if (eql(operator, ":")) {
            if (eql(feature, "min-width")) return .{ .min = amount };
            if (eql(feature, "max-width")) return .{ .max = amount };
            return if (eql(feature, "width")) .{ .min = amount, .max = amount } else null;
        }
        if (!eql(feature, "width")) return null;
        if (eql(operator, "<")) return .{ .max = amount, .max_inclusive = false };
        if (eql(operator, "<=")) return .{ .max = amount };
        if (eql(operator, ">")) return .{ .min = amount, .min_inclusive = false };
        if (eql(operator, ">=")) return .{ .min = amount };
        if (eql(operator, "=")) return .{ .min = amount, .max = amount };
        return null;
    }
};

const Layer = struct {
    name: []const u8,
    order: u32,
};
const Rule = struct {
    layer: ?usize,
    selector: Selector,
    declarations: usize,
    media: Media,
    container: ?Media,
    next: ?usize = null,
};

pub const Sheet = struct {
    layers: []Layer = &.{},
    rules: []const Rule = &.{},
    declarations: []const Declarations = &.{},
    ids: std.StringHashMapUnmanaged(usize) = .empty,
    classes: std.StringHashMapUnmanaged(usize) = .empty,
    tags: std.StringHashMapUnmanaged(usize) = .empty,
    universal: ?usize = null,

    pub fn apply(self: *const Sheet, document: anytype, id: anytype, order: usize, viewport: f32, cascade: anytype) void {
        const node = document.get(id);
        if (node.id.len != 0) self.applyChain(self.ids.get(node.id), document, id, order, viewport, cascade);
        var classes = std.mem.tokenizeAny(u8, node.class, whitespace);
        while (classes.next()) |class| self.applyChain(self.classes.get(class), document, id, order, viewport, cascade);
        self.applyChain(self.tags.get(node.name), document, id, order, viewport, cascade);
        self.applyChain(self.universal, document, id, order, viewport, cascade);
    }

    fn applyChain(self: *const Sheet, first: ?usize, document: anytype, id: anytype, order: usize, viewport: f32, cascade: anytype) void {
        var next = first;
        while (next) |index| {
            const rule = self.rules[index];
            next = rule.next;
            if (rule.container) |condition| {
                const width = document.containerWidth(id) orelse continue;
                if (!condition.matches(width)) continue;
            }
            if (rule.media.matches(viewport) and rule.selector.matches(document, id)) {
                const source_order = (@as(u64, order) << 32) | index;
                const layer = if (rule.layer) |index_in_sheet| self.layers[index_in_sheet].order else unlayered;
                cascade.apply(self.declarations[rule.declarations], rule.selector.specificity, source_order, layer);
            }
        }
    }

    fn addRules(self: *Sheet, allocator: Allocator, rules: *std.ArrayList(Rule), declarations: *std.ArrayList(Declarations), prelude: []const u8, decl: Declarations, media: Media, container: ?Media, layer: ?usize) !void {
        const group = declarations.items.len;
        const first_rule = rules.items.len;
        var selectors: SelectorParts = .{ .remaining = prelude };
        while (selectors.next()) |part| {
            const selector = try parseSelector(allocator, part) orelse continue;
            const next = try self.addToIndex(allocator, selector, rules.items.len);
            try rules.append(allocator, .{ .layer = layer, .selector = selector, .declarations = group, .media = media, .container = container, .next = next });
        }
        if (rules.items.len != first_rule) try declarations.append(allocator, decl);
    }

    fn addToIndex(self: *Sheet, allocator: Allocator, selector: Selector, rule: usize) !?usize {
        const tests = selector.terms[selector.terms.len - 1].tests;
        for (tests) |item| switch (item) {
            .id => |name| return if (try self.ids.fetchPut(allocator, name, rule)) |previous| previous.value else null,
            else => {},
        };
        for (tests) |item| switch (item) {
            .class => |name| return if (try self.classes.fetchPut(allocator, name, rule)) |previous| previous.value else null,
            else => {},
        };
        for (tests) |item| switch (item) {
            .tag => |name| return if (try self.tags.fetchPut(allocator, name, rule)) |previous| previous.value else null,
            else => {},
        };
        const previous = self.universal;
        self.universal = rule;
        return previous;
    }
};

fn hasClass(list: []const u8, name: []const u8) bool {
    var tokens = std.mem.tokenizeAny(u8, list, whitespace);
    while (tokens.next()) |token| if (std.mem.eql(u8, token, name)) return true;
    return false;
}

fn trim(value: []const u8) []const u8 {
    return std.mem.trim(u8, value, whitespace);
}

fn identifierLength(input: []const u8) usize {
    for (input, 0..) |c, i| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c < 128) return i;
    }
    return input.len;
}

// Quoted attribute values can contain commas, whitespace and combinators.
fn selectorEnd(text: []const u8, separators: []const u8) usize {
    var quote: u8 = 0;
    var bracket = false;
    var depth: usize = 0;
    var escaped = false;
    for (text, 0..) |c, i| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (c == '\\') {
            escaped = true;
            continue;
        }
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else if (bracket) {
            if (c == '"' or c == '\'') quote = c;
            if (c == ']') bracket = false;
        } else if (c == '[') {
            bracket = true;
        } else if (c == '(') {
            depth += 1;
        } else if (c == ')' and depth > 0) {
            depth -= 1;
        } else if (depth == 0 and std.mem.indexOfScalar(u8, separators, c) != null) return i;
    }
    return text.len;
}

const SelectorParts = struct {
    remaining: ?[]const u8,

    fn next(self: *SelectorParts) ?[]const u8 {
        const text = self.remaining orelse return null;
        const end = selectorEnd(text, ",");
        self.remaining = if (end == text.len) null else text[end + 1 ..];
        return text[0..end];
    }
};

// DOM queries reject the entire list on syntax errors. The arena owns parsed
// terms and the input must remain available for the duration of the query.
pub fn parseQuery(arena: Allocator, input: []const u8) ![]const Selector {
    var result: std.ArrayList(Selector) = .empty;
    var parts: SelectorParts = .{ .remaining = input };
    while (parts.next()) |part| {
        try result.append(arena, try parseSelector(arena, part) orelse return error.InvalidSelector);
    }
    return result.items;
}

fn parseSelector(allocator: Allocator, value: []const u8) !?Selector {
    return parseSelectorInner(allocator, value, 0);
}

// Bound nested functional selectors. :not() requires a valid selector list,
// while :where() and :is() discard invalid alternatives.
fn parseSelectorInner(allocator: Allocator, value: []const u8, depth: u8) Allocator.Error!?Selector {
    var terms: std.ArrayList(Term) = .empty;
    defer terms.deinit(allocator);
    var tests: std.ArrayList(Test) = .empty;
    defer tests.deinit(allocator);
    var specificity: u64 = 0;
    var rest = trim(value);
    var relation: @FieldType(Term, "relation") = .start;
    while (rest.len != 0) {
        tests.clearRetainingCapacity();
        const split = selectorEnd(rest, whitespace ++ ">~+");
        var compound = rest[0..split];
        if (compound.len == 0) return null;
        if (compound[0] == '*') compound = compound[1..];
        while (compound.len > 0) {
            const character = compound[0];
            if (character == '[') {
                var quote: u8 = 0;
                const close = for (compound[1..], 1..) |c, i| {
                    if (quote != 0) {
                        if (c == quote) quote = 0;
                    } else if (c == '"' or c == '\'') {
                        quote = c;
                    } else if (c == ']') break i;
                } else return null;
                const attribute = AttributeTest.parse(compound[1..close]) orelse return null;
                specificity += 1 << 20;
                try tests.append(allocator, .{ .attribute = attribute });
                compound = compound[close + 1 ..];
                continue;
            }
            const prefix: usize = if (character == '.' or character == '#' or character == ':') 1 else 0;
            if (prefix == 0 and compound.ptr != rest.ptr) return null;
            var end = prefix + identifierLength(compound[prefix..]);
            var name = compound[prefix..end];
            if (end < compound.len and compound[end] == '\\') {
                var decoded: std.ArrayList(u8) = .empty;
                try decoded.appendSlice(allocator, name);
                while (end < compound.len and compound[end] == '\\') {
                    if (end + 1 >= compound.len or !std.ascii.isPunctuation(compound[end + 1])) return null;
                    end += 1;
                    const next = end + 1 + identifierLength(compound[end + 1 ..]);
                    try decoded.appendSlice(allocator, compound[end..next]);
                    end = next;
                }
                name = decoded.items;
            }
            if (end == prefix) return null;
            switch (character) {
                '#' => {
                    specificity += 1 << 40;
                    try tests.append(allocator, .{ .id = name });
                },
                '.' => {
                    specificity += 1 << 20;
                    try tests.append(allocator, .{ .class = name });
                },
                ':' => {
                    const negate = eql(name, "not");
                    if (depth < 3 and (negate or eql(name, "is") or eql(name, "where")) and end < compound.len and compound[end] == '(') {
                        const args = compound[end + 1 ..];
                        const close = selectorEnd(args, ")");
                        if (close == args.len) return null;
                        var parts = SelectorParts{ .remaining = args[0..close] };
                        var alternatives: std.ArrayList(Selector) = .empty;
                        var strongest: u64 = 0;
                        while (parts.next()) |part| {
                            const arg = try parseSelectorInner(allocator, part, depth + 1) orelse {
                                if (negate) return null;
                                continue;
                            };
                            strongest = @max(strongest, arg.specificity);
                            try alternatives.append(allocator, arg);
                        }
                        if (alternatives.items.len == 0) return null;
                        if (!eql(name, "where")) specificity += strongest;
                        try tests.append(allocator, .{ .alternatives = .{ .selectors = alternatives.items, .negate = negate } });
                        compound = args[close + 1 ..];
                        continue;
                    }
                    // Stardust exposes no visited history to the page.
                    const pseudo: Test = if (eql(name, "root")) .root else if (eql(name, "link") or eql(name, "any-link")) .link else return null;
                    specificity += 1 << 20;
                    try tests.append(allocator, pseudo);
                },
                else => {
                    specificity += 1;
                    const lowercase = try allocator.alloc(u8, name.len);
                    try tests.append(allocator, .{ .tag = std.ascii.lowerString(lowercase, name) });
                },
            }
            compound = compound[end..];
        }
        try terms.append(allocator, .{ .tests = try allocator.dupe(Test, tests.items), .relation = relation });
        rest = trim(rest[split..]);
        if (rest.len == 0) break;
        relation = .descendant;
        if (rest[0] == '>' or rest[0] == '~' or rest[0] == '+') {
            relation = switch (rest[0]) {
                '>' => .child,
                '~' => .sibling,
                else => .adjacent,
            };
            rest = trim(rest[1..]);
            if (rest.len == 0) return null;
        }
    }
    if (terms.items.len == 0) return null;
    return .{ .terms = try terms.toOwnedSlice(allocator), .specificity = specificity };
}

// Find the declaration prefix before a nested rule. Strings and function
// arguments can contain semicolons or braces, for example in a data URL.
fn declarationEnd(body: []const u8) usize {
    var end: usize = 0;
    var quote: u8 = 0;
    var depth: usize = 0;
    var escaped = false;
    for (body, 0..) |c, i| {
        if (escaped) {
            escaped = false;
        } else if (c == '\\') {
            escaped = true;
        } else if (quote != 0) {
            if (c == quote) quote = 0;
        } else switch (c) {
            '\'', '"' => quote = c,
            '(' => depth += 1,
            ')' => depth -|= 1,
            ';' => if (depth == 0) {
                end = i + 1;
            },
            '{' => if (depth == 0) return end,
            else => {},
        }
    }
    return body.len;
}

// A single parent can be substituted directly. Parent lists require :is()
// specificity, so leave those nested rules unsupported until :is() is parsed.
fn nestedSelectors(allocator: Allocator, parent: []const u8, children: []const u8, budget: *usize) !?[]const u8 {
    if (selectorEnd(parent, ",") != parent.len) return null;
    var parts = SelectorParts{ .remaining = children };
    var expanded: std.ArrayList(u8) = .empty;
    while (parts.next()) |raw| {
        const child = trim(raw);
        if (child.len == 0) return null;
        const explicit = child[0] == '&';
        const rest = if (explicit) child[1..] else child;
        if (std.mem.indexOfScalar(u8, rest, '&') != null) return null;
        if (explicit and rest.len != 0 and identifierLength(rest) != 0) return null;
        const size = parent.len + rest.len + 2;
        if (size > budget.*) return null;
        budget.* -= size;
        if (expanded.items.len != 0) try expanded.append(allocator, ',');
        try expanded.appendSlice(allocator, parent);
        if (!explicit) try expanded.append(allocator, ' ');
        try expanded.appendSlice(allocator, rest);
    }
    return expanded.items;
}

pub fn parse(allocator: Allocator, input: []const u8) !Sheet {
    if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
    var cleaned: std.ArrayList(u8) = .empty;
    var remaining = input;
    while (std.mem.indexOf(u8, remaining, "/*")) |offset| {
        try cleaned.appendSlice(allocator, remaining[0..offset]);
        try cleaned.append(allocator, ' ');
        remaining = remaining[offset + 2 ..];
        const end = std.mem.indexOf(u8, remaining, "*/") orelse {
            remaining = "";
            break;
        };
        remaining = remaining[end + 2 ..];
    }
    try cleaned.appendSlice(allocator, remaining);

    var sheet: Sheet = .{};
    var rules: std.ArrayList(Rule) = .empty;
    var declarations: std.ArrayList(Declarations) = .empty;
    var layers: std.ArrayList(Layer) = .empty;
    const Source = struct {
        remaining: []const u8,
        media: Media,
        container: ?Media = null,
        layer: ?usize = null,
        parent: ?[]const u8 = null,
    };
    // Bound the space spent expanding parent selectors on untrusted CSS.
    var expansion_budget = input.len *| 4;
    var suspended: std.ArrayList(Source) = .empty;
    defer suspended.deinit(allocator);
    var source: Source = .{ .remaining = trim(cleaned.items), .media = .{} };
    while (true) {
        if (source.parent) |parent| {
            const split = declarationEnd(source.remaining);
            if (split != 0) {
                const decl = try parseDeclarations(allocator, source.remaining[0..split]);
                source.remaining = trim(source.remaining[split..]);
                if (!decl.empty()) try sheet.addRules(allocator, &rules, &declarations, parent, decl, source.media, source.container, source.layer);
            }
        }
        // Escaped braces in utility selectors do not open rules.
        const start = selectorEnd(source.remaining, "{");
        const prelude = trim(source.remaining[0..start]);
        const at_rule = std.mem.startsWith(u8, prelude, "@");
        if (at_rule) {
            if (std.mem.indexOfScalar(u8, source.remaining[0..start], ';')) |semicolon| {
                const statement = trim(source.remaining[0..semicolon]);
                if (source.layer == null and std.ascii.startsWithIgnoreCase(statement, "@layer ")) {
                    var names = std.mem.splitScalar(u8, statement[7..], ',');
                    while (names.next()) |token| {
                        const name = trim(token);
                        if (name.len != 0 and identifierLength(name) == name.len)
                            try layers.append(allocator, .{ .name = name, .order = @intCast(layers.items.len) });
                    }
                }
                source.remaining = trim(source.remaining[semicolon + 1 ..]);
                continue;
            }
        }
        if (start == source.remaining.len) {
            source = suspended.pop() orelse break;
            continue;
        }
        const end = cssBlockEnd(source.remaining, start + 1) orelse {
            source = suspended.pop() orelse break;
            continue;
        };
        const body = source.remaining[start + 1 .. end];
        source.remaining = trim(source.remaining[end + 1 ..]);
        if (at_rule) {
            if (Media.parse(prelude)) |media| {
                try suspended.append(allocator, source);
                source = .{ .remaining = trim(body), .media = source.media.intersect(media), .container = source.container, .layer = source.layer, .parent = source.parent };
            } else if (std.ascii.startsWithIgnoreCase(prelude, "@container")) {
                const query = trim(prelude["@container".len..]);
                const constraint = Media.parseContainer(query) orelse continue;
                try suspended.append(allocator, source);
                source.remaining = trim(body);
                source.container = if (source.container) |outer| outer.intersect(constraint) else constraint;
            } else if (source.parent == null and source.layer == null and (eql(prelude, "@layer") or std.ascii.startsWithIgnoreCase(prelude, "@layer "))) {
                const name = trim(prelude[6..]);
                if (identifierLength(name) != name.len) continue;
                try suspended.append(allocator, source);
                source = .{ .remaining = trim(body), .media = source.media, .container = source.container, .layer = layers.items.len };
                try layers.append(allocator, .{ .name = name, .order = @intCast(layers.items.len) });
            }
            continue;
        }
        const selectors = if (source.parent) |parent|
            try nestedSelectors(allocator, parent, prelude, &expansion_budget) orelse continue
        else
            prelude;
        // In a style block, declarations and nested rules can alternate.
        try suspended.append(allocator, source);
        source = .{ .remaining = trim(body), .media = source.media, .container = source.container, .layer = source.layer, .parent = selectors };
    }
    sheet.layers = try layers.toOwnedSlice(allocator);
    sheet.rules = try rules.toOwnedSlice(allocator);
    sheet.declarations = try declarations.toOwnedSlice(allocator);
    return sheet;
}

fn stripImportant(value: *[]const u8) bool {
    const bang = std.mem.lastIndexOfScalar(u8, value.*, '!') orelse return false;
    if (!eql(trim(value.*[bang + 1 ..]), "important")) return false;
    value.* = trim(value.*[0..bang]);
    return true;
}

const Field = std.meta.FieldEnum(Style);

const Property = enum {
    width,
    height,
    color,
    background,
    background_image,
    background_size,
    background_shorthand,
    border_color,
    border_width,
    border,
    family,
    italic,
    line_height,
    text_align,
    vertical_align,
    border_box,
    radius,
    min_width,
    max_width,
    size,
    bold,
    underline,
    white_space,
    wrap_anywhere,
    overflow,
    overflow_x,
    overflow_y,
    ellipsis,
    display,
    inline_container,
    grid_columns,
    grid_column,
    grid_row,
    grid_start,
    position,
    fill,
    visible,
    opacity,
    clip_path,
    pointer_events,
    list_marker,
    order,
    direction,
    wrap,
    justify,
    align_items,
    align_self,
    flex,
    gap,
    margin,
    padding,
    margin_inline,
    margin_block,
    padding_inline,
    padding_block,
    margin_left,
    margin_right,
    margin_top,
    margin_bottom,
    padding_left,
    padding_right,
    padding_top,
    padding_bottom,
    column_gap,
    row_gap,
    top,
    right,
    left,
    basis,
    grow,
    shrink,

    fn targets(self: Property) []const Field {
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

    fn parse(name: []const u8) ?Property {
        const names = std.StaticStringMap(Property).initComptime(.{
            .{ "align-items", .align_items },
            .{ "align-self", .align_self },
            .{ "background", .background_shorthand },
            .{ "background-image", .background_image },
            .{ "background-size", .background_size },
            .{ "background-color", .background },
            .{ "block-size", .height },
            .{ "border", .border },
            .{ "border-color", .border_color },
            .{ "border-radius", .radius },
            .{ "border-width", .border_width },
            .{ "box-sizing", .border_box },
            .{ "color", .color },
            .{ "column-gap", .column_gap },
            .{ "display", .display },
            .{ "container-type", .inline_container },
            .{ "grid-template-columns", .grid_columns },
            .{ "grid-column", .grid_column },
            .{ "grid-row-start", .grid_row },
            .{ "grid-column-start", .grid_start },
            .{ "fill", .fill },
            .{ "flex", .flex },
            .{ "flex-basis", .basis },
            .{ "flex-direction", .direction },
            .{ "flex-grow", .grow },
            .{ "flex-shrink", .shrink },
            .{ "flex-wrap", .wrap },
            .{ "font-family", .family },
            .{ "font-size", .size },
            .{ "font-style", .italic },
            .{ "font-weight", .bold },
            .{ "gap", .gap },
            .{ "height", .height },
            .{ "inline-size", .width },
            .{ "justify-content", .justify },
            .{ "left", .left },
            .{ "line-height", .line_height },
            .{ "list-style", .list_marker },
            .{ "list-style-type", .list_marker },
            .{ "margin", .margin },
            .{ "margin-block", .margin_block },
            .{ "margin-block-end", .margin_bottom },
            .{ "margin-block-start", .margin_top },
            .{ "margin-bottom", .margin_bottom },
            .{ "margin-inline", .margin_inline },
            .{ "margin-inline-end", .margin_right },
            .{ "margin-inline-start", .margin_left },
            .{ "margin-left", .margin_left },
            .{ "margin-right", .margin_right },
            .{ "margin-top", .margin_top },
            .{ "max-inline-size", .max_width },
            .{ "max-width", .max_width },
            .{ "min-inline-size", .min_width },
            .{ "min-width", .min_width },
            .{ "order", .order },
            .{ "overflow", .overflow },
            .{ "overflow-wrap", .wrap_anywhere },
            .{ "overflow-x", .overflow_x },
            .{ "overflow-y", .overflow_y },
            .{ "padding", .padding },
            .{ "padding-block", .padding_block },
            .{ "padding-block-end", .padding_bottom },
            .{ "padding-block-start", .padding_top },
            .{ "padding-bottom", .padding_bottom },
            .{ "padding-inline", .padding_inline },
            .{ "padding-inline-end", .padding_right },
            .{ "padding-inline-start", .padding_left },
            .{ "padding-left", .padding_left },
            .{ "padding-right", .padding_right },
            .{ "padding-top", .padding_top },
            .{ "position", .position },
            .{ "right", .right },
            .{ "row-gap", .row_gap },
            .{ "text-align", .text_align },
            .{ "text-decoration", .underline },
            .{ "text-decoration-line", .underline },
            .{ "text-overflow", .ellipsis },
            .{ "top", .top },
            .{ "vertical-align", .vertical_align },
            .{ "visibility", .visible },
            .{ "opacity", .opacity },
            .{ "pointer-events", .pointer_events },
            .{ "clip-path", .clip_path },
            .{ "white-space", .white_space },
            .{ "width", .width },
            .{ "word-wrap", .wrap_anywhere },
        });
        var lower: [32]u8 = undefined;
        if (name.len > lower.len) return null;
        return names.get(std.ascii.lowerString(&lower, name));
    }
};

// Only literal URLs from the stylesheet can outlive the substitution buffer.
fn firstUrl(value: []const u8) ?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(value, "url(")) return null;
    const args = value[4..];
    const end = selectorEnd(args, ")");
    if (end == args.len) return null;
    const raw = trim(args[0..end]);
    if (raw.len >= 2 and (raw[0] == '\'' or raw[0] == '"') and raw[raw.len - 1] == raw[0]) return raw[1 .. raw.len - 1];
    return raw;
}

fn mathTarget(property: Property, value: []const u8) ?Field {
    if (!math.recognized(value)) return null;
    // Resolve single longhands here. Shorthands still parse each component.
    const targets = property.targets();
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
        const property = Property.parse(name) orelse continue;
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
        .width => result.set("width", sizeValue(value), important),
        .height => result.set("height", sizeValue(value), important),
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
        .background_size => result.set("background_size", sizeValue(value), important),
        .border_color => result.set("border_color", color(value), important),
        .border_width => result.set("border_width", Length.parse(value), important),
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
        .border_box => {
            if (eql(value, "border-box")) result.set("border_box", true, important);
            if (eql(value, "content-box")) result.set("border_box", false, important);
        },
        .radius => result.set("radius", Length.parse(value), important),
        .min_width => result.set("min_width", if (eql(value, "auto")) .{ .value = 0, .unit = .auto } else Length.parse(value), important),
        .max_width => result.set("max_width", if (eql(value, "none")) .{ .value = 0, .unit = .auto } else Length.parse(value), important),
        .size => result.set("size", Length.parse(value), important),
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
        .wrap_anywhere => {
            if (eql(value, "anywhere")) result.set("wrap_anywhere", true, important);
            if (eql(value, "normal") or eql(value, "break-word")) result.set("wrap_anywhere", false, important);
        },
        .overflow => {
            var parts = Parts{ .remaining = value };
            const x = Overflow.parse(parts.next() orelse return) orelse return;
            const y = if (parts.next()) |part| Overflow.parse(part) orelse return else x;
            if (parts.next() != null) return;
            result.set("overflow_x", x, important);
            result.set("overflow_y", y, important);
        },
        .overflow_x => result.set("overflow_x", Overflow.parse(value), important),
        .overflow_y => result.set("overflow_y", Overflow.parse(value), important),
        .ellipsis => {
            if (eql(value, "ellipsis")) result.set("ellipsis", true, important);
            if (eql(value, "clip")) result.set("ellipsis", false, important);
        },
        .inline_container => {
            if (eql(value, "inline-size") or eql(value, "size")) result.set("inline_container", true, important);
            if (eql(value, "normal")) result.set("inline_container", false, important);
        },
        .grid_columns => result.set("grid_columns", trackCount(value), important),
        .grid_row => result.set("grid_row", if (eql(value, "auto")) 0 else positiveIndex(value), important),
        .grid_start => result.set("grid_start", if (eql(value, "auto")) 0 else positiveIndex(value), important),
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
        .opacity => result.set("opacity", factor(value), important),
        .clip_path => result.set("clip_path", Inset.parse(value), important),
        .pointer_events => {
            if (eql(value, "none")) result.set("pointer_events", false, important);
            if (eql(value, "auto")) result.set("pointer_events", true, important);
        },
        .visible => {
            if (eql(value, "hidden") or eql(value, "collapse")) result.set("visible", false, important);
            if (eql(value, "visible")) result.set("visible", true, important);
        },
        .list_marker => {
            if (eql(value, "none")) result.set("list_marker", false, important);
            if (eql(value, "disc") or eql(value, "decimal")) result.set("list_marker", true, important);
        },
        .order => result.set("order", std.fmt.parseInt(i32, value, 10) catch return, important),
        .direction => result.set("direction", keyword(Direction, value, .{ .{ "row", .row }, .{ "column", .column } }), important),
        .wrap => {
            if (eql(value, "wrap")) result.set("wrap", true, important);
            if (eql(value, "nowrap")) result.set("wrap", false, important);
        },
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
        .gap => {
            var parts = Parts{ .remaining = value };
            const rows = Length.parse(parts.next() orelse return) orelse return;
            const columns = if (parts.next()) |part| Length.parse(part) orelse return else rows;
            if (parts.next() != null) return;
            result.set("row_gap", rows, important);
            result.set("column_gap", columns, important);
        },
        .margin => setSides(result, "margin_", value, important),
        .padding => setSides(result, "padding_", value, important),
        .margin_inline => setPair(result, "margin_", "left", "right", value, important),
        .margin_block => setPair(result, "margin_", "top", "bottom", value, important),
        .padding_inline => setPair(result, "padding_", "left", "right", value, important),
        .padding_block => setPair(result, "padding_", "top", "bottom", value, important),
        .margin_left => result.set("margin_left", sideLength("margin_left", value), important),
        .margin_right => result.set("margin_right", sideLength("margin_right", value), important),
        .margin_top => result.set("margin_top", sideLength("margin_top", value), important),
        .margin_bottom => result.set("margin_bottom", sideLength("margin_bottom", value), important),
        .padding_left => result.set("padding_left", sideLength("padding_left", value), important),
        .padding_right => result.set("padding_right", sideLength("padding_right", value), important),
        .padding_top => result.set("padding_top", sideLength("padding_top", value), important),
        .padding_bottom => result.set("padding_bottom", sideLength("padding_bottom", value), important),
        .column_gap => result.set("column_gap", sideLength("column_gap", value), important),
        .row_gap => result.set("row_gap", sideLength("row_gap", value), important),
        .top => result.set("top", sideLength("top", value), important),
        .right => result.set("right", sideLength("right", value), important),
        .left => result.set("left", sideLength("left", value), important),
        .basis => result.set("basis", FlexBasis.parse(value), important),
        .grow => result.set("grow", factor(value), important),
        .shrink => result.set("shrink", factor(value), important),
    }
}

fn setPair(decl: *Declarations, comptime prefix: []const u8, comptime start: []const u8, comptime end: []const u8, value: []const u8, important: bool) void {
    // The layout engine currently uses horizontal, left-to-right writing.
    var parts = Parts{ .remaining = value };
    const first = sideLength(prefix, parts.next() orelse return) orelse return;
    const second = if (parts.next()) |part| sideLength(prefix, part) orelse return else first;
    if (parts.next() != null) return;
    decl.set(prefix ++ start, first, important);
    decl.set(prefix ++ end, second, important);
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

fn sideLength(comptime property: []const u8, value: []const u8) ?Length {
    if (comptime std.mem.startsWith(u8, property, "margin_")) {
        if (eql(value, "auto")) return .{ .value = 0, .unit = .auto };
        const negative = std.mem.startsWith(u8, value, "-");
        var length = Length.parse(if (negative) value[1..] else value) orelse return null;
        if (negative) length.value = -length.value;
        return length;
    }
    return Length.parse(value);
}

fn setSides(decl: *Declarations, comptime prefix: []const u8, value: []const u8, important: bool) void {
    var parts = Parts{ .remaining = value };
    const top = sideLength(prefix, parts.next() orelse return) orelse return;
    const right = if (parts.next()) |part| sideLength(prefix, part) orelse return else top;
    const bottom = if (parts.next()) |part| sideLength(prefix, part) orelse return else top;
    const left = if (parts.next()) |part| sideLength(prefix, part) orelse return else right;
    if (parts.next() != null) return;
    decl.set(prefix ++ "top", top, important);
    decl.set(prefix ++ "right", right, important);
    decl.set(prefix ++ "bottom", bottom, important);
    decl.set(prefix ++ "left", left, important);
}
fn cssBlockEnd(css: []const u8, start: usize) ?usize {
    var depth: usize = 1;
    var quote: u8 = 0;
    var i = start;
    while (i < css.len) : (i += 1) {
        const byte = css[i];
        if (quote != 0) {
            if (byte == '\\') {
                i += 1;
            } else if (byte == quote) quote = 0;
            continue;
        }
        switch (byte) {
            '\\' => i += 1,
            '\'', '"' => quote = byte,
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) return i;
            },
            else => {},
        }
    }
    return null;
}

pub fn paint(value: []const u8) ?u32 {
    if (eql(value, "none")) return 0;
    return color(value);
}

const color = @import("css_color.zig").parse;
