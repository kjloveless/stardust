//! CSS box geometry. Horizontal placement is known on entry. Heights,
//! vertical clipping and the final link area are resolved on exit.
const std = @import("std");
const css = @import("../css/style.zig");
const html = @import("../html/document.zig");
const Flow = @import("flow.zig");
const sizing = @import("sizing.zig");
const typography = @import("text.zig");
const Font = typography.Font;
const NodeId = html.NodeId;
const Rect = Flow.Rect;
const Table = @import("table.zig");
const Clip = Flow.Clip;
const Mark = Flow.Mark;
const Box = @This();

available: f32,
kind: enum { inline_content, block, inline_block, row_item },
rows: bool,
height: ?f32,
margin: css.Sides,
inset: css.Sides,
border: f32,
border_color: u32,
background: u32,

pub const Block = struct {
    previous_clip: ?*Clip,
    shape: ?struct { clip: *Clip, inset: css.Inset, font_size: f32 },
    content_height: ?f32,
    containing: ?*Rect,
    border: f32,
    previous_alignment: css.TextAlign,
    previous_left: f32,
    previous_right: f32,
    rect: Rect,
    margin_bottom: f32,
    inset_top: f32,
    inset_bottom: f32,
    box_index: ?usize,
    hit_index: ?usize,
};

pub const InlineBox = struct {
    start: Mark,
    left: f32,
    right: f32,
    x: f32,
    y: f32,
    line_height: f32,
};

pub fn resolve(tag: html.Tag, style: css.Style, font: Font, height: ?f32, available: f32, row_width: ?f32, cell: ?*Table) Box {
    const padding: f32 = if (cell) |table| table.padding else switch (tag) {
        .ul, .ol, .blockquote => 9,
        else => 0,
    };
    const border: f32 = if (tag == .hr and style.border_width == null) 1 else sizing.borderSize(style, font);
    var inset = style.padding(font.size, available, padding);
    inset.left += border;
    inset.right += border;
    inset.top += border;
    inset.bottom += border;

    var margin = style.margins(font.size, row_width orelse available, defaultMargin(tag));
    if (tag != .body) {
        if (style.margin_left == null) margin.left = 0;
        if (style.margin_right == null) margin.right = 0;
    }
    const rows = switch (style.display orelse .none) {
        .grid => true,
        .flex, .inline_flex => tag != .table and !tag.tableSection() and tag != .tr,
        else => false,
    };
    const inline_box = cell == null and tag != .img and
        (style.display == .inline_block or style.display == .inline_flex or (tag == .table and style.display == .inline_table));
    const default_block = tag.block() and style.display != .inline_box and style.display != .inline_flex;
    return .{
        .kind = if (row_width != null)
            .row_item
        else if (inline_box)
            .inline_block
        else if (rows or default_block or style.display == .block or tag.tableCell() or tag == .table)
            .block
        else
            .inline_content,
        .rows = rows,
        .available = available,
        .height = height,
        .margin = margin,
        .inset = inset,
        .border = border,
        .border_color = style.border_color orelse 0xff959eaa,
        .background = style.background orelse 0,
    };
}

fn defaultMargin(tag: html.Tag) f32 {
    return switch (tag) {
        .h1, .h2, .h3, .h4, .h5, .h6 => 9,
        .body, .p, .pre, .hr => 8,
        .ul, .ol, .blockquote => 4,
        else => 0,
    };
}

pub fn place(box: *Box, flow: *Flow, id: NodeId, style: css.Style, inherited: Font, font: Font) !?*InlineBox {
    if (flow.canvas_node == id) {
        flow.canvas = box.background;
        box.background = 0;
    }
    const saved = if (box.kind == .inline_block) try box.beginInline(flow, id, style, inherited, font) else null;
    if (box.kind == .row_item or saved != null) {
        box.margin.left = 0;
        box.margin.right = 0;
    }
    if (box.kind != .inline_content) {
        flow.breakLine();
        flow.y += box.margin.top;
    } else flow.advanceInline(box.margin.left + box.inset.left);
    return saved;
}

pub fn begin(box: Box, flow: *Flow, context: *Flow.Inherited, node: *const html.Node, style: css.Style, cell: ?*Table) !Block {
    const font = context.font;
    const target = context.target;
    const inset = box.inset;
    const border_box = style.border_box orelse false;
    const room = @max(1, flow.available() - box.margin.left - box.margin.right);
    var outer_width = room;
    var offset = box.margin.left;
    // Flex, table cells and inline boxes have already been sized by
    // their own formatting contexts.
    if (box.kind == .block and cell == null) {
        const extra = if (border_box) 0 else inset.left + inset.right;
        const wanted = if (style.width) |w| w.resolve(font.size, box.available) + extra else room;
        const minimum = if (style.min_width) |w| w.resolve(font.size, box.available) + extra else 0;
        outer_width = @max(1, @min(room, @max(minimum, @min(wanted, sizing.maxWidth(style, font, box.available) + extra))));
        offset = sizing.marginOffset(style, box.margin, box.available, outer_width);
    }
    const outer_left = @min(flow.left + offset, flow.right - 1);
    const outer_right = outer_left + outer_width;
    const rect = Rect{ .x = outer_left, .y = flow.y, .width = outer_width, .height = 0 };
    // The shape clips the border, background and hit region too.
    // Vertical percentages resolve only after the block has a height.
    const previous_clip = flow.clip;
    var shape: @FieldType(Block, "shape") = null;
    if (style.clip_path) |path| {
        if (path.enabled) {
            const clip = try flow.pushClip();
            clip.left = outer_left + path.left.resolve(font.size, outer_width);
            clip.right = outer_right - path.right.resolve(font.size, outer_width);
            shape = .{ .clip = clip, .inset = path, .font_size = font.size };
        }
    }
    const radius = if (style.radius) |r| r.resolve(font.size, outer_width) else 0;
    const box_index = try box.paint(flow, rect, radius);
    if (box.height) |h| try backgroundImage(flow, style, font, outer_left, outer_width, h, box.border);
    const link = (node.tag == .a and node.getAttribute("href") != null) or
        (style.background_image != null and style.background_image.?.url.len != 0 and target != null and flow.document.get(target.?).tag == .a);
    const hit_index = if (link) flow.hits.items.len else null;
    if (link) try flow.addHit(target, rect);
    const containing = if (style.position == .relative or style.position == .absolute) try flow.allocator.create(Rect) else null;
    if (containing) |bounds| {
        context.containing = bounds;
        try flow.containing_boxes.append(flow.allocator, bounds);
    }
    const block: Block = .{
        .content_height = if (box.height) |h| @max(0, h - (if (border_box) inset.top + inset.bottom else 0)) else null,
        .containing = containing,
        .border = box.border,
        .hit_index = hit_index,
        .previous_clip = previous_clip,
        .shape = shape,
        .previous_alignment = flow.alignment,
        .previous_left = flow.left,
        .previous_right = flow.right,
        .rect = rect,
        .margin_bottom = box.margin.bottom,
        .inset_top = inset.top,
        .inset_bottom = inset.bottom,
        .box_index = box_index,
    };
    const clip_x = (style.overflow_x orelse css.Overflow.visible).clips();
    const clip_y = (style.overflow_y orelse css.Overflow.visible).clips();
    if (clip_x or clip_y) {
        const clip = try flow.pushClip();
        if (clip_x) {
            clip.left = outer_left + box.border;
            clip.right = outer_right - box.border;
        }
        if (clip_y) clip.top = flow.y + box.border;
    }
    flow.start = flow.mark();
    if (cell) |grid| {
        const extra = if (border_box) 0 else inset.top + inset.bottom;
        const minimum = if (box.height) |h| h + extra else 0;
        try grid.recordCell(flow, style.vertical_align, minimum, box_index, if (clip_y) flow.clip else null);
    }
    flow.alignment = font.alignment;
    flow.left = @min(outer_left + inset.left, outer_right - 1);
    flow.right = @max(flow.left + 1, outer_right - inset.right);
    flow.x = flow.left;
    flow.y += inset.top;
    return block;
}

pub fn paint(box: Box, flow: *Flow, rect: Rect, radius: f32) !?usize {
    if (box.background == 0 and box.border == 0) return null;
    const index = flow.commands.items.len;
    try flow.append(.{ .rect = rect, .content = .{ .box = .{
        .background = box.background,
        .border = box.border_color,
        .thickness = box.border,
        .radius = radius,
    } } });
    return index;
}

fn backgroundImage(flow: *Flow, style: css.Style, font: Font, left: f32, width_px: f32, height: f32, border: f32) !void {
    const bg = style.background_image orelse return;
    const path = bg.url[0 .. std.mem.indexOfAny(u8, bg.url, "?#") orelse bg.url.len];
    if (height <= 0 or !std.ascii.endsWithIgnoreCase(path, ".svg")) return;
    if (!bg.requested) try flow.backgrounds.append(flow.allocator, bg);
    const vector = bg.vector orelse return;
    const size = style.background_size;
    const desired = if (size != null and size.?.unit != .auto) size.?.resolve(font.size, width_px) else vector.width;
    const w = @min(desired, width_px - 2 * border, height * vector.width / vector.height);
    try flow.drawVector(vector, .{ .x = left + border, .y = flow.y + border, .width = w, .height = w * vector.height / vector.width });
}

pub fn end(flow: *Flow, block: Block, tag: html.Tag) void {
    flow.breakLine();
    // CSS 2.2 §17.5.3: a table's declared height is a minimum. The
    // enclosing line of inline tables needs the full height of its rows.
    if (block.content_height) |height| {
        const bottom = block.rect.y + block.inset_top + height;
        flow.y = if (tag == .table or tag.tableCell()) @max(flow.y, bottom) else bottom;
    }
    flow.y += block.inset_bottom;
    var rect = block.rect;
    rect.height = flow.y - rect.y;
    if (block.containing) |box| box.* = .{
        .x = rect.x + block.border,
        .y = rect.y + block.border,
        .width = @max(0, rect.width - 2 * block.border),
        .height = @max(0, rect.height - 2 * block.border),
    };
    if (block.box_index) |index| flow.commands.items[index].rect = rect;
    if (block.hit_index) |index| flow.hits.items[index].rect = rect;
    if (flow.clip != block.previous_clip) {
        const clip = flow.clip.?;
        if (std.math.isFinite(clip.top)) clip.bottom = flow.y - block.border;
        flow.clip = block.previous_clip;
    }
    if (block.shape) |shape| {
        shape.clip.top = rect.y + shape.inset.top.resolve(shape.font_size, rect.height);
        shape.clip.bottom = flow.y - shape.inset.bottom.resolve(shape.font_size, rect.height);
    }
    flow.y += block.margin_bottom;
    flow.alignment = block.previous_alignment;
    flow.left = block.previous_left;
    flow.right = block.previous_right;
    flow.x = flow.left;
}

fn beginInline(box: Box, flow: *Flow, id: NodeId, style: css.Style, inherited: Font, font: Font) !*InlineBox {
    const available = flow.available();
    const margins = box.margin;
    const wanted = if (style.width) |length|
        length.resolve(font.size, available)
    else
        sizing.intrinsicSize(flow, id, style, inherited, available).preferred;
    const width_px = @max(1, @min(available - margins.left - margins.right, wanted, sizing.maxWidth(style, font, available)));
    const outer_width = margins.left + width_px + margins.right;
    flow.prepareInline(font, outer_width);
    const saved = try flow.allocator.create(InlineBox);
    saved.* = .{
        .start = flow.start,
        .left = flow.left,
        .right = flow.right,
        .x = flow.x + outer_width,
        .y = flow.y,
        .line_height = flow.line_height,
    };
    flow.setFlowBounds(flow.x + margins.left, flow.x + margins.left + width_px, flow.y);
    return saved;
}

pub fn endInline(flow: *Flow, box: *const InlineBox) void {
    const height = flow.y - box.y;
    flow.setFlowBounds(box.left, box.right, box.y);
    flow.start = box.start;
    flow.x = box.x;
    flow.line_height = @max(box.line_height, height);
}
