const std = @import("std");
const html = @import("../html/document.zig");
const css = @import("../css/style.zig");
const forms = @import("../html/forms.zig");
const svg = @import("../images/svg.zig");
const Allocator = std.mem.Allocator;
const NodeId = html.NodeId;

const typography = @import("text.zig");
const Font = typography.Font;
const Measure = typography.Measure;
const styledFont = typography.styledFont;
const Sizing = @This();

allocator: Allocator,
document: *const html.Document,
measure: Measure,
viewport: f32,

pub const Table = struct {
    edges: []const f32,
    spacing: f32,
    padding: f32,
};

pub fn skipNode(node: *const html.Node) bool {
    return node.tag.invisible() and !std.mem.eql(u8, node.name, "svg");
}

pub const Graphic = struct {
    id: NodeId,
    view: svg.ViewBox,
    width: f32,
    height: f32,
    fill: u32,
    color: u32,
};

pub fn svgGraphic(self: *const Sizing, id: NodeId, font: Font, width_px: f32, height_px: f32) ?Graphic {
    const node = self.document.get(id);
    const style = self.document.cascade(id, self.viewport);
    if (style.suppressed() or style.visible == false or node.replacement != null) return null;
    const view = svg.ViewBox.parse(node.getAttribute("viewbox") orelse return null) catch return null;
    const ratio: f32 = @floatCast(view.size[0] / view.size[1]);
    var w = @min(width_px, if (style.width) |v| v.resolve(font.size, width_px) else @as(f32, @floatCast(view.size[0])));
    const h = @min(height_px, if (style.height) |v| v.resolve(font.size, height_px) else w / ratio);
    if (style.width == null) w = @min(width_px, h * ratio);
    if (w <= 0 or h <= 0 or style.opacity == 0) return null;
    const fill = svgFill(node, style, font.color, 0xff000000);
    return .{ .id = id, .view = view, .width = w, .height = h, .fill = fill, .color = font.color };
}

pub fn svgFill(node: *const html.Node, style: css.Style, current: u32, fallback: u32) u32 {
    const attr = node.getAttribute("fill") orelse "";
    return style.fill orelse if (std.ascii.eqlIgnoreCase(attr, "currentColor")) style.color orelse current else css.paint(attr) orelse fallback;
}

// Descend through an icon-only button's wrappers, preserving the button
// itself as the only activation and focus target.
pub fn buttonGraphic(self: *const Sizing, id: NodeId, font: Font, available: f32) ?Graphic {
    if (self.document.get(id).tag != .button) return null;
    var parent = id;
    while (true) {
        const wrapper = self.document.get(parent);
        if (wrapper.replacement != null) return null;
        var child = wrapper.first;
        var content: ?NodeId = null;
        while (child) |index| : (child = self.document.get(index).next) {
            const node = self.document.get(index);
            if (node.tag == .text and std.mem.trim(u8, node.text, " \t\r\n\x0c").len == 0) continue;
            if (node.hidden or skipNode(node)) continue;
            if (node.tag == .text) return null;
            const style = self.document.cascade(index, self.viewport);
            if (style.suppressed() or style.visible == false) continue;
            if (content != null) return null;
            content = index;
        }
        parent = content orelse return null;
        if (std.mem.eql(u8, self.document.get(parent).name, "svg")) return self.svgGraphic(parent, font, available, available);
    }
}

pub fn controlWidth(self: *const Sizing, id: NodeId, control: *const html.Control, style: css.Style, font: Font, available: f32) f32 {
    if (control.kind != .hidden and style.width != null) return @max(1, style.width.?.resolve(font.size, available));
    return switch (control.kind) {
        .hidden => 0,
        .checkbox, .radio => @max(16, font.size),
        .multiline => 320,
        .select => 166,
        .text, .password => 220,
        .unsupported => 136,
        .button, .submit, .reset => measured: {
            const icon = self.buttonGraphic(id, font, available);
            const extra = horizontalInsets(style, font, available, if (icon == null) 12 else 8);
            if (icon) |graphic| break :measured graphic.width + extra;
            const label = forms.buttonText(self.document, self.allocator, id, self.viewport) catch break :measured 90;
            defer self.allocator.free(label);
            break :measured if (label.len > 256) available else self.measure(label, font) + extra;
        },
    };
}

pub const IntrinsicSize = struct {
    preferred: f32 = 0,
    minimum: f32 = 0,
    fallback: f32 = 0,
    control_width: f32 = 0,
};

pub fn intrinsicSize(self: *const Sizing, root: NodeId, root_style: css.Style, inherited: Font, available: f32) IntrinsicSize {
    return self.intrinsicItem(root, root_style, inherited, available, 0);
}

// Adjacent items in a nested row contribute their combined widths.
// Fall back to the iterative block measurement for very deep nesting.
fn intrinsicItem(self: *const Sizing, id: NodeId, style: css.Style, inherited: Font, available: f32, depth: usize) IntrinsicSize {
    const node = self.document.get(id);
    if (depth >= 32 or (style.display != .flex and style.display != .inline_flex) or
        style.direction == .column or node.control != null or node.replacement != null or node.first == null)
        return self.measureContent(id, style, inherited, available, depth);

    const font = styledFont(node, style, inherited);
    const gap = if (style.column_gap) |v| v.resolve(font.size, available) else 0;
    const inset = horizontalInsets(style, font, available, 0);
    var result: IntrinsicSize = .{};
    var child = node.first;
    var first = true;
    while (child) |key| : (child = self.document.get(key).next) {
        const part = self.document.get(key);
        if (skipNode(part) or (part.tag == .text and std.mem.trim(u8, part.text, " \t\r\n\x0c").len == 0)) continue;
        const patch = if (part.tag == .text) css.Style{} else self.document.cascade(key, self.viewport);
        if (patch.suppressed() or patch.position == .absolute or patch.position == .fixed or
            (part.control != null and part.control.?.kind == .hidden)) continue;
        const size = self.intrinsicItem(key, patch, font, available, depth + 1);
        const child_font = styledFont(part, patch, font);
        const margins = patch.margins(child_font.size, available, 0);
        const extra = margins.left + margins.right;
        const separation = if (first) 0 else gap;
        first = false;
        const preferred = if (patch.width) |w| @max(size.fallback, w.resolve(child_font.size, available)) else size.preferred;
        const limit = maxWidth(patch, child_font, available);
        const basis = @min(limit, preferred);
        const minimum = flexMinimum(patch, child_font, available, basis, size.minimum);
        result.preferred += basis + extra + separation;
        const required = if (patch.shrink == 0) basis else minimum;
        if (style.wrap orelse false) {
            result.minimum = @max(result.minimum, required + extra);
        } else result.minimum += required + extra + separation;
        result.fallback = @max(result.fallback, size.fallback);
        result.control_width = @max(result.control_width, size.control_width);
    }
    result.preferred += inset;
    result.minimum += inset;
    return result;
}

pub fn flexMinimum(style: css.Style, font: Font, available: f32, basis: f32, content: f32) f32 {
    if (style.min_width) |w| if (w.unit != .auto) return w.resolve(font.size, available);
    if ((style.overflow_x orelse css.Overflow.visible).scrollable()) return 0;
    return @min(basis, content);
}

fn measureContent(self: *const Sizing, root: NodeId, root_style: css.Style, inherited: Font, available: f32, depth: usize) IntrinsicSize {
    const Entry = struct { id: NodeId, inherited: Font, outer: f32 = 0 };
    var pending: [32]Entry = undefined;
    var count: usize = 0;
    var cursor: ?Entry = .{ .id = root, .inherited = inherited };
    var result: IntrinsicSize = .{};
    var line: f32 = 0;
    var pending_space = false;
    // The stack bounds nesting, not the number of siblings. A header
    // with many hidden descendants must not truncate the measurement.
    while (cursor) |entry| {
        if (line >= available or result.preferred >= available) break;
        const node = self.document.get(entry.id);
        const style = if (entry.id == root) root_style else if (node.tag == .text) css.Style{} else self.document.cascade(entry.id, self.viewport);
        const font = styledFont(node, style, entry.inherited);
        cursor = if (entry.id != root and node.next != null)
            .{ .id = node.next.?, .inherited = entry.inherited, .outer = entry.outer }
        else
            null;

        defer if (cursor == null and count > 0) {
            count -= 1;
            cursor = pending[count];
        };

        if (std.mem.eql(u8, node.name, "svg")) {
            if (self.svgGraphic(entry.id, font, available, self.viewport)) |icon| {
                line += icon.width;
                result.minimum = @max(result.minimum, icon.width + entry.outer);
            }
            continue;
        }
        if (node.tag.invisible() or style.suppressed()) continue;

        const block = style.display == .block or style.display == .flex or
            (style.display == null and node.tag.block());
        if (block or node.tag == .br) {
            result.preferred = @max(result.preferred, line);
            line = entry.outer;
            pending_space = false;
        }
        // A row inside a normal-flow wrapper still contributes the
        // combined intrinsic width of its items, including gaps.
        if (entry.id != root and depth < 32 and (style.display == .flex or style.display == .inline_flex) and
            style.direction != .column and style.width == null and node.control == null)
        {
            const size = self.intrinsicItem(entry.id, style, entry.inherited, available, depth + 1);
            const margins = style.margins(font.size, available, 0);
            const extra = margins.left + margins.right;
            line += size.preferred + extra;
            result.minimum = @max(result.minimum, size.minimum + entry.outer + extra);
            result.fallback = @max(result.fallback, size.fallback);
            continue;
        }
        var outer = entry.outer;
        if (entry.id != root and node.tag != .text) {
            const margins = style.margins(font.size, available, 0);
            const extra = if (node.control != null) 0 else horizontalInsets(style, font, available, 0);
            line += margins.left + margins.right;
            if (block) outer += margins.left + margins.right + extra;
            // Definite widths constrain the contribution of a nested
            // block to its parent's intrinsic size.
            if (block and style.width != null and style.width.?.unit != .percent) {
                const width_px = style.width.?.resolve(font.size, available) + if (style.border_box orelse false) @as(f32, 0) else extra;
                line += width_px;
                result.minimum = @max(result.minimum, width_px + margins.left + margins.right + entry.outer);
                continue;
            }
            line += extra;
        }
        if (node.control) |control| {
            const preferred = self.controlWidth(entry.id, control, style, font, available);
            line += preferred;
            // A wrapping button can shrink to its longest word. Its
            // preferred width can be a percentage of the whole row.
            var minimum = preferred;
            if (node.tag == .button and font.wrap_text) {
                if (forms.buttonText(self.document, self.allocator, entry.id, self.viewport)) |label| {
                    defer self.allocator.free(label);
                    var words_it = std.mem.tokenizeAny(u8, label, " \t\r\n");
                    var longest: f32 = 0;
                    while (words_it.next()) |word| longest = @max(longest, if (word.len > 256) available else self.measure(word, font));
                    if (longest > 0) minimum = @min(preferred, longest + available - buttonLabelWidth(style, font, available));
                } else |_| {}
            }
            result.minimum = @max(result.minimum, @min(minimum, available));
            result.control_width = @max(result.control_width, @min(line, available));
            continue;
        }
        const reserved = node.image_pending and node.image == null and node.vector == null and style.width != null and style.height != null;
        if (reserved) {
            const w = style.width.?.resolve(font.size, available);
            line += w;
            result.minimum = @max(result.minimum, w);
        }
        const fallback = node.tag == .img and node.image == null and node.vector == null and !reserved;
        const text = node.replacement orelse if (fallback) node.alt else node.text;
        if (node.vector) |vector| {
            const w = if (style.width) |v| v.resolve(font.size, available) else vector.width;
            line += w;
            result.minimum = @max(result.minimum, w + outer);
        }
        if (node.image) |graphic| {
            const height = if (style.height) |h| (if (h.unit == .percent) null else h.resolve(font.size, 0)) else null;
            const width_px = imageWidth(graphic, style, font, available, height);
            line += width_px;
            result.minimum = @max(result.minimum, width_px);
        }
        var offset: usize = 0;
        while (offset < text.len) {
            if (std.ascii.isWhitespace(text[offset])) {
                pending_space = true;
                offset += 1;
                continue;
            }
            const start = offset;
            while (offset < text.len and !std.ascii.isWhitespace(text[offset])) : (offset += 1) {}
            const word = text[start..offset];
            const width_px = if (word.len <= 256) self.measure(word, font) else available;
            if (pending_space and line > 0) line += self.measure(" ", font);
            pending_space = false;
            line += width_px;
            const min_word = if (font.wrap_anywhere and font.wrap_text) self.measure(word[0..typography.sequenceLength(word[0])], font) else width_px;
            result.minimum = @max(result.minimum, min_word + outer);
            if (fallback) result.fallback = @max(result.fallback, width_px);
            if (line >= available) break;
        }
        if (node.replacement == null) {
            if (node.first) |child| {
                if (cursor) |sibling| {
                    if (count == pending.len) break;
                    pending[count] = sibling;
                    count += 1;
                }
                cursor = .{ .id = child, .inherited = font, .outer = outer };
            }
        }
    }
    const font = styledFont(self.document.get(root), root_style, inherited);
    // Native control measurements already include the border and padding.
    const insets = if (self.document.get(root).control != null) 0 else @ceil(horizontalInsets(root_style, font, available, 0));
    result.preferred = @ceil(@max(result.preferred, line)) + insets;
    result.minimum = if (font.wrap_text) @ceil(result.minimum) + insets else result.preferred;
    if (result.fallback > 0) result.fallback = @ceil(result.fallback) + insets;
    return result;
}

const Column = struct {
    minimum: f32 = 0,
    preferred: f32 = 0,
    specified: bool = false,
};
const Span = struct { start: usize, end: usize, size: Column };

// Measure ordinary cells first. A spanning cell contributes only the
// deficit beyond the combined widths of the columns it covers.
pub fn tableGrid(self: *const Sizing, node: *const html.Node, available: f32, font: Font) !Table {
    const padding = if (node.dimension("cellpadding")) |n| n.value else 1;
    var spacing = if (node.dimension("cellspacing")) |n| n.value else 0;
    var columns: std.ArrayList(Column) = .empty;
    defer columns.deinit(self.allocator);
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(self.allocator);
    var child = node.first;
    while (child) |id| : (child = self.document.get(id).next) {
        const item = self.document.get(id);
        if (item.tag == .tr) {
            try self.measureColumns(id, font, available, padding, &columns, &spans);
        } else if (item.tag.tableSection()) {
            const section = self.document.cascade(id, self.viewport);
            if (section.suppressed()) continue;
            const section_font = styledFont(item, section, font);
            var row = item.first;
            while (row) |row_id| : (row = self.document.get(row_id).next) {
                if (self.document.get(row_id).tag == .tr)
                    try self.measureColumns(row_id, section_font, available, padding, &columns, &spans);
            }
        }
    }
    const count: f32 = @floatFromInt(columns.items.len);
    spacing = @min(spacing, @max(0, (available - count) / (count + 1)));
    const room = available - spacing * (count + 1);
    for (spans.items) |span| {
        const covered = columns.items[span.start..span.end];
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
    for (columns.items) |*col| {
        col.minimum = @max(1, col.minimum);
        col.preferred = @max(col.minimum, col.preferred);
        minimum += col.minimum;
        preferred += col.preferred;
        if (!col.specified) flexible += col.preferred;
    }
    const edges = try self.allocator.alloc(f32, columns.items.len + 1);
    edges[0] = spacing;
    for (columns.items, 0..) |col, i| {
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
    if (columns.items.len > 0) edges[columns.items.len] = available;
    return .{ .edges = edges, .padding = padding, .spacing = spacing };
}

fn measureColumns(self: *const Sizing, row_id: NodeId, inherited: Font, available: f32, padding: f32, columns: *std.ArrayList(Column), spans: *std.ArrayList(Span)) !void {
    const row_style = self.document.cascade(row_id, self.viewport);
    if (row_style.suppressed()) return;
    const row = self.document.get(row_id);
    const font = styledFont(row, row_style, inherited);
    var column: usize = 0;
    var child = row.first;
    while (child) |id| : (child = self.document.get(id).next) {
        const cell = self.document.get(id);
        if (!cell.tag.tableCell()) continue;
        const style = self.document.cascade(id, self.viewport);
        if (style.suppressed()) continue;
        const end = column + cell.columnSpan();
        // Match the layout command budget even for sparse, empty grids.
        if (end > 100000) return error.LayoutTooLarge;
        if (end > columns.items.len) try columns.appendNTimes(self.allocator, .{}, end - columns.items.len);
        const content = self.intrinsicSize(id, style, font, available);
        const cell_font = styledFont(cell, style, font);
        const extra = (if (style.padding_left == null) padding else 0) + (if (style.padding_right == null) padding else 0);
        var size = Column{ .minimum = content.minimum + extra, .preferred = content.preferred + extra };
        if ((style.overflow_x orelse css.Overflow.visible).clips() and style.white_space == .nowrap) {
            size.minimum = extra;
        }
        if (style.width) |w| {
            const inset = if (style.border_box orelse false) 0 else horizontalInsets(style, cell_font, available, padding);
            const requested = w.resolve(cell_font.size, available) + inset;
            if (w.unit != .percent) size.minimum = @max(size.minimum, requested);
            size.preferred = @max(size.preferred, requested);
            size.specified = true;
        }
        if (end == column + 1) {
            const col = &columns.items[column];
            col.minimum = @max(col.minimum, size.minimum);
            col.preferred = @max(col.preferred, size.preferred);
            col.specified = col.specified or size.specified;
        } else {
            try spans.append(self.allocator, .{ .start = column, .end = end, .size = size });
        }
        column = end;
    }
}

pub fn imageWidth(item: html.Image, style: css.Style, font: Font, available: f32, height: ?f32) f32 {
    if (style.width) |w| return w.resolve(font.size, available);
    if (height) |h| return h * item.width / item.height;
    return item.width;
}

pub fn horizontalInsets(style: css.Style, font: Font, available: f32, fallback: f32) f32 {
    const pad = style.padding(font.size, available, fallback);
    return pad.left + pad.right + 2 * borderSize(style, font);
}

pub fn borderSize(style: css.Style, font: Font) f32 {
    return if (style.border_width) |length| @min(12, length.resolve(font.size, font.size)) else 0;
}

pub fn maxWidth(style: css.Style, font: Font, available: f32) f32 {
    const limit = style.max_width orelse return available;
    return if (limit.unit == .auto) available else limit.resolve(font.size, available);
}

pub fn buttonLabelWidth(style: css.Style, font: Font, width: f32) f32 {
    return @max(0, width - horizontalInsets(style, font, width, 7));
}
