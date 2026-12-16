const std = @import("std");
const Allocator = std.mem.Allocator;
const eql = std.ascii.eqlIgnoreCase;
const tokens = @import("css_tokens.zig");
const whitespace = tokens.whitespace;
const trim = tokens.trim;
const identifierLength = tokens.identifierLength;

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

    pub const Key = union(enum) { id: []const u8, class: []const u8, tag: []const u8 };

    // Index by the most selective test in the rightmost compound.
    pub fn indexKey(self: Selector) ?Key {
        var key: ?Key = null;
        for (self.terms[self.terms.len - 1].tests) |item| switch (item) {
            .id => |name| return .{ .id = name },
            .class => |name| if (key == null or key.? == .tag) {
                key = .{ .class = name };
            },
            .tag => |name| if (key == null) {
                key = .{ .tag = name };
            },
            else => {},
        };
        return key;
    }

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

fn hasClass(list: []const u8, name: []const u8) bool {
    var classes = std.mem.tokenizeAny(u8, list, whitespace);
    while (classes.next()) |token| if (std.mem.eql(u8, token, name)) return true;
    return false;
}

pub const SelectorParts = struct {
    remaining: ?[]const u8,

    pub fn next(self: *SelectorParts) ?[]const u8 {
        const text = self.remaining orelse return null;
        const end = tokens.delimiter(text, ",");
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

pub fn parseSelector(allocator: Allocator, value: []const u8) !?Selector {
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
        const split = tokens.delimiter(rest, whitespace ++ ">~+");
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
                        const close = tokens.delimiter(args, ")");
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

test "rule index uses the rightmost compound and prefers ID over class over tag" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const list = try parseQuery(arena.allocator(), "#parent > a.one.two#link, a.one.two, a, [href]");
    try std.testing.expectEqualStrings("link", list[0].indexKey().?.id);
    try std.testing.expectEqualStrings("one", list[1].indexKey().?.class);
    try std.testing.expectEqualStrings("a", list[2].indexKey().?.tag);
    try std.testing.expect(list[3].indexKey() == null);
}
