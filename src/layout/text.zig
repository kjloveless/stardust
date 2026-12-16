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

pub fn textRun(text: []const u8) []const u8 {
    var end = @min(256, text.len);
    while (end < text.len and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

pub fn fittingText(measure: Measure, text: []const u8, font: Font, available: f32) []const u8 {
    const run = textRun(text);
    if (run.len == 0 or available <= 0) return "";
    if (measure(run, font) <= available) return run;
    return run[0..fitPrefix(measure, run, font, available)];
}

// The whole run is known to overflow. Find the longest fitting prefix
// without splitting a UTF-8 sequence. Clipping and wrapping share metrics.
pub fn fitPrefix(measure: Measure, word: []const u8, font: Font, available: f32) usize {
    var low: usize = 0;
    var high = word.len;
    while (low + 1 < high) {
        const middle = low + (high - low) / 2;
        var boundary = middle;
        while (boundary > low and word[boundary] & 0xc0 == 0x80) boundary -= 1;
        if (boundary == low) {
            boundary += sequenceLength(word[boundary]);
            if (boundary >= high) break;
        }
        if (measure(word[0..boundary], font) <= available) {
            low = boundary;
        } else {
            high = boundary;
        }
    }
    return low;
}

// Both native painters and layout consume exactly the same label lines.
pub const ButtonLines = struct {
    remaining: []const u8,

    pub fn count(self: ButtonLines, measure: Measure, font: Font, available: f32) f32 {
        var lines = self;
        var total: f32 = 0;
        while (lines.next(measure, font, available) != null) total += 1;
        return total;
    }

    pub fn next(self: *ButtonLines, measure: Measure, font: Font, available: f32) ?[]const u8 {
        const text = std.mem.trimStart(u8, self.remaining, " ");
        var end = fittingText(measure, text, font, available).len;
        if (end == 0) return null;
        if (end < text.len and text[end] != ' ') {
            if (std.mem.lastIndexOfScalar(u8, text[0..end], ' ')) |space| end = space;
        }
        self.remaining = text[end..];
        return text[0..end];
    }
};

pub fn sequenceLength(byte: u8) usize {
    return std.unicode.utf8ByteSequenceLength(byte) catch 1;
}
