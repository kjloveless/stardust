//! Match declarations in source order, resolve priority per field, then
//! expand custom properties on the element where each one was defined.
const std = @import("std");
const tokens = @import("tokens.zig");
const trim = tokens.trim;
const eql = std.ascii.eqlIgnoreCase;
const Allocator = std.mem.Allocator;
const css = @import("style.zig");
const declarations = @import("declarations.zig");
const Declarations = declarations.Declarations;
const Custom = declarations.Custom;
const fields = declarations.fields;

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

    fn resolve(expr: *const declarations.Expression, document: anytype, id: u32, viewport: f32) css.Style {
        var expansion = Expansion{ .viewport = viewport };
        if (!expansion.expand(document, id, expr.value, 0)) return .{};
        return expr.resolve(trim(expansion.buffer[0..expansion.len]), viewport);
    }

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
        while (tokens.variableStart(rest)) |start| {
            if (self.remaining == 0) return false;
            self.remaining -= 1;
            // Preserve token boundaries. var(--number)px is not a dimension.
            if (!self.append(rest[0..start]) or !self.append(" ")) return false;
            const args = rest[start + 4 ..];
            const close = tokens.delimiter(args, ")");
            if (close == args.len) return false;
            const comma = tokens.delimiter(args[0..close], ",");
            const name = trim(args[0..comma]);
            if (name.len <= 2 or !std.mem.startsWith(u8, name, "--") or tokens.identifierLength(name) != name.len) return false;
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
    style: css.Style = .{},
    pending: declarations.Pending = @splat(null),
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

    pub fn compute(self: *const Cascade, document: anytype, id: anytype, viewport: f32) css.Style {
        var result = self.style;
        var previous: ?*const declarations.Expression = null;
        var resolved: css.Style = .{};
        inline for (fields, 0..) |field, index| {
            if (self.pending[index]) |expr| {
                if (previous != expr) {
                    previous = expr;
                    resolved = Expansion.resolve(expr, document, id, viewport);
                }
                @field(result, field) = @field(resolved, field);
            }
            if (comptime @TypeOf(@field(result, field)) == ?css.Length) {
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
