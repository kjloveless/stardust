const std = @import("std");
const html = @import("document.zig");
const rendering = @import("layout.zig");
const Style = @import("css.zig").Style;
const forms = @import("forms.zig");
const allocator = std.heap.c_allocator;
const Rect = rendering.Rect;
const Font = rendering.Font;
const NodeId = html.NodeId;

pub const NativeFont = extern struct {
    size: f32,
    family: u8,
    bold: bool,
    italic: bool,

    fn from(font: Font) NativeFont {
        return .{ .size = font.size, .family = @backingInt(font.family), .bold = font.bold, .italic = font.italic };
    }
};

extern fn platform_measure([*]const u8, usize, NativeFont) f32;
extern fn platform_path(?*anyopaque, Rect, [*]const @import("svg.zig").Segment, usize, u32) void;
extern fn platform_box(?*anyopaque, Rect, u32, u32, f32, f32) void;
extern fn platform_push_clip(?*anyopaque, Rect) void;
extern fn platform_pop_clip(?*anyopaque) void;
extern fn platform_fill(?*anyopaque, Rect, u32) void;
extern fn platform_text(?*anyopaque, Rect, [*]const u8, usize, NativeFont, u32) void;
extern fn platform_image_draw(?*anyopaque, Rect, *anyopaque) void;

pub fn measure(text: []const u8, font: Font) f32 {
    return platform_measure(text.ptr, text.len, NativeFont.from(font));
}

pub const Editor = extern struct {
    rect: Rect,
    font: NativeFont,
    color: u32,
    background: u32,
};

fn fieldColor(style: Style, font: Font) u32 {
    return if (style.inherit_color == true) font.color else style.color orelse 0xff20242a;
}

const focusWidth = 1.5;

fn borderWidth(style: Style, font: Font, width: f32) f32 {
    return if (style.border_width) |b| b.resolve(font.size, width) else 1;
}

// Use the same content box before and during editing. Keep the native
// editor inside the focus stroke even when the author removes all padding.
fn textArea(rect: Rect, style: Style, font: Font, multiline: bool) Rect {
    const pad = style.padding(font.size, rect.width, 0);
    const border = borderWidth(style, font, rect.width);
    const inset = @max(border, @ceil(focusWidth));
    const left = @min(rect.width / 2, @max(inset, if (style.padding_left != null) border + pad.left else 7));
    const right = @min(rect.width / 2, @max(inset, if (style.padding_right != null) border + pad.right else 7));
    const top = @min(rect.height / 2, @max(inset, if (style.padding_top != null) border + pad.top else 3));
    const bottom = @min(rect.height / 2, @max(inset, if (style.padding_bottom != null) border + pad.bottom else 3));
    const available = rect.height - top - bottom;
    const height = if (multiline) available else @min(available, font.size * 1.35);
    return .{
        .x = rect.x + left,
        .y = rect.y + top + (available - height) / 2,
        .width = @max(1, rect.width - left - right),
        .height = @max(1, height),
    };
}

pub fn editor(layout: *const rendering.Layout, doc: *const html.Document, viewport: f32, id: NodeId) ?Editor {
    const control = doc.get(id).control orelse return null;
    if (!control.kind.editable()) return null;
    for (layout.commands.items) |command| {
        if (command.content != .field) continue;
        const field = command.content.field;
        if (field.id != id or !field.enabled) continue;
        const style = doc.cascade(id, viewport);
        const background = style.background orelse 0xffffffff;
        return .{
            .rect = textArea(command.visibleRect(), style, field.font, control.kind == .multiline),
            .font = NativeFont.from(field.font),
            .color = fieldColor(style, field.font),
            .background = if (background >> 24 == 0) layout.canvas else background,
        };
    }
    return null;
}

fn drawField(canvas: ?*anyopaque, doc: *const html.Document, viewport: f32, focused: bool, rect: Rect, id: NodeId, font: Font, enabled: bool) void {
    const field = doc.get(id).control.?;
    const style = doc.cascade(id, viewport);
    const outline: u32 = if (focused) 0xff2563eb else style.border_color orelse 0xffaab2be;
    const button = field.kind == .submit or field.kind == .reset or field.kind == .button;
    const background: u32 = if (!enabled) 0xffeaeef2 else style.background orelse if (button) @as(u32, 0xfff3f5f8) else 0xffffffff;
    const radius: f32 = if (style.radius) |r| r.resolve(font.size, rect.width) else if (field.kind == .radio) rect.width / 2 else if (field.kind.editable() and style.border_width != null) 0 else 5;
    const border = borderWidth(style, font, rect.width);
    const thickness = if (focused) @max(focusWidth, border) else border;
    platform_box(canvas, rect, background, outline, thickness, radius);
    // The native editor owns text, selection and the caret while focused.
    if (rect.width < 12 or (focused and field.kind.editable())) return;

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const storage = scratch.allocator();
    const hint = field.kind.editable() and field.value().len == 0;
    var mask: [128]u8 = @splat('*');
    const value: []const u8 = switch (field.kind) {
        .checkbox, .radio => if (!field.checked) "" else if (field.kind == .radio) "●" else "✓",
        .select => if (forms.selected(doc, id)) |choice|
            forms.optionText(doc, storage, choice, .label) catch ""
        else
            "",
        .button, .submit, .reset => forms.buttonText(doc, storage, id, viewport) catch "",
        .unsupported => "Unsupported control",
        .password => if (hint) field.placeholder else mask[0..@min(mask.len, std.unicode.utf8CountCodepoints(field.value()) catch 0)],
        else => if (hint) field.placeholder else field.value(),
    };
    const color: u32 = if (hint or !enabled) 0xff616975 else fieldColor(style, font);
    const indicator: f32 = if (field.kind == .select) 18 else 0;
    const toggle = field.kind == .checkbox or field.kind == .radio;
    const padding: f32 = if (toggle) 2 else if (button) (rect.width - rendering.buttonLabelWidth(style, font, rect.width)) / 2 else 7;
    const area = if (field.kind.editable()) textArea(rect, style, font, field.kind == .multiline) else rect;
    var line_start: usize = 0;
    var y = if (field.kind.editable()) area.y else rect.y + @max(0, (rect.height - font.size * 1.35) / 2);
    const line_height = font.size * 1.35;
    if (doc.get(id).tag == .button and font.wrap_text) {
        const label_space = rect.width - padding * 2;
        var lines = rendering.ButtonLines{ .remaining = value };
        const count = lines.count(measure, font, label_space);
        y = rect.y + @max(0, (rect.height - count * line_height) / 2);
        while (lines.next(measure, font, label_space)) |line| {
            if (y + line_height > rect.y + rect.height + 0.5) break;
            const width = measure(line, font);
            const x = rect.x + (rect.width - width) / 2;
            platform_text(canvas, .{ .x = x, .y = y, .width = width, .height = line_height }, line.ptr, line.len, NativeFont.from(font), color);
            y += line_height;
        }
        return;
    }
    while (line_start < value.len and y + line_height <= rect.y + rect.height + 0.5) {
        var end = @min(value.len, line_start + 256);
        if (field.kind == .multiline) {
            end = @min(end, std.mem.indexOfAnyPos(u8, value, line_start, "\r\n") orelse value.len);
        }
        const next_line = std.mem.indexOfScalarPos(u8, value, line_start, '\n') orelse value.len;
        while (end < value.len and end > line_start and value[end] & 0xc0 == 0x80) end -= 1;
        const available = if (field.kind.editable()) area.width else rect.width - 2 * padding - indicator;
        while (end > line_start and measure(value[line_start..end], font) > available) {
            end -= 1;
            while (end > line_start and value[end] & 0xc0 == 0x80) end -= 1;
        }
        if (end > line_start) {
            const text = value[line_start..end];
            const width = measure(text, font);
            const x = if (field.kind.editable()) area.x else if (button or toggle) rect.x + @max(padding, (rect.width - width) / 2) else rect.x + padding;
            platform_text(canvas, .{ .x = x, .y = y, .width = width, .height = line_height }, text.ptr, text.len, NativeFont.from(font), color);
        }
        if (field.kind != .multiline or next_line >= value.len) break;
        line_start = next_line + 1;
        y += line_height;
    }
    if (indicator > 0) {
        const marker = "▾";
        platform_text(canvas, .{ .x = rect.x + rect.width - 15, .y = y, .width = 12, .height = line_height }, marker, marker.len, NativeFont.from(font), color);
    }
}

pub fn draw(canvas: ?*anyopaque, layout: *const rendering.Layout, doc: *const html.Document, viewport: f32, focus: ?NodeId, top: f32, height: f32) void {
    if (layout.canvas != 0)
        platform_fill(canvas, .{ .x = 0, .y = top, .width = layout.width, .height = height }, layout.canvas);
    for (layout.commands.items) |command| {
        const rect = command.rect;
        if (rect.y + rect.height < top or rect.y > top + height) continue;
        const clip = command.needsClip();
        if (clip) platform_push_clip(canvas, command.visibleRect());
        defer if (clip) platform_pop_clip(canvas);
        switch (command.content) {
            .path => |path| platform_path(canvas, rect, path.segments.ptr, path.segments.len, path.fill),
            .box => |box| platform_box(canvas, rect, box.background, box.border, box.thickness, box.radius),
            .text => |run| {
                var ink = rect;
                ink.y += (rect.height - run.font.size * 1.2) / 2;
                platform_text(canvas, ink, run.value.ptr, run.value.len, NativeFont.from(run.font), run.font.color);
                if (run.font.underline)
                    platform_fill(canvas, .{ .x = rect.x, .y = ink.y + run.font.size + 1, .width = rect.width, .height = 1 }, run.font.color);
            },
            .image => |image| platform_image_draw(canvas, rect, image),
            .field => |field| drawField(canvas, doc, viewport, focus == field.id, rect, field.id, field.font, field.enabled),
        }
    }
}
