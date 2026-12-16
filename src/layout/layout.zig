//! Layout.make places content and records drawing commands, anchors and hit
//! targets together. All positions are in document coordinates.
const std = @import("std");
const html = @import("../html/document.zig");
const css = @import("../css/style.zig");
const forms = @import("../html/forms.zig");
const svg = @import("../images/svg.zig");
const Allocator = std.mem.Allocator;
const NodeId = html.NodeId;

const typography = @import("text.zig");
const Sizing = @import("sizing.zig");
const styledFont = typography.styledFont;
const borderSize = Sizing.borderSize;
const maxWidth = Sizing.maxWidth;
pub const Measure = typography.Measure;
pub const Font = typography.Font;
pub const ButtonLines = typography.ButtonLines;
pub const fittingText = typography.fittingText;
pub const buttonLabelWidth = Sizing.buttonLabelWidth;

pub const Rect = extern struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,

    pub fn contains(self: Rect, x: f32, y: f32) bool {
        return x >= self.x and y >= self.y and x < self.x + self.width and y < self.y + self.height;
    }
};

// Resolve overflow and shape clips in creation order after
// block heights and inline alignment are known, including positioned children.
const Clip = struct {
    parent: ?*Clip,
    left: f32 = -std.math.inf(f32),
    top: f32 = -std.math.inf(f32),
    right: f32 = std.math.inf(f32),
    bottom: f32 = std.math.inf(f32),

    fn intersect(self: *const Clip, rect: Rect) Rect {
        const x = @max(self.left, rect.x);
        const y = @max(self.top, rect.y);
        return .{ .x = x, .y = y, .width = @max(0, @min(self.right, rect.x + rect.width) - x), .height = @max(0, @min(self.bottom, rect.y + rect.height) - y) };
    }
};

pub const Command = struct {
    rect: Rect,
    clip: ?*const Clip = null,

    content: union(enum) {
        box: struct { background: u32, border: u32, thickness: f32, radius: f32 = 0 },
        text: struct { value: []const u8, font: Font },
        image: *anyopaque,
        path: svg.Path,
        field: struct { id: NodeId, font: Font, enabled: bool },
    },

    pub fn visibleRect(self: Command) Rect {
        return if (self.clip) |clip| clip.intersect(self.rect) else self.rect;
    }

    pub fn needsClip(self: Command) bool {
        const c = self.clip orelse return false;
        const r = self.rect;
        return r.x < c.left or r.y < c.top or r.x + r.width > c.right or r.y + r.height > c.bottom;
    }
};

pub const Hit = struct { rect: Rect, node: NodeId, clip: ?*const Clip = null };
pub const Layout = struct {
    backgrounds: std.ArrayList(*css.BackgroundImage) = .empty,
    commands: std.ArrayList(Command) = .empty,
    hits: std.ArrayList(Hit) = .empty,
    anchors: std.AutoHashMapUnmanaged(NodeId, f32) = .empty,
    fields: std.ArrayList(Hit) = .empty,
    width: f32 = 0,
    height: f32 = 0,
    canvas: u32 = 0,

    pub fn make(allocator: Allocator, source: *const html.Document, width: f32, measure: Measure) !Layout {
        // Dynamic documents need a fresh style cache for each layout.
        var temporary: html.StyleCache = .{};
        var local = source.*;
        if (local.style_cache == null) {
            local.style_cache = &temporary;
            local.allocator = allocator;
        }
        const document = &local;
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
            .document = document,
            .measure = measure,
            .viewport = width,
            .canvas_node = canvas_node,
            .left = edge,
            .right = @max(edge + 1, width - edge),
            .x = edge,
            .y = edge,
        };
        try flow.walk(0, null);
        flow.breakLine();
        flow.result.height = flow.y + edge;
        try flow.placeAbsolute();
        flow.finish();
        return flow.result;
    }

    pub fn fieldRect(self: *const Layout, id: NodeId) ?Rect {
        for (self.fields.items) |field| if (field.node == id) return field.rect;
        return null;
    }

    pub fn hit(self: *const Layout, x: f32, y: f32) ?NodeId {
        var index = self.hits.items.len;
        while (index > 0) {
            index -= 1;
            const item = self.hits.items[index];
            if (item.rect.contains(x, y)) return item.node;
        }
        return null;
    }
};

const List = struct { ordered: bool, marker: bool = true, count: usize = 0 };

const Block = struct {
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
    inset: css.Sides,
    box_index: ?usize,
    hit_index: ?usize,
};

const Cell = struct {
    start: LineStart,
    end: LineStart = .{},
    bottom: f32 = 0,
    alignment: css.VerticalAlign,
    box_index: ?usize,
    clip: ?*Clip,
};

const Row = struct {
    cells: std.ArrayList(Cell) = .empty,
    alignment: css.VerticalAlign = .middle,
    left: f32,
    right: f32,
    top: f32,
    bottom: f32,
    background: ?usize,
    spacing: f32,
    next_column: usize = 0,
};

const FlexItem = struct {
    fn outerWidth(self: FlexItem) f32 {
        return self.margin_left + self.width + self.margin_right;
    }

    fn weight(self: FlexItem, growing: bool) f32 {
        if (growing) return if (self.width < self.max_width) self.grow else 0;
        return if (self.width > self.min_width) self.shrink * self.width else 0;
    }

    fn earlier(_: void, left: FlexItem, right: FlexItem) bool {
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
    start: LineStart = .{},
    bottom: f32 = 0,
};

const Flex = struct {
    items: []FlexItem,
    left: f32,
    right: f32,
    top: f32,
    bottom: f32,
    row_gap: f32,
    line_start: usize = 0,
    line_height: ?f32,
    next: usize = 0,

    fn finishItem(self: *Flex, bottom: f32) void {
        self.items[self.next - 1].bottom = bottom;
        self.bottom = @max(self.bottom, bottom);
    }

    // The tallest item's height is only known at the end of the row.
    fn finishLine(self: *Flex, flow: *Flow) void {
        const bottom = if (self.line_height) |height| self.top + height else self.bottom;
        var end = flow.mark();
        var i = self.next;
        while (i > self.line_start) {
            i -= 1;
            const item = self.items[i];
            const dy = item.alignment.offset(bottom - item.bottom);
            if (dy != 0) flow.translate(item.start, end, 0, dy);
            end = item.start;
        }
        self.line_start = self.next;
    }
};

const LineStart = struct {
    anchors: usize = 0,
    boxes: usize = 0,
    clips: usize = 0,
    commands: usize = 0,
    fields: usize = 0,
    hits: usize = 0,
};

const InlineBox = struct {
    start: LineStart,
    left: f32,
    right: f32,
    x: f32,
    y: f32,
    line_height: f32,
    width: f32,
};

const Positioned = struct {
    clip: ?*Clip,
    id: NodeId,
    containing: ?*const Rect,
    font: Font,
    target: ?NodeId,
};

const Frame = struct {
    containing: ?*const Rect = null,
    next_child: ?NodeId,
    font: Font,
    target: ?NodeId,
    list: ?usize,
    list_state: List = .{ .ordered = false },
    block: ?Block = null,
    tag: html.Tag,
    table: ?usize,
    row: ?usize,
    table_state: ?Sizing.Table = null,
    row_state: ?Row = null,
    cell_row: ?usize = null,
    flex: ?Flex = null,
    flex_item: bool = false,
    inline_end: f32 = 0,
    inline_box: ?InlineBox = null,
};

const VectorKey = struct { image: *const svg.Image, width: u32, height: u32 };

const Flow = struct {
    vectors: std.AutoHashMapUnmanaged(VectorKey, []const svg.Path) = .empty,
    allocator: Allocator,
    document: *const html.Document,
    measure: Measure,
    viewport: f32,
    canvas_node: ?NodeId,
    clip: ?*Clip = null,
    clips: std.ArrayList(*Clip) = .empty,
    anchor_ids: std.ArrayList(NodeId) = .empty,
    containing_boxes: std.ArrayList(*Rect) = .empty,
    positioned: std.ArrayList(Positioned) = .empty,
    alignment: css.TextAlign = .left,
    start: LineStart = .{},
    result: Layout = .{},
    left: f32,
    right: f32,
    x: f32,
    y: f32,
    line_height: f32 = 0,
    pending_space: bool = false,

    fn sizing(self: *const Flow) Sizing {
        return .{ .allocator = self.allocator, .document = self.document, .measure = self.measure, .viewport = self.viewport };
    }

    fn append(self: *Flow, command: Command) !void {
        if (self.result.commands.items.len == 100000) return error.LayoutTooLarge;
        var clipped = command;
        clipped.clip = self.clip;
        try self.result.commands.append(self.allocator, clipped);
    }

    fn finish(self: *Flow) void {
        for (self.clips.items) |clip| {
            if (clip.parent) |parent| {
                clip.left = @max(clip.left, parent.left);
                clip.top = @max(clip.top, parent.top);
                clip.right = @min(clip.right, parent.right);
                clip.bottom = @min(clip.bottom, parent.bottom);
            }
        }
        self.result.width = self.viewport;
        var used: usize = 0;
        for (self.result.commands.items) |command| {
            const rect = command.visibleRect();
            if (command.clip != null and (rect.width <= 0 or rect.height <= 0)) continue;
            self.result.width = @max(self.result.width, rect.x + rect.width);
            self.result.height = @max(self.result.height, rect.y + rect.height);
            self.result.commands.items[used] = command;
            used += 1;
        }
        self.result.commands.items.len = used;
        for ([_]*std.ArrayList(Hit){ &self.result.hits, &self.result.fields }) |list| {
            used = 0;
            for (list.items) |item| {
                const rect = if (item.clip) |c| c.intersect(item.rect) else item.rect;
                if (rect.width <= 0 or rect.height <= 0) continue;
                list.items[used] = .{ .rect = rect, .node = item.node };
                used += 1;
            }
            list.items.len = used;
        }
    }

    fn recordAnchor(self: *Flow, id: NodeId, y: f32) !void {
        try self.result.anchors.put(self.allocator, id, y);
        try self.anchor_ids.append(self.allocator, id);
    }

    fn mark(self: *const Flow) LineStart {
        return .{
            .anchors = self.anchor_ids.items.len,
            .boxes = self.containing_boxes.items.len,
            .clips = self.clips.items.len,
            .commands = self.result.commands.items.len,
            .fields = self.result.fields.items.len,
            .hits = self.result.hits.items.len,
        };
    }

    // Keep painted content, clipping, native editors, and navigation in
    // sync when a whole line or flex item moves after measurement.
    fn translate(self: *Flow, start: LineStart, end: LineStart, dx: f32, dy: f32) void {
        for (self.clips.items[start.clips..end.clips]) |clip| {
            clip.left += dx;
            clip.right += dx;
            clip.top += dy;
            clip.bottom += dy;
        }
        for (self.containing_boxes.items[start.boxes..end.boxes]) |box| {
            box.x += dx;
            box.y += dy;
        }
        if (dy != 0) {
            for (self.anchor_ids.items[start.anchors..end.anchors]) |id|
                self.result.anchors.getPtr(id).?.* += dy;
        }
        inline for (.{ "commands", "hits", "fields" }) |name| {
            for (@field(self.result, name).items[@field(start, name)..@field(end, name)]) |*item| {
                item.rect.x += dx;
                item.rect.y += dy;
            }
        }
    }

    fn breakLine(self: *Flow) void {
        if (self.line_height > 0 and self.alignment != .left and self.x < self.right) {
            const offset = (self.right - self.x) / (if (self.alignment == .center) @as(f32, 2) else 1);
            self.translate(self.start, self.mark(), offset, 0);
        }
        self.start = self.mark();
        self.y += self.line_height;
        self.x = self.left;
        self.line_height = 0;
        self.pending_space = false;
    }

    // Resolve offsets once the nearest positioned ancestor's padding box
    // is complete. Positioned children never consume a line or flex slot.
    fn deferAbsolute(self: *Flow, id: NodeId, style: css.Style, parent: *const Frame) !bool {
        if (style.position != .absolute or style.top == null or
            (style.left == null and style.right == null)) return false;
        try self.positioned.append(self.allocator, .{ .clip = self.clip, .id = id, .containing = parent.containing, .font = parent.font, .target = parent.target });
        return true;
    }

    fn placeAbsolute(self: *Flow) !void {
        if (self.positioned.items.len == 0) return;
        var index: usize = 0;
        while (index < self.positioned.items.len) : (index += 1) {
            const item = self.positioned.items[index];
            self.clip = item.clip;
            const bounds = if (item.containing) |box| box.* else Rect{ .x = 0, .y = 0, .width = self.viewport, .height = self.result.height };
            const node = self.document.get(item.id);
            const style = self.document.cascade(item.id, self.viewport);
            const font = styledFont(node, style, item.font);
            const left = if (style.left) |v| v.resolve(font.size, bounds.width) else 0;
            const right = if (style.right) |v| v.resolve(font.size, bounds.width) else 0;
            const top = style.top.?.resolve(font.size, bounds.height);
            const margins = style.margins(font.size, bounds.width, 0);
            const extra = if (style.border_box orelse (node.control != null)) 0 else Sizing.horizontalInsets(style, font, bounds.width, 0);
            const room = @max(1, bounds.width - left - right - margins.left - margins.right);
            const desired = if (style.width) |w| w.resolve(font.size, bounds.width) + extra else if (style.left != null and style.right != null)
                room
            else if (node.control) |control|
                self.sizing().controlWidth(item.id, control, style, font, room)
            else
                self.sizing().intrinsicSize(item.id, style, item.font, room).preferred;
            const used = @max(1, @min(desired, room, maxWidth(style, font, bounds.width) + extra));
            const x = bounds.x + (if (style.left != null) left + margins.left else bounds.width - right - used - margins.right);
            self.setFlowBounds(x, x + used, bounds.y + top + margins.top);
            self.alignment = .left;
            const parent: Frame = .{ .tag = .root, .next_child = null, .font = item.font, .target = item.target, .list = null, .table = null, .row = null, .containing = item.containing };
            try self.walk(item.id, &parent);
            self.breakLine();
            self.result.height = @max(self.result.height, self.y + margins.bottom);
        }
        // Paint order must not change Tab order.
        std.mem.sort(Hit, self.result.fields.items, {}, struct {
            fn before(_: void, a: Hit, b: Hit) bool {
                return a.node < b.node;
            }
        }.before);
    }

    fn walk(self: *Flow, root_id: NodeId, parent: ?*const Frame) !void {
        var frames: std.ArrayList(Frame) = .empty;
        defer frames.deinit(self.allocator);
        if (try self.enter(root_id, parent, &frames, false)) |root|
            try frames.append(self.allocator, root);
        while (frames.items.len != 0) {
            const frame = &frames.items[frames.items.len - 1];
            if (frame.flex) |*flex| {
                if (flex.next < flex.items.len) {
                    const item = &flex.items[flex.next];
                    if (flex.next != 0 and item.starts_line) {
                        flex.finishLine(self);
                        flex.top = flex.bottom + flex.row_gap;
                        flex.bottom = flex.top;
                    }
                    item.start = self.mark();
                    flex.next += 1;
                    self.setFlowBounds(flex.left + item.offset, flex.left + item.offset + item.width, flex.top);
                    if (try self.enter(item.id, frame, &frames, true)) |child| {
                        try frames.append(self.allocator, child);
                    } else {
                        self.breakLine();
                        flex.finishItem(self.y);
                    }
                    continue;
                }
                flex.finishLine(self);
                self.setFlowBounds(flex.left, flex.right, flex.bottom);
            } else if (frame.next_child) |id| {
                frame.next_child = self.document.get(id).next;
                if (try self.enter(id, frame, &frames, false)) |child|
                    try frames.append(self.allocator, child);
                continue;
            }
            const finished = frames.pop().?;
            if (finished.block) |block| self.exitBlock(block, finished.tag);
            if (finished.inline_box) |box| self.exitInlineBox(box);
            self.advanceInline(finished.inline_end);
            if (finished.cell_row) |index| {
                const row = &frames.items[index].row_state.?;
                row.bottom = @max(row.bottom, self.y);
                const cell = &row.cells.items[row.cells.items.len - 1];
                cell.end = self.mark();
                cell.bottom = self.y;
            }
            if (finished.row_state) |row| self.exitRow(row);
            if (finished.flex_item) {
                const flex = &frames.items[frames.items.len - 1].flex.?;
                flex.finishItem(self.y);
            }
        }
    }

    fn setFlowBounds(self: *Flow, left: f32, right: f32, top: f32) void {
        self.start = self.mark();
        self.left = left;
        self.right = right;
        self.x = left;
        self.y = top;
        self.line_height = 0;
        self.pending_space = false;
    }

    fn enter(self: *Flow, id: NodeId, parent: ?*const Frame, frames: *std.ArrayList(Frame), flex_item: bool) !?Frame {
        const inherited = if (parent) |frame| frame.font else Font{};
        const parent_target = if (parent) |frame| frame.target else null;
        const list = if (parent) |frame| frame.list else null;
        const node = self.document.get(id);
        if (Sizing.skipNode(node)) return null;
        if (node.tag == .text) {
            try self.words(node.text, inherited, parent_target);
            return null;
        }
        var patch = if (node.tag == .root) css.Style{} else self.document.cascade(id, self.viewport);
        if (patch.suppressed()) return null;
        const placed = frames.items.len == 0 and parent != null;
        if (placed) {
            // Offsets, margins and used width were resolved in placeAbsolute.
            patch.margin_left = .{ .value = 0 };
            patch.margin_right = .{ .value = 0 };
            patch.margin_top = .{ .value = 0 };
            patch.margin_bottom = .{ .value = 0 };
            patch.width = if (node.control != null) .{ .value = self.right - self.left } else null;
            patch.max_width = null;
            if (patch.display != .flex) patch.display = .block;
        } else if (parent != null and try self.deferAbsolute(id, patch, parent.?)) return null;
        const centered_table = node.tag == .table and parent != null and parent.?.tag == .center;
        if (centered_table and patch.margin_left == null and patch.margin_right == null) {
            patch.margin_left = .{ .unit = .auto, .value = 0 };
            patch.margin_right = patch.margin_left;
        }
        const font = styledFont(node, patch, inherited);
        const target = if (node.tag == .a or node.tag == .label or (parent_target == null and node.id.len != 0))
            id
        else
            parent_target;
        // SVG is a replaced element. Keep its descendants out of HTML flow.
        if (std.mem.eql(u8, node.name, "svg")) {
            const icon = self.sizing().svgGraphic(id, font, self.right - self.left, self.viewport) orelse return null;
            if (self.x > self.left and self.x + icon.width > self.right and font.wrap_text) self.breakLine();
            const rect = Rect{ .x = self.x, .y = self.y, .width = icon.width, .height = icon.height };
            const before = self.result.commands.items.len;
            try self.drawGraphic(icon, rect);
            if (self.result.commands.items.len != before) try self.finishImage(rect, target);
            return null;
        }
        const height = resolveHeight(patch.height, font, parent, placed);
        if (node.control) |control| {
            try self.layoutControl(id, control, patch, font, flex_item, height);
            return null;
        }
        const default_margin = defaultMargin(node.tag);
        var default_padding: f32 = switch (node.tag) {
            .ul, .ol, .blockquote => 9,
            else => 0,
        };
        var background = patch.background orelse 0;
        if (self.canvas_node == id) {
            self.result.canvas = background;
            background = 0;
        }
        const border: f32 = if (node.tag == .hr and patch.border_width == null) 1 else borderSize(patch, font);

        if (node.tag == .br) {
            self.line_height = @max(self.line_height, font.lineHeight());
            self.breakLine();
            return null;
        }
        const parent_tag = if (parent) |frame| frame.tag else .root;
        const table_index = if (parent) |frame| frame.table else null;
        const row_index = if (parent) |frame| frame.row else null;
        const in_row = parent_tag == .tr and row_index != null and node.tag.tableCell();
        if (in_row) {
            const grid = frames.items[table_index.?].table_state.?;
            const row = &frames.items[row_index.?].row_state.?;
            self.beginCell(row, grid, node.columnSpan());
            default_padding = grid.padding;
        }
        const available = self.right - self.left;
        const margin_reference = if (flex_item) parent.?.flex.?.right - parent.?.flex.?.left else available;
        var margin = patch.margins(font.size, margin_reference, default_margin);
        if (node.tag != .body) {
            if (patch.margin_left == null) margin.left = 0;
            if (patch.margin_right == null) margin.right = 0;
        }
        var inset = patch.padding(font.size, available, default_padding);
        inset.left += border;
        inset.right += border;
        inset.top += border;
        inset.bottom += border;
        const is_inline_box = !flex_item and !in_row and node.tag != .img and
            (patch.display == .inline_block or patch.display == .inline_flex or (node.tag == .table and patch.display == .inline_table));
        const inline_box = if (is_inline_box) self.enterInlineBox(id, patch, inherited, margin) else null;
        if (flex_item or inline_box != null) {
            margin.left = 0;
            margin.right = 0;
        }
        const is_flex = (patch.display == .flex or patch.display == .inline_flex) and node.tag != .table and !node.tag.tableSection() and node.tag != .tr;
        const is_block = inline_box != null or flex_item or is_flex or patch.display == .grid or patch.display == .block or
            ((patch.display != .inline_box and patch.display != .inline_flex) and node.tag.block()) or
            node.tag.tableCell() or node.tag == .table;
        if (is_block) {
            self.breakLine();
            self.y += margin.top;
        } else self.advanceInline(margin.left + inset.left);
        if (node.id.len != 0) try self.recordAnchor(id, self.y);
        const box: Box = .{
            .available = available,
            .height = height,
            .margin = margin,
            .inset = inset,
            .border = border,
            .border_color = patch.border_color orelse 0xff959eaa,
            .background = background,
        };
        if (node.tag == .img) {
            try self.layoutImage(node, patch, font, target, box, is_block);
            if (is_block) {
                self.breakLine();
                self.y += margin.bottom;
            } else self.advanceInline(margin.right + inset.right);
            return null;
        }

        var frame: Frame = .{
            .containing = if (parent) |p| p.containing else null,
            .next_child = if (node.replacement != null) null else node.first,
            .font = font,
            .target = target,
            .list = if (node.tag == .ol or node.tag == .ul) frames.items.len else list,
            .list_state = .{ .ordered = node.tag == .ol, .marker = patch.list_marker orelse true },
            .tag = node.tag,
            .table = table_index,
            .row = row_index,
            .cell_row = if (in_row) row_index else null,
            .flex_item = flex_item,
            .inline_end = if (is_block) 0 else margin.right + inset.right,
            .inline_box = inline_box,
        };
        if (node.tag == .tr and table_index != null and (parent_tag == .table or parent_tag.tableSection())) {
            frame.row = frames.items.len;
            frame.row_state = try self.enterRow(background, height orelse 0, frames.items[table_index.?].table_state.?.spacing);
            frame.row_state.?.alignment = patch.vertical_align orelse .middle;
        }
        if (is_block) {
            try self.enterBlock(&frame, frames.items, node, patch, box);
            if (node.tag == .li and list != null) {
                const scope = &frames.items[list.?].list_state;
                scope.count += 1;
                const marker = if (scope.ordered)
                    try std.fmt.allocPrint(self.allocator, "{d}. ", .{scope.count})
                else
                    "• ";
                if (patch.list_marker orelse scope.marker) try self.words(marker, font, target);
            }
        }
        if (node.tag == .table) {
            frame.table = frames.items.len;
            frame.row = null;
            frame.table_state = try self.sizing().tableGrid(node, self.right - self.left, font);
            self.y += frame.table_state.?.spacing;
        }
        const container = if (patch.inline_container == true) self.right - self.left else self.document.containerWidth(id);
        if (container) |width_px| try self.document.setChildContainer(id, width_px);
        if (node.replacement) |text| {
            try self.words(text, font, target);
        } else if (is_flex or patch.display == .grid) {
            frame.flex = try self.planRows(node, patch, &frame);
        }
        return frame;
    }

    fn resolveHeight(length: ?css.Length, font: Font, parent: ?*const Frame, placed: bool) ?f32 {
        const value = length orelse return null;
        if (value.unit != .percent) return value.resolve(font.size, 0);
        const frame = parent orelse return null;
        const reference = if (placed)
            (frame.containing orelse return null).height
        else
            (frame.block orelse return null).content_height orelse return null;
        return value.resolve(font.size, reference);
    }

    fn beginCell(self: *Flow, row: *Row, grid: Sizing.Table, span: usize) void {
        const edges = grid.edges;
        const column = row.next_column;
        row.next_column += span;
        if (row.next_column < edges.len) {
            self.left = row.left + edges[column];
            self.right = row.left + edges[row.next_column] - grid.spacing;
        } else {
            self.left = row.left;
            self.right = row.right;
        }
        self.setFlowBounds(self.left, self.right, row.top);
    }

    const Box = struct {
        available: f32,
        height: ?f32,
        margin: css.Sides,
        inset: css.Sides,
        border: f32,
        border_color: u32,
        background: u32,
    };

    fn pushClip(self: *Flow) !*Clip {
        const clip = try self.allocator.create(Clip);
        clip.* = .{ .parent = self.clip };
        try self.clips.append(self.allocator, clip);
        self.clip = clip;
        return clip;
    }

    fn enterBlock(self: *Flow, frame: *Frame, frames: []Frame, node: *const html.Node, patch: css.Style, box: Box) !void {
        const font = frame.font;
        const target = frame.target;
        const inset = box.inset;
        const border_box = patch.border_box orelse false;
        const row = if (frame.cell_row) |i| &frames[i].row_state.? else null;
        const room = @max(1, self.right - self.left - box.margin.left - box.margin.right);
        var outer_width = room;
        var offset = box.margin.left;
        // Flex, table cells and inline boxes have already been sized by
        // their own formatting contexts.
        if (!frame.flex_item and row == null and frame.inline_box == null) {
            const extra = if (border_box) 0 else inset.left + inset.right;
            const wanted = if (patch.width) |w| w.resolve(font.size, box.available) + extra else room;
            const minimum = if (patch.min_width) |w| w.resolve(font.size, box.available) + extra else 0;
            outer_width = @max(1, @min(room, @max(minimum, @min(wanted, maxWidth(patch, font, box.available) + extra))));
            offset = marginOffset(patch, box.margin, box.available, outer_width);
        }
        const outer_left = @min(self.left + offset, self.right - 1);
        const outer_right = outer_left + outer_width;
        const rect = Rect{ .x = outer_left, .y = self.y, .width = outer_width, .height = 0 };
        // The shape clips the border, background and hit region too.
        // Vertical percentages resolve only after the block has a height.
        const previous_clip = self.clip;
        var shape: @FieldType(Block, "shape") = null;
        if (patch.clip_path) |path| {
            if (path.enabled) {
                const clip = try self.pushClip();
                clip.left = outer_left + path.left.resolve(font.size, outer_width);
                clip.right = outer_right - path.right.resolve(font.size, outer_width);
                shape = .{ .clip = clip, .inset = path, .font_size = font.size };
            }
        }
        const radius = if (patch.radius) |r| r.resolve(font.size, outer_width) else 0;
        const box_index = try self.paintBox(rect, box, radius);
        if (box.height) |h| try self.backgroundImage(patch, font, outer_left, outer_width, h, box.border);
        const link = (node.tag == .a and node.getAttribute("href") != null) or
            (patch.background_image != null and patch.background_image.?.url.len != 0 and target != null and self.document.get(target.?).tag == .a);
        const hit_index = if (link) self.result.hits.items.len else null;
        if (link) try self.result.hits.append(self.allocator, .{ .clip = self.clip, .node = target.?, .rect = rect });
        const containing = if (patch.position == .relative or patch.position == .absolute) try self.allocator.create(Rect) else null;
        if (containing) |bounds| {
            frame.containing = bounds;
            try self.containing_boxes.append(self.allocator, bounds);
        }
        frame.block = .{
            .content_height = if (box.height) |h| @max(0, h - (if (border_box) inset.top + inset.bottom else 0)) else null,
            .containing = containing,
            .border = box.border,
            .hit_index = hit_index,
            .previous_clip = previous_clip,
            .shape = shape,
            .previous_alignment = self.alignment,
            .previous_left = self.left,
            .previous_right = self.right,
            .rect = rect,
            .margin_bottom = box.margin.bottom,
            .inset = inset,
            .box_index = box_index,
        };
        const clip_x = (patch.overflow_x orelse css.Overflow.visible).clips();
        const clip_y = (patch.overflow_y orelse css.Overflow.visible).clips();
        if (clip_x or clip_y) {
            const clip = try self.pushClip();
            if (clip_x) {
                clip.left = outer_left + box.border;
                clip.right = outer_right - box.border;
            }
            if (clip_y) clip.top = self.y + box.border;
        }
        self.start = self.mark();
        if (row) |r| {
            // A cell height is a minimum. Wrapped lines can still grow the row.
            if (box.height) |height| {
                const extra = if (border_box) 0 else inset.top + inset.bottom;
                r.bottom = @max(r.bottom, r.top + height + extra);
            }
            try r.cells.append(self.allocator, .{
                .start = self.start,
                .alignment = patch.vertical_align orelse r.alignment,
                .box_index = box_index,
                .clip = if (clip_y) self.clip else null,
            });
        }
        self.alignment = font.alignment;
        self.left = @min(outer_left + inset.left, outer_right - 1);
        self.right = @max(self.left + 1, outer_right - inset.right);
        self.x = self.left;
        self.y += inset.top;
    }

    fn paintBox(self: *Flow, rect: Rect, box: Box, radius: f32) !?usize {
        if (box.background == 0 and box.border == 0) return null;
        const index = self.result.commands.items.len;
        try self.append(.{ .rect = rect, .content = .{ .box = .{
            .background = box.background,
            .border = box.border_color,
            .thickness = box.border,
            .radius = radius,
        } } });
        return index;
    }

    fn backgroundImage(self: *Flow, style: css.Style, font: Font, left: f32, width_px: f32, height: f32, border: f32) !void {
        const bg = style.background_image orelse return;
        const path = bg.url[0 .. std.mem.indexOfAny(u8, bg.url, "?#") orelse bg.url.len];
        if (height <= 0 or !std.ascii.endsWithIgnoreCase(path, ".svg")) return;
        if (!bg.requested) try self.result.backgrounds.append(self.allocator, bg);
        const vector = bg.vector orelse return;
        const size = style.background_size;
        const desired = if (size != null and size.?.unit != .auto) size.?.resolve(font.size, width_px) else vector.width;
        const w = @min(desired, width_px - 2 * border, height * vector.width / vector.height);
        try self.drawVector(vector, .{ .x = left + border, .y = self.y + border, .width = w, .height = w * vector.height / vector.width });
    }

    fn exitBlock(self: *Flow, block: Block, tag: html.Tag) void {
        self.breakLine();
        // CSS 2.2 §17.5.3: a table's declared height is a minimum. The
        // enclosing line of inline tables needs the full height of its rows.
        if (block.content_height) |height| {
            const bottom = block.rect.y + block.inset.top + height;
            self.y = if (tag == .table or tag.tableCell()) @max(self.y, bottom) else bottom;
        }
        self.y += block.inset.bottom;
        var rect = block.rect;
        rect.height = self.y - rect.y;
        if (block.containing) |box| box.* = .{
            .x = rect.x + block.border,
            .y = rect.y + block.border,
            .width = @max(0, rect.width - 2 * block.border),
            .height = @max(0, rect.height - 2 * block.border),
        };
        if (block.box_index) |index| self.result.commands.items[index].rect = rect;
        if (block.hit_index) |index| self.result.hits.items[index].rect = rect;
        if (self.clip != block.previous_clip) {
            const clip = self.clip.?;
            if (std.math.isFinite(clip.top)) clip.bottom = self.y - block.border;
            self.clip = block.previous_clip;
        }
        if (block.shape) |shape| {
            shape.clip.top = rect.y + shape.inset.top.resolve(shape.font_size, rect.height);
            shape.clip.bottom = self.y - shape.inset.bottom.resolve(shape.font_size, rect.height);
        }
        self.y += block.margin_bottom;
        self.alignment = block.previous_alignment;
        self.left = block.previous_left;
        self.right = block.previous_right;
        self.x = self.left;
    }

    fn drawVector(self: *Flow, image_data: *const svg.Image, rect: Rect) !void {
        if (rect.width <= 0 or rect.height <= 0) return;
        const key = VectorKey{ .image = image_data, .width = @bitCast(rect.width), .height = @bitCast(rect.height) };
        const entry = try self.vectors.getOrPut(self.allocator, key);
        if (!entry.found_existing) {
            var paths: std.ArrayList(svg.Path) = .empty;
            for (image_data.shapes) |shape| {
                const segments = svg.parse(self.allocator, shape.data, image_data.view, rect.width, rect.height) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => continue,
                };
                try paths.append(self.allocator, .{ .segments = segments, .fill = shape.fill });
            }
            entry.value_ptr.* = try paths.toOwnedSlice(self.allocator);
        }
        for (entry.value_ptr.*) |path| try self.append(.{ .rect = rect, .content = .{ .path = path } });
    }

    fn drawGraphic(self: *Flow, icon: Sizing.Graphic, box: Rect) !void {
        const w = @min(icon.width, box.width);
        const h = @min(icon.height, box.height);
        if (w <= 0 or h <= 0) return;
        const rect = Rect{ .x = box.x + (box.width - w) / 2, .y = box.y + (box.height - h) / 2, .width = w, .height = h };
        var child = self.document.get(icon.id).first;
        while (child) |id| : (child = self.document.get(id).next) {
            const node = self.document.get(id);
            if (!std.mem.eql(u8, node.name, "path")) continue;
            const style = self.document.cascade(id, self.viewport);
            if (style.suppressed() or style.visible == false) continue;
            if (style.opacity == 0 or (style.opacity == null and std.mem.eql(u8, node.getAttribute("opacity") orelse "", "0"))) continue;
            const fill = Sizing.svgFill(node, style, icon.color, icon.fill);
            if (fill >> 24 == 0) continue;
            const segments = svg.parse(self.allocator, node.getAttribute("d") orelse continue, icon.view, w, h) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            try self.append(.{ .rect = rect, .content = .{ .path = .{ .segments = segments, .fill = fill } } });
        }
    }

    fn layoutControl(self: *Flow, id: NodeId, control: *const html.Control, style: css.Style, font: Font, flex_item: bool, explicit_height: ?f32) !void {
        const available = self.right - self.left;
        if (control.kind == .hidden) return;
        // The flex algorithm already resolved percentages and distributed space.
        const preferred = if (flex_item) available else self.sizing().controlWidth(id, control, style, font, available);
        if (preferred == 0) return;
        const margins = if (flex_item) css.Sides.zero else style.margins(font.size, available, 0);
        const box_width = @min(@max(1, available - margins.left - margins.right), preferred, if (flex_item) available else maxWidth(style, font, available));
        const icon = self.sizing().buttonGraphic(id, font, available);
        var height = explicit_height orelse if (icon) |graphic_item| graphic_item.height + 8 else switch (control.kind) {
            .checkbox, .radio => @max(16, font.size),
            .multiline => @max(68, font.size * 4),
            else => @max(27, font.size * 1.4 + 7),
        };
        if (explicit_height == null and icon == null and font.wrap_text and self.document.get(id).tag == .button) {
            const label = try forms.buttonText(self.document, self.allocator, id, self.viewport);
            defer self.allocator.free(label);
            const lines = ButtonLines{ .remaining = label };
            const count = lines.count(self.measure, font, buttonLabelWidth(style, font, box_width));
            height = @max(height, count * font.size * 1.35 + 7);
        }
        if (style.display == .block) self.breakLine();
        self.prepareInline(font, margins.left + box_width + margins.right);
        const rect: Rect = .{ .x = self.x + margins.left, .y = self.y + margins.top, .width = box_width, .height = height };
        const enabled = !forms.disabled(self.document, id) and control.kind != .unsupported;
        try self.append(.{ .rect = rect, .content = .{ .field = .{ .id = id, .font = font, .enabled = enabled } } });
        if (icon) |graphic_item| try self.drawGraphic(graphic_item, rect);
        if (enabled) {
            try self.result.fields.append(self.allocator, .{ .clip = self.clip, .rect = rect, .node = id });
            try self.result.hits.append(self.allocator, .{ .clip = self.clip, .rect = rect, .node = id });
        }
        if (self.document.get(id).id.len != 0) try self.recordAnchor(id, rect.y);
        self.x = rect.x + rect.width + margins.right;
        self.line_height = @max(self.line_height, height + margins.top + margins.bottom);
        if (style.display == .block) self.breakLine();
    }

    fn enterInlineBox(self: *Flow, id: NodeId, style: css.Style, inherited: Font, margins: css.Sides) InlineBox {
        const available = self.right - self.left;
        const font = styledFont(self.document.get(id), style, inherited);
        const content = self.sizing().intrinsicSize(id, style, inherited, available);
        const wanted = if (style.width) |length| length.resolve(font.size, available) else content.preferred;
        const width_px = @max(1, @min(available - margins.left - margins.right, wanted, maxWidth(style, font, available)));
        const outer_width = margins.left + width_px + margins.right;
        self.prepareInline(font, outer_width);
        const box: InlineBox = .{
            .start = self.start,
            .left = self.left,
            .right = self.right,
            .x = self.x,
            .y = self.y,
            .line_height = self.line_height,
            .width = outer_width,
        };
        self.setFlowBounds(self.x + margins.left, self.x + margins.left + width_px, self.y);
        return box;
    }

    fn exitInlineBox(self: *Flow, box: InlineBox) void {
        const height = self.y - box.y;
        self.setFlowBounds(box.left, box.right, box.y);
        self.start = box.start;
        self.x = box.x + box.width;
        self.line_height = @max(box.line_height, height);
    }

    fn itemStyle(self: *Flow, id: NodeId, parent: *const Frame, grid: bool) !?css.Style {
        const node = self.document.get(id);
        if (Sizing.skipNode(node)) return null;
        if (node.tag == .text and std.mem.trim(u8, node.text, " \t\r\n\x0c").len == 0) return null;
        const style = if (!grid and node.tag == .text) css.Style{} else self.document.cascade(id, self.viewport);
        if (style.suppressed() or (node.control != null and node.control.?.kind == .hidden)) return null;
        if (try self.deferAbsolute(id, style, parent)) return null;
        return style;
    }

    // Both formats visit children in document order, then lay them out
    // in stable row order (grid) or CSS order (flex).
    fn planRows(self: *Flow, node: *const html.Node, style: css.Style, parent: *const Frame) !Flex {
        const available = self.right - self.left;
        const font = parent.font;
        const grid = style.display == .grid;
        const column = !grid and style.direction == .column;
        const wrap = style.wrap orelse false;
        const columns = if (grid) style.grid_columns orelse 1 else 1;
        const n: f32 = @floatFromInt(columns);
        const gap = if (style.column_gap) |v| @min(available / n, v.resolve(font.size, available)) else 0;
        const row_gap = if (style.row_gap) |v| v.resolve(font.size, available) else 0;
        var cursor = GridCursor{ .columns = columns, .gap = gap, .pitch = (available + gap) / n };
        var list: std.ArrayList(FlexItem) = .empty;
        var child = node.first;
        while (child) |id| : (child = self.document.get(id).next) {
            const patch = try self.itemStyle(id, parent, grid) orelse continue;
            const item_font = styledFont(self.document.get(id), patch, font);
            const own = patch.align_self orelse .auto;
            const alignment = if (own != .auto) own else style.align_items orelse if (grid) css.Align.start else css.Align.stretch;
            const item = if (grid)
                cursor.place(id, patch, item_font, alignment)
            else
                self.flexItem(id, patch, font, item_font, alignment, column);
            try list.append(self.allocator, item);
        }
        const items = try list.toOwnedSlice(self.allocator);
        std.mem.sort(FlexItem, items, {}, FlexItem.earlier);
        if (grid) {
            for (items, 0..) |*item, i| item.starts_line = i == 0 or items[i - 1].order != item.order;
        } else if (!column) {
            placeFlexRows(items, available, gap, wrap, style.justify orelse .start);
        }
        return .{
            .items = items,
            .left = self.left,
            .right = self.right,
            .top = self.y,
            .bottom = self.y,
            .line_height = if (grid or column or wrap) null else parent.block.?.content_height,
            .row_gap = if (grid) row_gap else @min(available, row_gap),
        };
    }

    const GridCursor = struct {
        columns: usize,
        gap: f32,
        pitch: f32,
        next: usize = 0,
        row: i32 = 1,

        fn place(self: *GridCursor, id: NodeId, patch: css.Style, item_font: Font, alignment: css.Align) FlexItem {
            const count = self.columns;
            const line = @min(count, patch.grid_start orelse 0);
            const fixed_row = patch.grid_row orelse 0;
            if (fixed_row != 0 and fixed_row != self.row) self.next = 0;
            var start = if (line == 0) self.next else line - 1;
            const span = @min(count, patch.grid_span orelse 1);
            if (line == 0 and (start == count or start + span > count)) start = 0;
            // A fixed row permits overlap. Automatic placement wraps when
            // the next column is behind the cursor. Zero spans to the end.
            if (fixed_row != 0) self.row = fixed_row else if (start < self.next) self.row += 1;
            self.next = if (span == 0) count else @min(count, start + span);
            const room = @max(1, self.pitch * @as(f32, @floatFromInt(self.next - start)) - self.gap);
            const margins = patch.margins(item_font.size, room, 0);
            const extra = if (patch.border_box orelse false) 0 else Sizing.horizontalInsets(patch, item_font, room, 0);
            const wanted = if (patch.width) |v| v.resolve(item_font.size, room) + extra else room;
            const used = @max(1, @min(room - margins.left - margins.right, wanted, maxWidth(patch, item_font, room) + extra));
            return .{
                .id = id,
                .order = self.row,
                .width = used,
                .min_width = used,
                .max_width = used,
                .offset = self.pitch * @as(f32, @floatFromInt(start)) + marginOffset(patch, margins, room, used),
                .alignment = alignment,
            };
        }
    };

    fn flexItem(self: *Flow, id: NodeId, patch: css.Style, font: Font, item_font: Font, alignment: css.Align, column: bool) FlexItem {
        const available = self.right - self.left;
        const preferred = if (!column and patch.basis != null and patch.basis.? == .length)
            patch.basis.?.length
        else
            patch.width;
        const margins = patch.margins(item_font.size, available, 0);
        const margin_left = @min(margins.left, @max(0, available - 1));
        const margin_right = @min(margins.right, @max(0, available - margin_left - 1));
        const item_space = @max(1, available - margin_left - margin_right);
        const stretch = column and alignment == .stretch;
        const content = if (stretch) Sizing.IntrinsicSize{} else self.sizing().intrinsicSize(id, patch, font, available);
        const width_px = if (preferred) |length|
            @max(content.fallback, length.resolve(item_font.size, available))
        else if (stretch)
            item_space
        else
            content.preferred;
        const limit = @min(item_space, maxWidth(patch, item_font, available));
        const min_width = Sizing.flexMinimum(patch, item_font, available, @min(limit, width_px), content.minimum);
        const minimum = @max(1, @min(min_width, item_space));
        const maximum = @max(minimum, limit);
        const base = std.math.clamp(width_px, minimum, maximum);
        return .{
            .id = id,
            .order = patch.order orelse 0,
            .width = base,
            .min_width = minimum,
            .max_width = maximum,
            .grow = patch.grow orelse 0,
            .shrink = patch.shrink orelse 1,
            .margin_left = margin_left,
            .margin_right = margin_right,
            .auto_left = patch.margin_left != null and patch.margin_left.?.unit == .auto,
            .auto_right = patch.margin_right != null and patch.margin_right.?.unit == .auto,
            .offset = margin_left + if (column) alignment.offset(item_space - base) else 0,
            .alignment = if (column) .start else alignment,
            .starts_line = column,
        };
    }

    fn enterRow(self: *Flow, background: u32, minimum: f32, spacing: f32) !Row {
        self.breakLine();
        const index = self.result.commands.items.len;
        if (background != 0) try self.append(.{
            .rect = .{ .x = self.left, .y = self.y, .width = self.right - self.left, .height = 0 },
            .content = .{ .box = .{ .background = background, .border = 0, .thickness = 0 } },
        });
        return .{
            .left = self.left,
            .right = self.right,
            .top = self.y,
            .bottom = self.y + minimum,
            .spacing = spacing,
            .background = if (background == 0) null else index,
        };
    }

    fn exitRow(self: *Flow, row: Row) void {
        // Cell decorations fill the row. Only the contents move when
        // another cell establishes a taller row.
        for (row.cells.items) |cell| {
            const space = row.bottom - cell.bottom;
            if (space <= 0) continue;
            if (cell.box_index) |index| self.result.commands.items[index].rect.height += space;
            if (cell.clip) |clip| clip.bottom += space;
            const dy = switch (cell.alignment) {
                .middle => space / 2,
                .bottom => space,
                .top, .baseline => 0,
            };
            if (dy != 0) self.translate(cell.start, cell.end, 0, dy);
        }
        if (row.background) |index| self.result.commands.items[index].rect.height = row.bottom - row.top;
        self.setFlowBounds(row.left, row.right, row.bottom + row.spacing);
    }

    fn advanceInline(self: *Flow, amount: f32) void {
        if (amount > 0) self.x = @min(self.right, self.x + amount);
    }

    fn words(self: *Flow, text: []const u8, font: Font, target: ?NodeId) !void {
        var i: usize = 0;
        while (i < text.len) {
            if (std.ascii.isWhitespace(text[i])) {
                if (font.preformatted) {
                    self.line_height = @max(self.line_height, font.lineHeight());
                    if (text[i] == '\n' or text[i] == '\r') {
                        if (text[i] == '\r' and i + 1 < text.len and text[i + 1] == '\n') i += 1;
                        self.breakLine();
                    } else if (text[i] == '\t') {
                        const tab = @max(1, self.measure(" ", font) * 8);
                        self.x += tab - @mod(self.x - self.left, tab);
                    } else {
                        const from = i;
                        while (i + 1 < text.len and text[i + 1] == ' ') i += 1;
                        self.x += self.measure(" ", font) * @as(f32, @floatFromInt(i - from + 1));
                    }
                    i += 1;
                    continue;
                }
                self.pending_space = true;
                i += 1;
                continue;
            }
            const start = i;
            while (i < text.len and !std.ascii.isWhitespace(text[i])) : (i += 1) {}
            var word = text[start..i];
            var first = true;
            while (word.len > 0) {
                var len = typography.textRun(word).len;
                var width_px = self.measure(word[0..len], font);
                if (first) {
                    // A word spanning multiple runs starts on a fresh line.
                    self.prepareInline(font, if (len == word.len) width_px else std.math.inf(f32));
                    first = false;
                } else if (font.wrap_text) self.breakLine();
                if (font.wrap_text and width_px > self.right - self.x) {
                    len = @max(typography.sequenceLength(word[0]), typography.fitPrefix(self.measure, word[0..len], font, self.right - self.x));
                    width_px = self.measure(word[0..len], font);
                }
                if (!font.wrap_text and font.clip_text and width_px > self.right - self.x) {
                    try self.clipWord(word[0..len], font, target);
                    return;
                }
                try self.drawRun(word[0..len], width_px, font, target);
                word = word[len..];
            }
        }
    }

    fn clipWord(self: *Flow, word: []const u8, font: Font, target: ?NodeId) !void {
        const room = self.right - self.x;
        if (room <= 0) return;
        const ellipsis_width = if (font.ellipsis) self.measure("…", font) else 0;
        const draw_ellipsis = ellipsis_width > 0 and ellipsis_width <= room;
        const available = if (draw_ellipsis) room - ellipsis_width else room;
        const low = typography.fitPrefix(self.measure, word, font, available);
        if (low > 0) try self.drawRun(word[0..low], self.measure(word[0..low], font), font, target);
        if (draw_ellipsis) try self.drawRun("…", ellipsis_width, font, target);
        self.x = self.right;
    }

    fn drawRun(self: *Flow, value: []const u8, width_px: f32, font: Font, target: ?NodeId) !void {
        const height = font.lineHeight();
        const rect: Rect = .{ .x = self.x, .y = self.y, .width = @max(1, width_px), .height = height };
        try self.append(.{ .rect = rect, .content = .{ .text = .{ .value = value, .font = font } } });
        if (target) |id| try self.result.hits.append(self.allocator, .{ .clip = self.clip, .rect = rect, .node = id });
        self.x += width_px;
        self.line_height = @max(self.line_height, height);
    }

    fn prepareInline(self: *Flow, font: Font, width: f32) void {
        const space = if (self.pending_space and self.x > self.left) self.measure(" ", font) else 0;
        self.pending_space = false;
        if (font.wrap_text and self.x > self.left and self.x + space + width > self.right) {
            self.breakLine();
        } else self.x += space;
    }

    fn layoutImage(self: *Flow, node: *const html.Node, patch: css.Style, font: Font, target: ?NodeId, box: Box, is_block: bool) !void {
        const available = box.available;
        const requested = if (node.image) |item|
            Sizing.imageWidth(item, patch, font, available, box.height)
        else if (node.vector) |vector|
            return self.layoutVector(vector, patch, font, target, box)
        else if (node.image_pending and patch.width != null and box.height != null)
            patch.width.?.resolve(font.size, available)
        else {
            if (node.alt.len != 0) try self.words(node.alt, font, target);
            return;
        };

        // Pending images use the declared aspect ratio until pixels arrive.
        const image_width = @min(available, requested, maxWidth(patch, font, available));
        if (is_block) self.x += marginOffset(patch, box.margin, available, image_width);
        if (requested <= 0) return;
        const image_height = if (node.image) |item| image_width * item.height / item.width else box.height.? * image_width / requested;
        if (image_width <= 0 or image_height <= 0) return;
        if (self.x > self.left and self.x + image_width > self.right) self.breakLine();
        const rect: Rect = .{ .x = self.x, .y = self.y, .width = image_width, .height = image_height };
        if (node.image) |item| try self.append(.{ .rect = rect, .content = .{ .image = item.handle } });
        try self.finishImage(rect, target);
    }

    fn layoutVector(self: *Flow, vector: *const svg.Image, patch: css.Style, font: Font, target: ?NodeId, box: Box) !void {
        const available = box.available;
        const border = box.border;
        const natural_width = if (box.height) |h| h * vector.width / vector.height else vector.width;
        const requested = if (patch.width) |w| w.resolve(font.size, available) else natural_width;
        const w = @max(0, @min(available - 2 * border, requested, maxWidth(patch, font, available)));
        const h = box.height orelse (w * vector.height / vector.width);
        if (self.x > self.left and self.x + w + 2 * border > self.right) self.breakLine();
        const outer = Rect{ .x = self.x, .y = self.y, .width = w + 2 * border, .height = h + 2 * border };
        _ = try self.paintBox(outer, box, 0);
        try self.drawVector(vector, .{ .x = self.x + border, .y = self.y + border, .width = w, .height = h });
        return self.finishImage(outer, target);
    }

    fn finishImage(self: *Flow, rect: Rect, target: ?NodeId) !void {
        if (target) |id| try self.result.hits.append(self.allocator, .{ .clip = self.clip, .rect = rect, .node = id });
        self.x += rect.width;
        self.line_height = @max(self.line_height, rect.height);
        self.pending_space = false;
    }
};

fn marginOffset(style: css.Style, margins: css.Sides, available: f32, width: f32) f32 {
    if (style.margin_left == null or style.margin_left.?.unit != .auto) return margins.left;
    const free = @max(0, available - width - margins.right);
    return if (style.margin_right != null and style.margin_right.?.unit == .auto) free / 2 else free;
}

fn defaultMargin(tag: html.Tag) f32 {
    return switch (tag) {
        .h1, .h2, .h3, .h4, .h5, .h6 => 9,
        .body, .p, .pre, .hr => 8,
        .ul, .ol, .blockquote => 4,
        else => 0,
    };
}

fn placeFlexRows(items: []FlexItem, available: f32, gap: f32, wrap: bool, justify: css.Justify) void {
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

fn placeFlexLine(items: []FlexItem, width: f32, gap: f32, justify: css.Justify) void {
    if (items.len == 0) return;
    items[0].starts_line = true;
    const gaps: f32 = @floatFromInt(items.len - 1);
    const usable = @max(@as(f32, @floatFromInt(items.len)), width - gaps * gap);
    var total: f32 = 0;
    for (items) |item| total += item.outerWidth();
    // Redistribute remaining space only among items that can still move.
    // Freeze each item as it reaches a minimum or maximum, preserving the
    // ratios among the other items (including scaled flex-shrink factors).
    const growing = total < usable;
    while (@abs(usable - total) > 0.01) {
        var weights: f32 = 0;
        for (items) |item| weights += item.weight(growing);
        if (weights == 0) break;
        const free = usable - total;
        total = 0;
        var constrained = false;
        for (items) |*item| {
            const wanted = item.width + free * item.weight(growing) / weights;
            item.width = std.math.clamp(wanted, item.min_width, item.max_width);
            constrained = constrained or wanted != item.width;
            total += item.outerWidth();
        }
        if (!constrained) break;
    }
    // Auto margins absorb positive free space before justify-content.
    var remaining = @max(0, width - total - gap * gaps);
    var auto_edges: usize = 0;
    for (items) |item| {
        if (item.auto_left) auto_edges += 1;
        if (item.auto_right) auto_edges += 1;
    }
    if (remaining > 0 and auto_edges > 0) {
        const share = remaining / @as(f32, @floatFromInt(auto_edges));
        for (items) |*item| {
            if (item.auto_left) item.margin_left = share;
            if (item.auto_right) item.margin_right = share;
        }
        remaining = 0;
    }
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
        item.offset = offset + item.margin_left;
        offset += item.outerWidth() + separation;
    }
}
