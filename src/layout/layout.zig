//! Layout.make places content and records drawing commands, anchors and hit
//! targets together. All positions are in document coordinates.
const std = @import("std");
const html = @import("../html/document.zig");
const css = @import("../css/style.zig");
const Box = @import("box.zig");
const Flow = @import("flow.zig");
const Rows = @import("rows.zig");
const Table = @import("table.zig");
const replaced = @import("replaced.zig");
const sizing = @import("sizing.zig");
const typography = @import("text.zig");
const Allocator = std.mem.Allocator;
const NodeId = html.NodeId;

pub const Measure = typography.Measure;
pub const Font = typography.Font;
pub const Rect = Flow.Rect;
pub const Hit = Flow.Hit;
pub const Field = Flow.Field;
pub const Command = Flow.Command;

/// A completed layout borrows the document and its layout arena.
pub const Layout = struct {
    backgrounds: []const *css.BackgroundImage = &.{},
    commands: []const Command = &.{},
    hits: []const Hit = &.{},
    anchors: Flow.Anchors = .empty,
    fields: []const Hit = &.{},
    width: f32 = 0,
    height: f32 = 0,
    canvas: u32 = 0,

    pub fn make(allocator: Allocator, source: *const html.Document, width: f32, measure: Measure) !Layout {
        // Dynamic documents need a fresh style cache for each layout.
        var temporary: html.StyleCache = .{};
        var document = source.*;
        if (document.style_cache == null) {
            document.style_cache = &temporary;
            document.allocator = allocator;
        }

        // Propagate the HTML or body background to the entire viewport.
        var canvas_node: ?NodeId = null;
        var body: ?NodeId = null;
        for (document.nodes.items, 0..) |node, index| {
            if (node.tag == .html and canvas_node == null and
                (document.cascade(@intCast(index), width).background orelse 0) >> 24 != 0)
                canvas_node = @intCast(index);
            if (node.tag == .body) {
                body = @intCast(index);
                break;
            }
        }
        canvas_node = canvas_node orelse body;
        const edge: f32 = if (body == null) 8 else 0;
        var flow: Flow = .{
            .allocator = allocator,
            .document = &document,
            .measure = measure,
            .viewport = width,
            .canvas_node = canvas_node,
            .left = edge,
            .right = @max(edge + 1, width - edge),
            .x = edge,
            .y = edge,
        };
        var frames: std.ArrayList(Frame) = .empty;
        defer frames.deinit(allocator);
        const root = try enter(&flow, 0, &.{}, null);
        try walk(&flow, &frames, root);
        flow.breakLine();
        flow.height = flow.y + edge;
        try placeAbsolute(&flow, &frames);
        try flow.finish();
        return .{
            .commands = flow.commands.items,
            .hits = flow.hits.items,
            .fields = flow.fields.items,
            .backgrounds = flow.backgrounds.items,
            .anchors = flow.anchors,
            .width = flow.width,
            .height = flow.height,
            .canvas = flow.canvas,
        };
    }

    pub fn fieldRect(self: *const Layout, id: NodeId) ?Rect {
        for (self.fields) |field| if (field.node == id) return field.rect;
        return null;
    }

    pub fn hit(self: *const Layout, x: f32, y: f32) ?NodeId {
        var index = self.hits.len;
        while (index > 0) {
            index -= 1;
            const item = self.hits[index];
            if (item.rect.contains(x, y)) return item.node;
        }
        return null;
    }
};

const List = struct { ordered: bool, marker: bool = true, count: usize = 0 };

// Only open elements occupy stack frames. Sibling and ancestor references
// use arena storage or node IDs so growing the stack cannot invalidate them.
const Frame = struct {
    tag: html.Tag = .root,
    context: Flow.Inherited = .{},
    next_child: ?NodeId = null,
    list: ?*List = null,
    table: ?*Table = null,
    rows: ?*Rows = null,
    block: ?Box.Block = null,
    inline_end: f32 = 0,
    inline_box: ?*Box.InlineBox = null,

    fn next(self: *Frame, flow: *Flow) ?NodeId {
        if (self.rows) |rows| return rows.next(flow);
        const id = self.next_child orelse return null;
        self.next_child = flow.document.get(id).next;
        return id;
    }

    fn childTable(self: *const Frame, tag: html.Tag) ?*Table {
        if (self.tag == .tr and tag.tableCell()) return self.table;
        if ((self.tag == .table or self.tag.tableSection()) and (tag == .tr or tag.tableSection())) return self.table;
        return null;
    }

    fn finish(self: *const Frame, flow: *Flow) void {
        if (self.block) |block| Box.end(flow, block, self.tag);
        if (self.inline_box) |box| Box.endInline(flow, box);
        flow.advanceInline(self.inline_end);
        if (self.table) |table| switch (self.tag) {
            .td, .th => table.endCell(flow),
            .tr => table.endRow(flow),
            else => {},
        };
    }
};

fn placeAbsolute(flow: *Flow, frames: *std.ArrayList(Frame)) !void {
    var index: usize = 0;
    while (index < flow.positioned.items.len) : (index += 1) {
        const item = flow.positioned.items[index];
        flow.clip = item.clip;
        const bounds = if (item.parent.containing) |box| box.* else Rect{ .x = 0, .y = 0, .width = flow.viewport, .height = flow.height };
        const node = flow.document.get(item.id);
        var style = flow.document.cascade(item.id, flow.viewport);
        const font = typography.styledFont(node, style, item.parent.font);
        const left = if (style.left) |v| v.resolve(font.size, bounds.width) else 0;
        const right = if (style.right) |v| v.resolve(font.size, bounds.width) else 0;
        const top = style.top.?.resolve(font.size, bounds.height);
        const margins = style.margins(font.size, bounds.width, 0);
        const extra = if (style.border_box orelse (node.control != null)) 0 else sizing.horizontalInsets(style, font, bounds.width, 0);
        const room = @max(1, bounds.width - left - right - margins.left - margins.right);
        const desired = if (style.width) |w| w.resolve(font.size, bounds.width) + extra else if (style.left != null and style.right != null)
            room
        else if (node.control != null) control: {
            const data = try sizing.measureControl(flow, item.id, style, font, room, false);
            defer data.deinit(flow.allocator);
            break :control data.width;
        } else sizing.intrinsicSize(flow, item.id, style, item.parent.font, room).preferred;
        const used = @max(1, @min(desired, room, sizing.maxWidth(style, font, bounds.width) + extra));
        const x = bounds.x + (if (style.left != null) left + margins.left else bounds.width - right - used - margins.right);
        flow.setFlowBounds(x, x + used, bounds.y + top + margins.top);
        flow.alignment = .left;
        // The subtree gets the space left after resolving its offsets and margins.
        style.margin_left = .{ .value = 0 };
        style.margin_right = style.margin_left;
        style.margin_top = style.margin_left;
        style.margin_bottom = style.margin_left;
        style.width = if (node.control != null) .{ .value = flow.available() } else null;
        style.max_width = null;
        if (style.display != .flex) style.display = .block;
        const root = try enter(flow, item.id, &.{ .context = item.parent }, &style);
        try walk(flow, frames, root);
        flow.breakLine();
        flow.height = @max(flow.height, flow.y + margins.bottom);
    }
}

fn walk(flow: *Flow, frames: *std.ArrayList(Frame), root: ?Frame) !void {
    try frames.append(flow.allocator, root orelse return);
    while (frames.items.len != 0) {
        const frame = &frames.items[frames.items.len - 1];
        const id = frame.next(flow) orelse {
            frame.finish(flow);
            _ = frames.pop();
            continue;
        };
        if (try enter(flow, id, frame, null)) |child| {
            try frames.append(flow.allocator, child);
        } else if (frame.rows != null) flow.breakLine();
    }
}

fn enter(flow: *Flow, id: NodeId, parent: *const Frame, placed: ?*const css.Style) !?Frame {
    const inherited = parent.context.font;
    const parent_target = parent.context.target;
    const node = flow.document.get(id);
    if (sizing.skipNode(node)) return null;
    if (node.tag == .text) {
        try flow.words(node.text, inherited, parent_target);
        return null;
    }
    var style = if (placed) |resolved| resolved.* else flow.styleFor(id);
    if (style.suppressed() or (placed == null and try flow.deferAbsolute(id, style, parent.context))) return null;
    if (node.tag == .table and parent.tag == .center and style.margin_left == null and style.margin_right == null) {
        style.margin_left = .{ .unit = .auto, .value = 0 };
        style.margin_right = style.margin_left;
    }
    const font = typography.styledFont(node, style, inherited);
    const target = if (node.tag == .a or node.tag == .label or (parent_target == null and node.id.len != 0))
        id
    else
        parent_target;
    if (std.mem.eql(u8, node.name, "svg")) {
        try replaced.inlineSvg(flow, id, font, target);
        return null;
    }
    const height = resolveHeight(style.height, font, parent, placed != null);
    if (node.control != null) {
        try replaced.layoutControl(flow, id, style, font, parent.rows != null, height);
        return null;
    }
    if (node.tag == .br) {
        flow.line_height = @max(flow.line_height, font.lineHeight());
        flow.breakLine();
        return null;
    }

    const table = parent.childTable(node.tag);
    const cell = if (node.tag.tableCell()) table else null;
    if (cell) |grid| grid.beginCell(flow, node.columnSpan());
    const row_width: ?f32 = if (parent.rows) |rows| rows.right - rows.left else null;
    var box = Box.resolve(node.tag, style, font, height, flow.available(), row_width, cell);
    const inline_box = try box.place(flow, id, style, inherited, font);
    try flow.recordAnchor(id, flow.y);
    const block = box.kind != .inline_content;
    if (node.tag == .img) {
        try replaced.layoutImage(flow, node, style, font, target, box);
        if (block) {
            flow.breakLine();
            flow.y += box.margin.bottom;
        } else flow.advanceInline(box.margin.right + box.inset.right);
        return null;
    }

    var frame: Frame = .{
        .tag = node.tag,
        .context = .{ .font = font, .target = target, .containing = parent.context.containing },
        .next_child = if (node.replacement == null) node.first else null,
        .list = parent.list,
        .table = table,
        .inline_end = if (block) 0 else box.margin.right + box.inset.right,
        .inline_box = inline_box,
    };
    if (node.tag == .tr and table != null) try table.?.beginRow(flow, style, height orelse 0);
    if (block) frame.block = try box.begin(flow, &frame.context, node, style, cell);
    if (node.tag == .ol or node.tag == .ul) {
        frame.list = try flow.allocator.create(List);
        frame.list.?.* = .{ .ordered = node.tag == .ol, .marker = style.list_marker orelse true };
    }
    if (node.tag == .li and block and frame.list != null) {
        const scope = frame.list.?;
        scope.count += 1;
        if (style.list_marker orelse scope.marker) {
            const marker = if (scope.ordered) try std.fmt.allocPrint(flow.allocator, "{d}. ", .{scope.count}) else "• ";
            try flow.words(marker, font, target);
        }
    }
    if (node.tag == .table) frame.table = try Table.begin(flow, node, font);
    const container = if (style.inline_container == true) flow.available() else flow.document.containerWidth(id);
    if (container) |width_px| try flow.document.setChildContainer(id, width_px);
    if (node.replacement) |text| {
        try flow.words(text, font, target);
    } else if (box.rows) {
        frame.rows = try Rows.plan(flow, node, style, frame.context, frame.block.?.content_height);
    }
    return frame;
}

fn resolveHeight(length: ?css.Length, font: Font, parent: *const Frame, placed: bool) ?f32 {
    const value = length orelse return null;
    if (value.unit != .percent) return value.resolve(font.size, 0);
    const reference = if (placed)
        (parent.context.containing orelse return null).height
    else
        (parent.block orelse return null).content_height orelse return null;
    return value.resolve(font.size, reference);
}
