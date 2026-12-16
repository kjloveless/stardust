const std = @import("std");
pub const whitespace = " \t\r\n\x0c";

pub const Parts = struct {
    remaining: []const u8,
    separators: []const u8 = whitespace,

    pub fn next(self: *Parts) ?[]const u8 {
        const text = std.mem.trimStart(u8, self.remaining, self.separators);
        if (text.len == 0) return null;
        const end = delimiter(text, self.separators);
        self.remaining = text[end..];
        return text[0..end];
    }
};

pub fn trim(value: []const u8) []const u8 {
    return std.mem.trim(u8, value, whitespace);
}

pub fn identifierLength(input: []const u8) usize {
    for (input, 0..) |c, i| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c < 128) return i;
    }
    return input.len;
}

// Escaped bytes and string contents cannot introduce CSS syntax.
pub const Quoting = struct {
    quote: u8 = 0,
    escaped: bool = false,

    pub fn consume(self: *Quoting, c: u8) bool {
        if (self.escaped) {
            self.escaped = false;
        } else if (c == '\\') {
            self.escaped = true;
        } else if (self.quote != 0) {
            if (c == self.quote) self.quote = 0;
        } else if (c == '"' or c == '\'') {
            self.quote = c;
        } else return false;
        return true;
    }
};

pub fn delimiter(text: []const u8, separators: []const u8) usize {
    var quoting: Quoting = .{};
    var bracket = false;
    var depth: usize = 0;
    for (text, 0..) |c, i| {
        if (quoting.consume(c)) continue;
        if (bracket) {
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

pub fn variableStart(text: []const u8) ?usize {
    var quoting: Quoting = .{};
    for (text, 0..) |c, i| {
        if (quoting.consume(c)) continue;
        if ((c == 'v' or c == 'V') and (i == 0 or identifierLength(text[i - 1 .. i]) == 0) and std.ascii.startsWithIgnoreCase(text[i..], "var(")) return i;
    }
    return null;
}
