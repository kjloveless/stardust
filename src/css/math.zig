const std = @import("std");

// Computed-value math for numbers and lengths whose reference is known
// before layout. Percentages and element-relative units need a later basis.
const Value = struct {
    n: f32,
    length: bool = false,
};

pub fn recognized(text: []const u8) bool {
    inline for (.{ "calc(", "min(", "max(", "clamp(" }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(text, prefix)) return true;
    }
    return false;
}

pub fn evaluate(text: []const u8, viewport: f32) ?Value {
    var parser = Parser{ .rest = text, .viewport = viewport };
    const result = parser.atom(0) orelse return null;
    if (parser.rest.len != 0 or !std.math.isFinite(result.n)) return null;
    return result;
}

const Parser = struct {
    rest: []const u8,
    viewport: f32,

    fn consume(self: *Parser, token: []const u8) bool {
        if (!std.ascii.startsWithIgnoreCase(self.rest, token)) return false;
        self.rest = self.rest[token.len..];
        return true;
    }

    fn spaces(self: *Parser) bool {
        const before = self.rest.len;
        self.rest = std.mem.trimStart(u8, self.rest, " \t\r\n\x0c");
        return self.rest.len < before;
    }

    fn expression(self: *Parser, depth: usize) ?Value {
        var result = self.product(depth) orelse return null;
        while (self.spaces()) {
            const plus = self.consume("+");
            if (!plus and !self.consume("-")) break;
            if (!self.spaces()) return null;
            const rhs = self.product(depth) orelse return null;
            if (result.length != rhs.length) return null;
            result.n += if (plus) rhs.n else -rhs.n;
            if (!std.math.isFinite(result.n)) return null;
        }
        return result;
    }

    fn product(self: *Parser, depth: usize) ?Value {
        var result = self.atom(depth) orelse return null;
        while (true) {
            const end = self.rest;
            _ = self.spaces();
            const divide = self.consume("/");
            if (!divide and !self.consume("*")) {
                self.rest = end;
                break;
            }
            const rhs = self.atom(depth) orelse return null;
            if (divide) {
                if (rhs.length or rhs.n == 0) return null;
                result.n /= rhs.n;
            } else {
                if (result.length and rhs.length) return null;
                result.length = result.length or rhs.length;
                result.n *= rhs.n;
            }
            if (!std.math.isFinite(result.n)) return null;
        }
        return result;
    }

    fn atom(self: *Parser, depth: usize) ?Value {
        if (depth >= 24) return null;
        _ = self.spaces();
        const clamp = self.consume("clamp(");
        const minimum = !clamp and self.consume("min(");
        const maximum = !clamp and !minimum and self.consume("max(");
        if (clamp or minimum or maximum or self.consume("calc(") or self.consume("(")) {
            var value = self.expression(depth + 1) orelse return null;
            if (clamp) {
                if (!self.consume(",")) return null;
                const mid = self.expression(depth + 1) orelse return null;
                if (!self.consume(",")) return null;
                const high = self.expression(depth + 1) orelse return null;
                if (value.length != mid.length or value.length != high.length) return null;
                value.n = @max(value.n, @min(mid.n, high.n));
            } else if (minimum or maximum) {
                while (self.consume(",")) {
                    const other = self.expression(depth + 1) orelse return null;
                    if (other.length != value.length) return null;
                    value.n = if (minimum) @min(value.n, other.n) else @max(value.n, other.n);
                }
            }
            if (!self.consume(")")) return null;
            return value;
        }
        const source = self.rest;
        if (!self.consume("-")) _ = self.consume("+");
        while (self.rest.len > 0 and std.ascii.isDigit(self.rest[0])) self.rest = self.rest[1..];
        if (self.consume(".")) {
            if (self.rest.len == 0 or !std.ascii.isDigit(self.rest[0])) return null;
            while (self.rest.len > 0 and std.ascii.isDigit(self.rest[0])) self.rest = self.rest[1..];
        }
        const n = std.fmt.parseFloat(f32, source[0 .. source.len - self.rest.len]) catch return null;
        const scale: f32 = if (self.consume("rem")) 16 else if (self.consume("vw")) self.viewport / 100 else if (self.consume("px")) 1 else return .{ .n = n };
        if (!std.math.isFinite(n * scale)) return null;
        return .{ .n = n * scale, .length = true };
    }
};

test "typed nested math preserves units, precedence and clamp bounds" {
    const value = "clamp(2rem, calc(2rem + 2 * ((100vw - 20rem) / 80)), 3rem)";
    try std.testing.expectEqual(@as(f32, 32), evaluate(value, 200).?.n);
    try std.testing.expectEqual(@as(f32, 40), evaluate(value, 640).?.n);
    try std.testing.expectEqual(@as(f32, 48), evaluate(value, 1440).?.n);
    try std.testing.expectEqual(@as(f32, 14), evaluate("max(8px, min(14px, 1rem))", 400).?.n);
    for ([_][]const u8{ "calc(1px + 1)", "calc(1px * 2px)", "calc(1px / 0)", "calc(1px+2px)", "clamp(1px,2px)", "calc((((((((((((((((((((((((((1px))))))))))))))))))))))))))" }) |bad|
        try std.testing.expect(evaluate(bad, 800) == null);
}
