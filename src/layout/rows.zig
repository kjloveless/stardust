//! Flex and grid both place items into horizontal slots before measuring
//! their heights. Each call to next closes the previous item and positions
//! the cursor for the next child in visual order.
const std = @import("std");
const css = @import("../css/style.zig");
const html = @import("../html/document.zig");
const Flow = @import("flow.zig");
const sizing = @import("sizing.zig");
const typography = @import("text.zig");
const Font = typography.Font;
const NodeId = html.NodeId;
const Rows = @This();

items: []Item,
left: f32,
right: f32,
top: f32,
bottom: f32,
row_gap: f32,
line_start: usize = 0,
line_height: ?f32,
index: usize = 0,

pub fn next(self: *Rows, flow: *Flow) ?NodeId {
    if (self.index != 0) {
        self.items[self.index - 1].bottom = flow.y;
        self.bottom = @max(self.bottom, flow.y);
    }
    if (self.index == self.items.len) {
        self.finishLine(flow);
        flow.setFlowBounds(self.left, self.right, self.bottom);
        return null;
    }
    const item = &self.items[self.index];
    if (self.index != 0 and item.starts_line) {
        self.finishLine(flow);
        self.top = self.bottom + self.row_gap;
        self.bottom = self.top;
    }
    self.index += 1;
    const x = self.left + item.offset;
    flow.setFlowBounds(x, x + item.width, self.top);
    item.start = flow.start;
    return item.id;
}

// The tallest item's height is only known at the end of the row.
fn finishLine(self: *Rows, flow: *Flow) void {
    const bottom = if (self.line_height) |height| self.top + height else self.bottom;
    var end = flow.mark();
    var i = self.index;
    while (i > self.line_start) {
        i -= 1;
        const item = self.items[i];
        const dy = item.alignment.offset(bottom - item.bottom);
        if (dy != 0) flow.translate(item.start, end, 0, dy);
        end = item.start;
    }
    self.line_start = self.index;
}

const Item = struct {
    fn outerWidth(self: Item) f32 {
        return self.margin_left + self.width + self.margin_right;
    }

    fn weight(self: Item, growing: bool) f32 {
        if (growing) return if (self.width < self.max_width) self.grow else 0;
        return if (self.width > self.min_width) self.shrink * self.width else 0;
    }

    fn earlier(_: void, left: Item, right: Item) bool {
        return left.order < right.order;
    }

    order: i32,
    id: NodeId,
    width: f32,
    min_width: f32,
    max_width: f32,
    grow: f32 = 0,
    shrink: f32 = 0,
    margin_left: f32 = 0,
    margin_right: f32 = 0,
    auto_left: bool = false,
    auto_right: bool = false,
    offset: f32 = 0,
    starts_line: bool = false,
    alignment: css.Align,
    start: Flow.Mark = .{},
    bottom: f32 = 0,
};

// Both formats visit children in document order, then lay them out
// in stable row order (grid) or CSS order (flex).
pub fn plan(flow: *Flow, node: *const html.Node, style: css.Style, parent: Flow.Inherited, height: ?f32) !*Rows {
    const available = flow.available();
    const font = parent.font;
    const grid = style.display == .grid;
    const column = !grid and style.direction == .column;
    const wrap = style.wrap orelse false;
    const columns = if (grid) style.grid_columns orelse 1 else 1;
    const n: f32 = @floatFromInt(columns);
    const gap = if (style.column_gap) |v| @min(available / n, v.resolve(font.size, available)) else 0;
    const row_gap = if (style.row_gap) |v| v.resolve(font.size, available) else 0;
    var cursor = GridCursor{ .columns = columns, .gap = gap, .pitch = (available + gap) / n };
    var list: std.ArrayList(Item) = .empty;
    var sorted = true;
    var child = node.first;
    while (child) |id| : (child = flow.document.get(id).next) {
        const child_style = sizing.itemStyle(flow, id, grid) orelse continue;
        if (try flow.deferAbsolute(id, child_style, parent)) continue;
        const item_font = typography.styledFont(flow.document.get(id), child_style, font);
        const own = child_style.align_self orelse .auto;
        const alignment = if (own != .auto) own else style.align_items orelse if (grid) css.Align.start else css.Align.stretch;
        const item = if (grid)
            cursor.place(id, child_style, item_font, alignment)
        else
            flexItem(flow, id, child_style, font, item_font, alignment, column);
        if (list.getLastOrNull()) |last| sorted = sorted and last.order <= item.order;
        try list.append(flow.allocator, item);
    }
    const items = list.items;
    if (!sorted) std.mem.sort(Item, items, {}, Item.earlier);
    if (grid) {
        for (items, 0..) |*item, i| item.starts_line = i == 0 or items[i - 1].order != item.order;
    } else if (!column) {
        placeFlexRows(items, available, gap, wrap, style.justify orelse .start);
    }
    const rows = try flow.allocator.create(Rows);
    rows.* = .{
        .items = items,
        .left = flow.left,
        .right = flow.right,
        .top = flow.y,
        .bottom = flow.y,
        .line_height = if (grid or column or wrap) null else height,
        .row_gap = if (grid) row_gap else @min(available, row_gap),
    };
    return rows;
}

const GridCursor = struct {
    columns: usize,
    gap: f32,
    pitch: f32,
    next: usize = 0,
    row: i32 = 1,

    fn place(self: *GridCursor, id: NodeId, style: css.Style, item_font: Font, alignment: css.Align) Item {
        const count = self.columns;
        const line = @min(count, style.grid_start orelse 0);
        const fixed_row = style.grid_row orelse 0;
        if (fixed_row != 0 and fixed_row != self.row) self.next = 0;
        var start = if (line == 0) self.next else line - 1;
        const span = @min(count, style.grid_span orelse 1);
        if (line == 0 and (start == count or start + span > count)) start = 0;
        // A fixed row permits overlap. Automatic placement wraps when
        // the next column is behind the cursor. Zero spans to the end.
        if (fixed_row != 0) self.row = fixed_row else if (start < self.next) self.row += 1;
        self.next = if (span == 0) count else @min(count, start + span);
        const room = @max(1, self.pitch * @as(f32, @floatFromInt(self.next - start)) - self.gap);
        const margins = style.margins(item_font.size, room, 0);
        const extra = if (style.border_box orelse false) 0 else sizing.horizontalInsets(style, item_font, room, 0);
        const wanted = if (style.width) |v| v.resolve(item_font.size, room) + extra else room;
        const used = @max(1, @min(room - margins.left - margins.right, wanted, sizing.maxWidth(style, item_font, room) + extra));
        return .{
            .id = id,
            .order = self.row,
            .width = used,
            .min_width = used,
            .max_width = used,
            .offset = self.pitch * @as(f32, @floatFromInt(start)) + sizing.marginOffset(style, margins, room, used),
            .alignment = alignment,
        };
    }
};

fn flexItem(flow: *const Flow, id: NodeId, style: css.Style, font: Font, item_font: Font, alignment: css.Align, column: bool) Item {
    const available = flow.available();
    const preferred = if (!column and style.basis != null and style.basis.? == .length)
        style.basis.?.length
    else
        style.width;
    const margins = style.margins(item_font.size, available, 0);
    const margin_left = @min(margins.left, @max(0, available - 1));
    const margin_right = @min(margins.right, @max(0, available - margin_left - 1));
    const item_space = @max(1, available - margin_left - margin_right);
    const stretch = column and alignment == .stretch;
    const content = if (stretch) sizing.IntrinsicSize{} else sizing.intrinsicSize(flow, id, style, font, available);
    const width_px = if (preferred) |length|
        @max(content.fallback, length.resolve(item_font.size, available))
    else if (stretch)
        item_space
    else
        content.preferred;
    const limit = @min(item_space, sizing.maxWidth(style, item_font, available));
    const min_width = sizing.flexMinimum(style, item_font, available, @min(limit, width_px), content.minimum);
    const minimum = @max(1, @min(min_width, item_space));
    const maximum = @max(minimum, limit);
    const base = std.math.clamp(width_px, minimum, maximum);
    return .{
        .id = id,
        .order = style.order orelse 0,
        .width = base,
        .min_width = minimum,
        .max_width = maximum,
        .grow = style.grow orelse 0,
        .shrink = style.shrink orelse 1,
        .margin_left = margin_left,
        .margin_right = margin_right,
        .auto_left = sizing.auto(style.margin_left),
        .auto_right = sizing.auto(style.margin_right),
        .offset = margin_left + if (column) alignment.offset(item_space - base) else 0,
        .alignment = if (column) .start else alignment,
        .starts_line = column,
    };
}

fn placeFlexRows(items: []Item, available: f32, gap: f32, wrap: bool, justify: css.Justify) void {
    if (!wrap) return placeFlexLine(items, available, gap, justify);
    var start: usize = 0;
    var occupied: f32 = 0;
    for (items, 0..) |item, i| {
        const width = item.outerWidth();
        if (i > start and occupied + gap + width > available + 0.01) {
            placeFlexLine(items[start..i], available, gap, justify);
            start = i;
            occupied = 0;
        }
        if (i != start) occupied += gap;
        occupied += width;
    }
    placeFlexLine(items[start..], available, gap, justify);
}

fn placeFlexLine(items: []Item, width: f32, gap: f32, justify: css.Justify) void {
    if (items.len == 0) return;
    items[0].starts_line = true;
    const gaps: f32 = @floatFromInt(items.len - 1);
    const usable = @max(@as(f32, @floatFromInt(items.len)), width - gaps * gap);
    var total: f32 = 0;
    var auto_edges: usize = 0;
    for (items) |item| {
        total += item.outerWidth();
        if (item.auto_left) auto_edges += 1;
        if (item.auto_right) auto_edges += 1;
    }
    // Redistribute remaining space only among items that can still move.
    // Freeze each item as it reaches a minimum or maximum, preserving the
    // ratios among the other items (including scaled flex-shrink factors).
    const growing = total < usable;
    while (@abs(usable - total) > 0.01) {
        var weights: f32 = 0;
        for (items) |item| weights += item.weight(growing);
        if (weights == 0) break;
        const delta = usable - total;
        total = 0;
        var constrained = false;
        for (items) |*item| {
            const wanted = item.width + delta * item.weight(growing) / weights;
            item.width = std.math.clamp(wanted, item.min_width, item.max_width);
            constrained = constrained or wanted != item.width;
            total += item.outerWidth();
        }
        if (!constrained) break;
    }
    // Auto margins absorb positive free space before justify-content.
    const free = @max(0, width - total - gap * gaps);
    const share = if (auto_edges == 0) 0 else free / @as(f32, @floatFromInt(auto_edges));
    const remaining = if (auto_edges == 0) free else 0;
    var offset: f32 = switch (justify) {
        .start, .space_between => 0,
        .space_around => remaining / (2 * (gaps + 1)),
        .space_evenly => remaining / (gaps + 2),
        .center => remaining / 2,
        .end => remaining,
    };
    const separation = gap + switch (justify) {
        .space_between => if (gaps > 0) remaining / gaps else 0,
        .space_around => offset * 2,
        .space_evenly => offset,
        else => 0,
    };
    for (items) |*item| {
        if (item.auto_left) item.margin_left = share;
        if (item.auto_right) item.margin_right = share;
        item.offset = offset + item.margin_left;
        offset += item.outerWidth() + separation;
    }
}
