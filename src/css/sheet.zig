const std = @import("std");
const Allocator = std.mem.Allocator;
const eql = std.ascii.eqlIgnoreCase;
const tokens = @import("tokens.zig");
const whitespace = tokens.whitespace;
const trim = tokens.trim;
const identifierLength = tokens.identifierLength;
const Parts = tokens.Parts;
const selector_parser = @import("selectors.zig");
const SelectorParts = selector_parser.SelectorParts;
const Selector = selector_parser.Selector;
const css = @import("style.zig");
const Length = css.Length;
const parser = @import("declarations.zig");
const Declarations = parser.Declarations;
const parseDeclarations = parser.parse;
const unlayered = @import("cascade.zig").unlayered;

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
            const close = tokens.delimiter(args, ")");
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

    /// Share selectors and source text with the cache. Each document
    /// owns its layer order and background image requests.
    pub fn forDocument(self: *const Sheet, a: Allocator) !Sheet {
        var copy = self.*;
        copy.layers = try a.dupe(Layer, copy.layers);
        var declarations: ?[]Declarations = null;
        for (copy.declarations, 0..) |decl, i| {
            if (decl.style.background_image) |image| {
                if (declarations == null) declarations = try a.dupe(Declarations, copy.declarations);
                const background = try a.create(css.BackgroundImage);
                background.* = image.*;
                declarations.?[i].style.background_image = background;
            }
        }
        if (declarations) |list| copy.declarations = list;
        return copy;
    }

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
                cascade.apply(self.declarations[rule.declarations], .{
                    .specificity = rule.selector.specificity,
                    .order = (@as(u64, order) << 32) | index,
                    .layer = if (rule.layer) |layer| self.layers[layer].order else unlayered,
                });
            }
        }
    }

    fn addRules(self: *Sheet, allocator: Allocator, rules: *std.ArrayList(Rule), declarations: *std.ArrayList(Declarations), prelude: []const u8, decl: Declarations, media: Media, container: ?Media, layer: ?usize) !void {
        const group = declarations.items.len;
        const first_rule = rules.items.len;
        var selectors: SelectorParts = .{ .remaining = prelude };
        while (selectors.next()) |part| {
            const selector = try selector_parser.parseSelector(allocator, part) orelse continue;
            const next = try self.addToIndex(allocator, selector, rules.items.len);
            try rules.append(allocator, .{ .layer = layer, .selector = selector, .declarations = group, .media = media, .container = container, .next = next });
        }
        if (rules.items.len != first_rule) try declarations.append(allocator, decl);
    }

    fn addToIndex(self: *Sheet, allocator: Allocator, selector: Selector, rule: usize) !?usize {
        const key = selector.indexKey() orelse {
            const previous = self.universal;
            self.universal = rule;
            return previous;
        };
        const previous = switch (key) {
            .id => |name| try self.ids.fetchPut(allocator, name, rule),
            .class => |name| try self.classes.fetchPut(allocator, name, rule),
            .tag => |name| try self.tags.fetchPut(allocator, name, rule),
        };
        return if (previous) |entry| entry.value else null;
    }
};

// Find the declaration prefix before a nested rule. Strings and function
// arguments can contain semicolons or braces, for example in a data URL.
fn declarationEnd(body: []const u8) usize {
    var end: usize = 0;
    while (end < body.len) {
        const next = end + tokens.delimiter(body[end..], ";{");
        if (next == body.len) break;
        if (body[next] == '{') return end;
        end = next + 1;
    }
    return body.len;
}

// A single parent can be substituted directly. Parent lists require :is()
// specificity, so leave those nested rules unsupported until :is() is parsed.
fn nestedSelectors(allocator: Allocator, parent: []const u8, children: []const u8, budget: *usize) !?[]const u8 {
    if (tokens.delimiter(parent, ",") != parent.len) return null;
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
        const start = tokens.delimiter(source.remaining, "{");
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

fn cssBlockEnd(source: []const u8, start: usize) ?usize {
    var depth: usize = 1;
    var quoting: tokens.Quoting = .{};
    for (source[start..], start..) |byte, i| {
        if (quoting.consume(byte)) continue;
        switch (byte) {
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
