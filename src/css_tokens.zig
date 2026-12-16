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

// Quoted attribute values can contain commas, whitespace and combinators.
pub fn delimiter(text: []const u8, separators: []const u8) usize {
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
