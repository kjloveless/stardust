//! Font inheritance, whitespace and UTF-8 line fitting for layout and paint.
const std = @import("std");
const html = @import("../html/document.zig");
const css = @import("../css/style.zig");

pub const Font = struct {
    size: f32 = 16,
    bold: bool = false,
    family: css.Family = .sans,
    italic: bool = false,
    preformatted: bool = false,
    color: u32 = 0xff000000,
    alignment: css.TextAlign = .left,
    line_scale: f32 = 1.25,
    fixed_line_height: ?f32 = null,

    underline: bool = false,
    wrap_text: bool = true,
    clip_text: bool = false,
    wrap_anywhere: bool = false,
    ellipsis: bool = false,
    pub fn lineHeight(self: Font) f32 {
        return self.fixed_line_height orelse (self.line_scale * self.size);
    }
};

pub const Measure = *const fn ([]const u8, Font) f32;

pub fn styledFont(node: *const html.Node, style: css.Style, inherited: Font) Font {
    var font = inherited;
    switch (node.tag) {
        .h1, .h2, .h3, .h4, .h5, .h6 => {
            font.size = switch (node.tag) {
                .h1 => 32,
                .h2 => 26,
                .h3 => 22,
                .h4 => 19,
                else => 17,
            };
            font.bold = true;
        },
        .center => font.alignment = .center,
        .table => font.alignment = .left,
        .i, .em => font.italic = true,
        .code => font.family = .monospace,
        .pre => {
            font.family = .monospace;
            font.preformatted = true;
            font.wrap_text = false;
        },
        .strong, .b, .th => font.bold = true,
        .a => if (node.getAttribute("href") != null) {
            font.color = 0xff1456a0;
            font.underline = true;
        },
        else => {},
    }
    if (style.size) |length| font.size = std.math.clamp(length.resolve(inherited.size, inherited.size), 8, 96);
    font.alignment = style.text_align orelse font.alignment;
    if (style.line_height) |height| switch (height) {
        .length => |value| font.fixed_line_height = value.resolve(font.size, font.size),
        .multiple, .normal => {
            font.fixed_line_height = null;
            font.line_scale = if (height == .normal) 1.25 else height.multiple;
        },
    };
    font.family = style.family orelse font.family;
    font.italic = style.italic orelse font.italic;
    if (style.white_space) |mode| {
        font.preformatted = if (mode == .inherit) inherited.preformatted else mode == .pre or mode == .pre_wrap;
        font.wrap_text = if (mode == .inherit) inherited.wrap_text else mode == .normal or mode == .pre_wrap;
    }
    font.bold = style.bold orelse font.bold;
    font.color = if (style.inherit_color == true) inherited.color else style.color orelse font.color;
    if (style.underline) |decoration| font.underline = switch (decoration) {
        .inherit => inherited.underline,
        .none => false,
        .underline => true,
    };
    font.wrap_anywhere = style.wrap_anywhere orelse font.wrap_anywhere;
    font.clip_text = (style.overflow_x orelse css.Overflow.visible).clips() or (inherited.clip_text and !node.tag.block());
    font.ellipsis = style.ellipsis orelse font.ellipsis;
    return font;
}

// Intrinsic sizing and line layout must agree on word boundaries. Keep
// tabs and line breaks distinct so preformatted text can preserve them.
pub fn nextToken(input: *[]const u8) ?[]const u8 {
    const text = input.*;
    if (text.len == 0) return null;
    var end: usize = 1;
    switch (text[0]) {
        '\r' => if (text.len > 1 and text[1] == '\n') {
            end = 2;
        },
        '\n', '\t' => {},
        ' ', std.ascii.control_code.vt, std.ascii.control_code.ff => while (end < text.len and text[end] == ' ') : (end += 1) {},
        else => while (end < text.len and !std.ascii.isWhitespace(text[end])) : (end += 1) {},
    }
    input.* = text[end..];
    return text[0..end];
}

pub const max_run_bytes = 256;

pub const Run = struct {
    text: []const u8 = "",
    width: f32 = 0,

    pub fn init(measure: Measure, text: []const u8, font: Font) Run {
        var end = @min(max_run_bytes, text.len);
        while (end < text.len and text[end] & 0xc0 == 0x80) end -= 1;
        return .{ .text = text[0..end], .width = measure(text[0..end], font) };
    }

    // Retain the width from the binary search. Wrapping must consume at
    // least one code point even if the line is narrower than one glyph.
    pub fn fit(self: Run, measure: Measure, font: Font, room: f32, mode: enum { wrap, clip }) Run {
        if (self.width <= room) return self;
        const minimum = if (mode == .wrap) sequenceLength(self.text[0]) else 0;
        if (minimum == self.text.len) return self;
        var best: Run = .{};
        var high = self.text.len;
        while (best.text.len + 1 < high) {
            const low = best.text.len;
            var end = low + (high - low) / 2;
            while (end > low and self.text[end] & 0xc0 == 0x80) end -= 1;
            if (end == low) {
                end += sequenceLength(self.text[end]);
                if (end >= high) break;
            }
            const width = measure(self.text[0..end], font);
            if (width <= room or end == minimum) {
                best = .{ .text = self.text[0..end], .width = width };
            } else high = end;
        }
        return best;
    }
};

pub fn fittingText(measure: Measure, text: []const u8, font: Font, available: f32) Run {
    if (text.len == 0 or available <= 0) return .{};
    return Run.init(measure, text, font).fit(measure, font, available, .clip);
}

// The layout arena owns both the label text and these slices into it.
// Paint reuses the line breaks that determined the button's height.
pub const ButtonLabel = struct {
    lines: []const Run,

    pub fn count(self: *const ButtonLabel) f32 {
        return @floatFromInt(self.lines.len);
    }

    pub fn wrap(allocator: std.mem.Allocator, measure: Measure, label: []const u8, font: Font, available: f32) !*const ButtonLabel {
        var lines: std.ArrayList(Run) = .empty;
        var text = std.mem.trimStart(u8, label, " ");
        while (text.len != 0) {
            var run = fittingText(measure, text, font, available);
            const end = run.text.len;
            if (end == 0) break;
            if (end < text.len and text[end] != ' ') {
                if (std.mem.lastIndexOfScalar(u8, run.text, ' ')) |space|
                    run = Run.init(measure, text[0..space], font);
            }
            try lines.append(allocator, run);
            text = std.mem.trimStart(u8, text[run.text.len..], " ");
        }
        const result = try allocator.create(ButtonLabel);
        result.* = .{ .lines = lines.items };
        return result;
    }
};

pub fn sequenceLength(byte: u8) usize {
    return std.unicode.utf8ByteSequenceLength(byte) catch 1;
}
