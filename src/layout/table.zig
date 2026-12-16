//! Measure columns once, then reuse the cell buffer for each row. A nested
//! table gets its own cursor, so it cannot change its parent's column or height.
const std = @import("std");
const html = @import("../html/document.zig");
const css = @import("../css/style.zig");
const Flow = @import("flow.zig");
const sizing = @import("sizing.zig");
const typography = @import("text.zig");
const Font = typography.Font;
const styledFont = typography.styledFont;
const NodeId = html.NodeId;
const Table = @This();

edges: []const f32,
spacing: f32,
padding: f32,
row: Row = undefined,
cells: std.ArrayList(Cell) = .empty,

const Column = struct {
    minimum: f32 = 0,
    preferred: f32 = 0,
    specified: bool = false,
};
const Span = struct { start: usize, end: usize, size: Column };

// Measure ordinary cells first. A spanning cell contributes only the
// deficit beyond the combined widths of the columns it covers.
pub fn begin(flow: *Flow, node: *const html.Node, font: Font) !*Table {
    const available = flow.available();
    const padding = if (node.dimension("cellpadding")) |n| n.value else 1;
    const desired = if (node.dimension("cellspacing")) |n| n.value else 0;
    var sizes: Measurements = .{ .padding = padding };
    defer sizes.columns.deinit(flow.allocator);
    defer sizes.spans.deinit(flow.allocator);
    var child = node.first;
    while (child) |id| : (child = flow.document.get(id).next) {
        const item = flow.document.get(id);
        if (item.tag == .tr) {
            try sizes.addRow(flow, id, font);
        } else if (item.tag.tableSection()) {
            const section = flow.document.cascade(id, flow.viewport);
            if (section.suppressed()) continue;
            const section_font = styledFont(item, section, font);
            var row = item.first;
            while (row) |row_id| : (row = flow.document.get(row_id).next) {
                if (flow.document.get(row_id).tag == .tr)
                    try sizes.addRow(flow, row_id, section_font);
            }
        }
    }
    const edges = try flow.allocator.alloc(f32, sizes.columns.items.len + 1);
    const count: f32 = @floatFromInt(sizes.columns.items.len);
    const spacing = @min(desired, @max(0, (available - count) / (count + 1)));
    resolveEdges(sizes.columns.items, sizes.spans.items, available, spacing, edges);
    const table = try flow.allocator.create(Table);
    table.* = .{ .edges = edges, .padding = padding, .spacing = spacing };
    flow.y += spacing;
    return table;
}

const Measurements = struct {
    columns: std.ArrayList(Column) = .empty,
    spans: std.ArrayList(Span) = .empty,
    padding: f32,

    fn addRow(self: *Measurements, flow: *const Flow, row_id: NodeId, inherited: Font) !void {
        const available = flow.available();
        const padding = self.padding;
        const row_style = flow.document.cascade(row_id, flow.viewport);
        if (row_style.suppressed()) return;
        const row = flow.document.get(row_id);
        const font = styledFont(row, row_style, inherited);
        var column: usize = 0;
        var child = row.first;
        while (child) |id| : (child = flow.document.get(id).next) {
            const cell = flow.document.get(id);
            if (!cell.tag.tableCell()) continue;
            const style = flow.document.cascade(id, flow.viewport);
            if (style.suppressed()) continue;
            const end = column + cell.columnSpan();
            // Match the layout command budget even for sparse, empty grids.
            if (end > Flow.max_commands) return error.LayoutTooLarge;
            if (end > self.columns.items.len) try self.columns.appendNTimes(flow.allocator, .{}, end - self.columns.items.len);
            const content = sizing.intrinsicSize(flow, id, style, font, available);
            const cell_font = styledFont(cell, style, font);
            const extra = (if (style.padding_left == null) padding else 0) + (if (style.padding_right == null) padding else 0);
            var size = Column{ .minimum = content.minimum + extra, .preferred = content.preferred + extra };
            if ((style.overflow_x orelse css.Overflow.visible).clips() and style.white_space == .nowrap) {
                size.minimum = extra;
            }
            if (style.width) |w| {
                const inset = if (style.border_box orelse false) 0 else sizing.horizontalInsets(style, cell_font, available, padding);
                const requested = w.resolve(cell_font.size, available) + inset;
                if (w.unit != .percent) size.minimum = @max(size.minimum, requested);
                size.preferred = @max(size.preferred, requested);
                size.specified = true;
            }
            if (end == column + 1) {
                const col = &self.columns.items[column];
                col.minimum = @max(col.minimum, size.minimum);
                col.preferred = @max(col.preferred, size.preferred);
                col.specified = col.specified or size.specified;
            } else {
                try self.spans.append(flow.allocator, .{ .start = column, .end = end, .size = size });
            }
            column = end;
        }
    }
};

// Interpolate between minimum and preferred widths. Once all columns
// fit, only columns without an explicit width share the extra space.
fn resolveEdges(columns: []Column, spans: []const Span, available: f32, spacing: f32, edges: []f32) void {
    const count: f32 = @floatFromInt(columns.len);
    const room = available - spacing * (count + 1);
    for (spans) |span| {
        const covered = columns[span.start..span.end];
        const n: f32 = @floatFromInt(covered.len);
        inline for (.{ "minimum", "preferred" }) |field| {
            var deficit = @field(span.size, field) - spacing * (n - 1);
            for (covered) |col| deficit -= @field(col, field);
            if (deficit > 0) {
                for (covered) |*col| @field(col, field) += deficit / n;
            }
        }
    }
    var minimum: f32 = 0;
    var preferred: f32 = 0;
    var flexible: f32 = 0;
    for (columns) |*col| {
        col.minimum = @max(1, col.minimum);
        col.preferred = @max(col.minimum, col.preferred);
        minimum += col.minimum;
        preferred += col.preferred;
        if (!col.specified) flexible += col.preferred;
    }
    edges[0] = spacing;
    for (columns, 0..) |col, i| {
        const col_width = if (room < minimum)
            room * col.minimum / minimum
        else if (room < preferred)
            col.minimum + (room - minimum) * (col.preferred - col.minimum) / (preferred - minimum)
        else if (flexible == 0)
            room * col.preferred / preferred
        else if (col.specified)
            col.preferred
        else
            col.preferred + (room - preferred) * col.preferred / flexible;
        edges[i + 1] = edges[i] + col_width + spacing;
    }
    if (columns.len > 0) edges[columns.len] = available;
}

const Cell = struct {
    start: Flow.Mark,
    end: Flow.Mark = .{},
    bottom: f32 = 0,
    alignment: css.VerticalAlign,
    box_index: ?usize,
    clip: ?*Flow.Clip,
};

const Row = struct {
    alignment: css.VerticalAlign = .middle,
    left: f32,
    right: f32,
    top: f32,
    bottom: f32,
    background: ?usize,
    next_column: usize = 0,
};

pub fn beginRow(self: *Table, flow: *Flow, style: css.Style, minimum: f32) !void {
    flow.breakLine();
    self.cells.clearRetainingCapacity();
    const color = style.background orelse 0;
    const index = flow.commands.items.len;
    if (color != 0) try flow.append(.{
        .rect = .{ .x = flow.left, .y = flow.y, .width = flow.available(), .height = 0 },
        .content = .{ .box = .{ .background = color, .border = 0, .thickness = 0 } },
    });
    self.row = .{
        .left = flow.left,
        .right = flow.right,
        .top = flow.y,
        .bottom = flow.y + minimum,
        .background = if (color == 0) null else index,
        .alignment = style.vertical_align orelse .middle,
    };
}

pub fn beginCell(self: *Table, flow: *Flow, span: usize) void {
    const row = &self.row;
    const column = row.next_column;
    row.next_column += span;
    if (row.next_column < self.edges.len) {
        flow.setFlowBounds(row.left + self.edges[column], row.left + self.edges[row.next_column] - self.spacing, row.top);
    } else flow.setFlowBounds(row.left, row.right, row.top);
}

pub fn recordCell(self: *Table, flow: *Flow, align_y: ?css.VerticalAlign, height: f32, box: ?usize, clip: ?*Flow.Clip) !void {
    self.row.bottom = @max(self.row.bottom, self.row.top + height);
    try self.cells.append(flow.allocator, .{
        .start = flow.start,
        .alignment = align_y orelse self.row.alignment,
        .box_index = box,
        .clip = clip,
    });
}

pub fn endCell(self: *Table, flow: *Flow) void {
    self.row.bottom = @max(self.row.bottom, flow.y);
    const cell = &self.cells.items[self.cells.items.len - 1];
    cell.end = flow.mark();
    cell.bottom = flow.y;
}

pub fn endRow(self: *Table, flow: *Flow) void {
    const row = self.row;
    // Cell decorations fill the row. Only the contents move when
    // another cell establishes a taller row.
    for (self.cells.items) |cell| {
        const space = row.bottom - cell.bottom;
        if (space <= 0) continue;
        if (cell.box_index) |index| flow.commands.items[index].rect.height += space;
        if (cell.clip) |clip| clip.bottom += space;
        const dy = switch (cell.alignment) {
            .middle => space / 2,
            .bottom => space,
            .top, .baseline => 0,
        };
        if (dy != 0) flow.translate(cell.start, cell.end, 0, dy);
    }
    if (row.background) |index| flow.commands.items[index].rect.height = row.bottom - row.top;
    flow.setFlowBounds(row.left, row.right, row.bottom + self.spacing);
}
