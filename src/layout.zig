const std = @import("std");
const html = @import("document.zig");
const css = @import("css.zig");
const forms = @import("forms.zig");
const svg = @import("svg.zig");
const Allocator = std.mem.Allocator;
const NodeId = html.NodeId;

pub const Rect = extern struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,

    pub fn contains(self: Rect, x: f32, y: f32) bool {
        return x >= self.x and y >= self.y and x < self.x + self.width and y < self.y + self.height;
    }
};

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
    fn lineHeight(self: Font) f32 {
        return self.fixed_line_height orelse (self.line_scale * self.size);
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
pub const Measure = *const fn ([]const u8, Font) f32;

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
    left: f32,
    right: f32,
    top: f32,
    margin_bottom: f32,
    inset: css.Sides,
    box_index: ?usize,
    hit_index: ?usize,
};

const Table = struct {
    edges: []const f32,
    spacing: f32,
    padding: f32,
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
    grow: f32,
    shrink: f32,
    margin_left: f32,
    margin_right: f32,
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
    table_state: ?Table = null,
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

    fn startLine(self: *Flow) void {
        self.start = self.mark();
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
        self.startLine();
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
            const pad = style.padding(font.size, bounds.width, 0);
            const extra = if (style.border_box orelse (node.control != null)) 0 else pad.left + pad.right + 2 * borderSize(style, font);
            const room = @max(1, bounds.width - left - right - margins.left - margins.right);
            const desired = if (style.width) |w| w.resolve(font.size, bounds.width) + extra else if (style.left != null and style.right != null)
                room
            else if (node.control) |control|
                self.controlWidth(item.id, control, style, font, room)
            else
                self.intrinsicSize(item.id, style, item.font, room).preferred;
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
        self.startLine();
        self.left = left;
        self.right = right;
        self.x = left;
        self.y = top;
        self.line_height = 0;
        self.pending_space = false;
    }

    fn skipNode(node: *const html.Node) bool {
        return node.tag.invisible() and !std.mem.eql(u8, node.name, "svg");
    }

    fn enter(self: *Flow, id: NodeId, parent: ?*const Frame, frames: *std.ArrayList(Frame), flex_item: bool) !?Frame {
        const inherited = if (parent) |frame| frame.font else Font{};
        const parent_target = if (parent) |frame| frame.target else null;
        const list = if (parent) |frame| frame.list else null;
        const node = self.document.get(id);
        if (skipNode(node)) return null;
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
            const icon = self.svgGraphic(id, font, self.right - self.left, self.viewport) orelse return null;
            if (self.x > self.left and self.x + icon.width > self.right and font.wrap_text) self.breakLine();
            const rect = Rect{ .x = self.x, .y = self.y, .width = icon.width, .height = icon.height };
            const before = self.result.commands.items.len;
            try self.drawGraphic(icon, rect);
            if (self.result.commands.items.len != before) {
                if (target) |link| try self.result.hits.append(self.allocator, .{ .clip = self.clip, .rect = rect, .node = link });
                self.x += icon.width;
                self.line_height = @max(self.line_height, icon.height);
                self.pending_space = false;
            }
            return null;
        }
        const parent_height = if (placed) (if (parent.?.containing) |box| box.height else null) else if (parent != null and parent.?.block != null) parent.?.block.?.content_height else null;
        const height = if (patch.height) |h| (if (h.unit == .percent and parent_height == null) null else h.resolve(font.size, parent_height orelse 0)) else null;
        if (node.control) |control| {
            try self.layoutControl(id, control, patch, font, flex_item, height);
            return null;
        }
        const default_margin = defaultMargin(node.tag);
        var default_padding: f32 = 0;
        var background: u32 = 0;
        var border: f32 = 0;
        switch (node.tag) {
            .ul, .ol, .blockquote => default_padding = 9,
            .hr => border = 1,
            else => {},
        }
        background = patch.background orelse background;
        if (self.canvas_node == id) {
            self.result.canvas = background;
            background = 0;
        }
        if (patch.border_width) |length| border = @min(12, length.resolve(font.size, font.size));
        const border_color = patch.border_color orelse 0xff959eaa;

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
            const row = &frames.items[row_index.?].row_state.?;
            const grid = frames.items[table_index.?].table_state.?;
            const edges = grid.edges;
            const column = row.next_column;
            row.next_column += node.columnSpan();
            if (row.next_column < edges.len) {
                self.left = row.left + edges[column];
                self.right = row.left + edges[row.next_column] - grid.spacing;
            } else {
                self.left = row.left;
                self.right = row.right;
            }
            self.setFlowBounds(self.left, self.right, row.top);
            default_padding = grid.padding;
        }
        const available = self.right - self.left;
        const margin_reference = if (flex_item) parent.?.flex.?.right - parent.?.flex.?.left else available;
        var margin = patch.margins(font.size, margin_reference, default_margin);
        if (node.tag != .body) {
            if (patch.margin_left == null) margin.left = 0;
            if (patch.margin_right == null) margin.right = 0;
        }
        if (flex_item) {
            margin.left = 0;
            margin.right = 0;
        }
        const padding = patch.padding(font.size, available, default_padding);
        const is_inline_box = !flex_item and !in_row and node.tag != .img and
            (patch.display == .inline_block or patch.display == .inline_flex or (node.tag == .table and patch.display == .inline_table));
        const inline_box = if (is_inline_box) self.enterInlineBox(id, patch, inherited, margin) else null;
        if (inline_box != null) {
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
        }
        if (!is_block) self.advanceInline(margin.left + padding.left + border);
        if (node.id.len != 0) try self.recordAnchor(id, self.y);
        if (node.tag == .img) {
            if (node.image) |item| {
                const requested = imageWidth(item, patch, font, available, height);
                const image_width = @min(available, requested, maxWidth(patch, font, available));
                if (is_block) self.x += marginOffset(patch, margin, available, image_width);
                try self.imageBox(item.handle, target, image_width, image_width * item.height / item.width);
            } else if (node.vector) |vector| {
                const natural_width = if (height) |h| h * vector.width / vector.height else vector.width;
                const requested = if (patch.width) |w| w.resolve(font.size, available) else natural_width;
                const w = @max(0, @min(available - 2 * border, requested, maxWidth(patch, font, available)));
                const h = height orelse (w * vector.height / vector.width);
                if (self.x > self.left and self.x + w + 2 * border > self.right) self.breakLine();
                const outer = Rect{ .x = self.x, .y = self.y, .width = w + 2 * border, .height = h + 2 * border };
                if (border != 0 or background != 0) try self.append(.{ .rect = outer, .content = .{ .box = .{ .background = background, .border = border_color, .thickness = border } } });
                try self.drawVector(vector, .{ .x = self.x + border, .y = self.y + border, .width = w, .height = h });
                if (target) |link| try self.result.hits.append(self.allocator, .{ .clip = self.clip, .rect = outer, .node = link });
                self.x += outer.width;
                self.line_height = @max(self.line_height, outer.height);
                self.pending_space = false;
            } else if (node.image_pending and patch.width != null and height != null) {
                const declared = patch.width.?.resolve(font.size, available);
                const w = @min(available, declared, maxWidth(patch, font, available));
                if (is_block) self.x += marginOffset(patch, margin, available, w);
                if (declared > 0) try self.imageBox(null, target, w, height.? * w / declared);
            } else if (node.alt.len != 0) {
                try self.words(node.alt, font, target);
            }
            if (is_block) {
                self.breakLine();
                self.y += margin.bottom;
            } else self.advanceInline(margin.right + padding.right + border);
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
            .inline_end = if (is_block) 0 else margin.right + padding.right + border,
            .inline_box = inline_box,
        };
        if (node.tag == .tr and table_index != null and (parent_tag == .table or parent_tag.tableSection())) {
            frame.row = frames.items.len;
            frame.row_state = try self.enterRow(background, height orelse 0, frames.items[table_index.?].table_state.?.spacing);
            frame.row_state.?.alignment = patch.vertical_align orelse .middle;
        }
        if (is_block) {
            const inset: css.Sides = .{
                .top = padding.top + border,
                .right = padding.right + border,
                .bottom = padding.bottom + border,
                .left = padding.left + border,
            };
            // A cell's specified height constrains its row. Leave the cell's
            // content in normal flow so wrapped lines can raise that minimum.
            if (in_row and height != null) {
                const row = &frames.items[row_index.?].row_state.?;
                const extra = if (patch.border_box orelse false) 0 else inset.top + inset.bottom;
                row.bottom = @max(row.bottom, row.top + height.? + extra);
            }
            const room = @max(1, self.right - self.left - margin.left - margin.right);
            var outer_width = room;
            var offset = margin.left;
            // Flex, table cells and inline boxes have already been sized by
            // their own formatting contexts.
            if (!flex_item and !in_row and inline_box == null) {
                const extra = if (patch.border_box orelse false) 0 else inset.left + inset.right;
                const wanted = if (patch.width) |w| w.resolve(font.size, available) + extra else room;
                const minimum = if (patch.min_width) |w| w.resolve(font.size, available) + extra else 0;
                outer_width = @max(1, @min(room, @max(minimum, @min(wanted, maxWidth(patch, font, available) + extra))));
                offset = marginOffset(patch, margin, available, outer_width);
            }
            const outer_left = @min(self.left + offset, self.right - 1);
            const outer_right = outer_left + outer_width;
            // The shape clips the border, background and hit region too.
            // Vertical percentages resolve only after the block has a height.
            const previous_clip = self.clip;
            var shape: @FieldType(Block, "shape") = null;
            if (patch.clip_path) |path| {
                if (path.enabled) {
                    const clip = try self.allocator.create(Clip);
                    clip.* = .{
                        .parent = self.clip,
                        .left = outer_left + path.left.resolve(font.size, outer_width),
                        .right = outer_right - path.right.resolve(font.size, outer_width),
                    };
                    try self.clips.append(self.allocator, clip);
                    shape = .{ .clip = clip, .inset = path, .font_size = font.size };
                    self.clip = clip;
                }
            }
            const box_index = if (background != 0 or border != 0) self.result.commands.items.len else null;
            if (box_index != null) {
                try self.append(.{
                    .rect = .{ .x = outer_left, .y = self.y, .width = outer_right - outer_left, .height = 0 },
                    .content = .{ .box = .{ .background = background, .border = border_color, .thickness = border, .radius = if (patch.radius) |r| r.resolve(font.size, outer_width) else 0 } },
                });
            }
            if (patch.background_image) |bg| {
                if (height) |h| {
                    const path = bg.url[0 .. std.mem.indexOfAny(u8, bg.url, "?#") orelse bg.url.len];
                    if (h > 0 and std.ascii.endsWithIgnoreCase(path, ".svg")) {
                        if (!bg.requested) try self.result.backgrounds.append(self.allocator, bg);
                        if (bg.vector) |vector| {
                            const size = patch.background_size;
                            const desired = if (size != null and size.?.unit != .auto) size.?.resolve(font.size, outer_width) else vector.width;
                            const w = @min(desired, outer_width - 2 * border, h * vector.width / vector.height);
                            try self.drawVector(vector, .{ .x = outer_left + border, .y = self.y + border, .width = w, .height = w * vector.height / vector.width });
                        }
                    }
                }
            }
            const link = (node.tag == .a and node.getAttribute("href") != null) or
                (patch.background_image != null and patch.background_image.?.url.len != 0 and target != null and self.document.get(target.?).tag == .a);
            const hit_index = if (link) self.result.hits.items.len else null;
            if (link) try self.result.hits.append(self.allocator, .{ .clip = self.clip, .node = target.?, .rect = .{ .x = outer_left, .y = self.y, .width = outer_width, .height = 0 } });
            const containing = if (patch.position == .relative or patch.position == .absolute) try self.allocator.create(Rect) else null;
            if (containing) |box| {
                frame.containing = box;
                try self.containing_boxes.append(self.allocator, box);
            }
            frame.block = .{
                .content_height = if (height) |h| @max(0, h - (if (patch.border_box orelse false) inset.top + inset.bottom else 0)) else null,
                .containing = containing,
                .border = border,
                .hit_index = hit_index,
                .previous_clip = previous_clip,
                .shape = shape,
                .previous_alignment = self.alignment,
                .previous_left = self.left,
                .previous_right = self.right,
                .left = outer_left,
                .right = outer_right,
                .top = self.y,
                .margin_bottom = margin.bottom,
                .inset = inset,
                .box_index = box_index,
            };
            const clip_x = (patch.overflow_x orelse css.Overflow.visible).clips();
            const clip_y = (patch.overflow_y orelse css.Overflow.visible).clips();
            if (clip_x or clip_y) {
                const clip = try self.allocator.create(Clip);
                clip.* = .{ .parent = self.clip };
                if (clip_x) {
                    clip.left = outer_left + border;
                    clip.right = outer_right - border;
                }
                if (clip_y) clip.top = self.y + border;
                try self.clips.append(self.allocator, clip);
                self.clip = clip;
            }
            self.startLine();
            if (in_row) {
                const row = &frames.items[row_index.?].row_state.?;
                try row.cells.append(self.allocator, .{
                    .start = self.start,
                    .alignment = patch.vertical_align orelse row.alignment,
                    .box_index = box_index,
                    .clip = if (clip_y) self.clip else null,
                });
            }
            self.alignment = font.alignment;
            self.left = @min(outer_left + inset.left, outer_right - 1);
            self.right = @max(self.left + 1, outer_right - inset.right);
            self.x = self.left;
            self.y += inset.top;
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
            frame.table_state = try self.tableGrid(node, self.right - self.left, font);
            self.y += frame.table_state.?.spacing;
        }
        const container = if (patch.inline_container == true) self.right - self.left else self.document.containerWidth(id);
        if (container) |width_px| try self.document.setChildContainer(id, width_px);
        if (is_flex and node.replacement == null) frame.flex = try self.planFlex(node, patch, font, &frame);
        if (patch.display == .grid and node.replacement == null) frame.flex = try self.planGrid(node, patch, font, &frame);
        if (node.replacement) |text| try self.words(text, font, target);
        return frame;
    }

    fn exitBlock(self: *Flow, block: Block, tag: html.Tag) void {
        self.breakLine();
        // CSS 2.2 §17.5.3: a table's declared height is a minimum. The
        // enclosing line of inline tables needs the full height of its rows.
        if (block.content_height) |height| {
            const bottom = block.top + block.inset.top + height;
            if (tag == .table or tag.tableCell()) {
                self.y = @max(self.y, bottom);
            } else {
                self.y = bottom;
            }
        }
        self.y += block.inset.bottom;
        if (block.containing) |box| box.* = .{
            .x = block.left + block.border,
            .y = block.top + block.border,
            .width = @max(0, block.right - block.left - 2 * block.border),
            .height = @max(0, self.y - block.top - 2 * block.border),
        };
        const rect: Rect = .{ .x = block.left, .y = block.top, .width = block.right - block.left, .height = self.y - block.top };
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

    const Graphic = struct {
        id: NodeId,
        view: svg.ViewBox,
        width: f32,
        height: f32,
        fill: u32,
        color: u32,
    };

    fn svgGraphic(self: *const Flow, id: NodeId, font: Font, width_px: f32, height_px: f32) ?Graphic {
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

    fn svgFill(node: *const html.Node, style: css.Style, current: u32, fallback: u32) u32 {
        const attr = node.getAttribute("fill") orelse "";
        return style.fill orelse if (std.ascii.eqlIgnoreCase(attr, "currentColor")) style.color orelse current else css.paint(attr) orelse fallback;
    }

    // Descend through an icon-only button's wrappers, preserving the button
    // itself as the only activation and focus target.
    fn buttonGraphic(self: *const Flow, id: NodeId, font: Font, available: f32) ?Graphic {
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

    fn drawGraphic(self: *Flow, icon: Graphic, box: Rect) !void {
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
            const fill = svgFill(node, style, icon.color, icon.fill);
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
        const preferred = if (flex_item) available else self.controlWidth(id, control, style, font, available);
        if (preferred == 0) return;
        const margins = if (flex_item) css.Sides.zero else style.margins(font.size, available, 0);
        const box_width = @min(@max(1, available - margins.left - margins.right), preferred, if (flex_item) available else maxWidth(style, font, available));
        const icon = self.buttonGraphic(id, font, available);
        var height = explicit_height orelse if (icon) |graphic_item| graphic_item.height + 8 else switch (control.kind) {
            .checkbox, .radio => @max(16, font.size),
            .multiline => @max(68, font.size * 4),
            else => @max(27, font.size * 1.4 + 7),
        };
        if (explicit_height == null and icon == null and font.wrap_text and self.document.get(id).tag == .button) {
            const label = try forms.buttonText(self.document, self.allocator, id, self.viewport);
            defer self.allocator.free(label);
            var lines = ButtonLines{ .remaining = label };
            var count: f32 = 0;
            const label_space = buttonLabelWidth(style, font, box_width);
            while (lines.next(self.measure, font, label_space) != null) count += 1;
            height = @max(height, count * font.size * 1.35 + 7);
        }
        if (style.display == .block) self.breakLine();
        const space = if (self.pending_space and self.x > self.left) self.measure(" ", font) else 0;
        if (font.wrap_text and self.x > self.left and self.x + space + margins.left + box_width + margins.right > self.right) {
            self.breakLine();
        } else {
            self.x += space;
        }
        self.pending_space = false;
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

    fn controlWidth(self: *const Flow, id: NodeId, control: *const html.Control, style: css.Style, font: Font, available: f32) f32 {
        const preferred: f32 = switch (control.kind) {
            .hidden => return 0,
            .checkbox, .radio => @max(16, font.size),
            .multiline => 320,
            .select => 166,
            .text, .password => 220,
            .unsupported => 136,
            .button, .submit, .reset => measured: {
                const icon = self.buttonGraphic(id, font, available);
                const pad = style.padding(font.size, available, if (icon == null) 12 else 8);
                const extra = pad.left + pad.right + 2 * borderSize(style, font);
                if (icon) |graphic| break :measured graphic.width + extra;
                const label = forms.buttonText(self.document, self.allocator, id, self.viewport) catch break :measured 90;
                defer self.allocator.free(label);
                break :measured if (label.len > 256) available else self.measure(label, font) + extra;
            },
        };
        return if (style.width) |length|
            @max(1, length.resolve(font.size, available))
        else
            preferred;
    }

    fn enterInlineBox(self: *Flow, id: NodeId, style: css.Style, inherited: Font, margins: css.Sides) InlineBox {
        const available = self.right - self.left;
        const font = styledFont(self.document.get(id), style, inherited);
        const content = self.intrinsicSize(id, style, inherited, available);
        const wanted = if (style.width) |length| length.resolve(font.size, available) else content.preferred;
        const width_px = @max(1, @min(available - margins.left - margins.right, wanted, maxWidth(style, font, available)));
        const outer_width = margins.left + width_px + margins.right;
        const space = if (self.pending_space and self.x > self.left) self.measure(" ", font) else 0;
        if (font.wrap_text and self.x > self.left and self.x + space + outer_width > self.right) {
            self.breakLine();
        } else {
            self.x += space;
        }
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

    // Equal fractional tracks with row-major placement. Grid and flex
    // share the row walker so each row grows to its tallest child.
    fn planGrid(self: *Flow, node: *const html.Node, style: css.Style, font: Font, parent: *const Frame) !Flex {
        const available = self.right - self.left;
        const count: usize = style.grid_columns orelse 1;
        const n: f32 = @floatFromInt(count);
        const gap = if (style.column_gap) |v| @min(available / n, v.resolve(font.size, available)) else 0;
        const pitch = (available + gap) / n;
        var items: std.ArrayList(FlexItem) = .empty;
        var next: usize = 0;
        var row: i32 = 1;
        var child = node.first;
        while (child) |id| : (child = self.document.get(id).next) {
            const item = self.document.get(id);
            if (skipNode(item) or (item.tag == .text and std.mem.trim(u8, item.text, " \t\r\n\x0c").len == 0)) continue;
            const patch = self.document.cascade(id, self.viewport);
            if (patch.suppressed() or (item.control != null and item.control.?.kind == .hidden)) continue;
            if (try self.deferAbsolute(id, patch, parent)) continue;
            const line = @min(count, patch.grid_start orelse 0);
            const fixed_row = patch.grid_row orelse 0;
            if (fixed_row != 0 and fixed_row != row) next = 0;
            var start = if (line == 0) next else line - 1;
            const requested = patch.grid_span orelse 1;
            var span = if (requested == 0) count - start else @min(count, requested);
            var wrap = start < next;
            if (line == 0 and (start + span > count or span == 0)) {
                wrap = true;
                start = 0;
                if (requested == 0) span = count;
            }
            // Definite row and column lines can intentionally overlap.
            if (fixed_row > 0) {
                row = fixed_row;
            } else if (wrap) row += 1;
            next = @min(start + span, count);
            const room = @max(1, pitch * @as(f32, @floatFromInt(next - start)) - gap);
            const item_font = styledFont(item, patch, font);
            const margins = patch.margins(item_font.size, room, 0);
            const pad = patch.padding(item_font.size, room, 0);
            const extra = if (patch.border_box orelse false) 0 else pad.left + pad.right + 2 * borderSize(patch, item_font);
            const wanted = if (patch.width) |v| v.resolve(item_font.size, room) + extra else room;
            const used = @max(1, @min(room - margins.left - margins.right, wanted, maxWidth(patch, item_font, room) + extra));
            const own = patch.align_self orelse .auto;
            try items.append(self.allocator, .{
                .id = id,
                .order = row,
                .width = used,
                .min_width = used,
                .max_width = used,
                .grow = 0,
                .shrink = 0,
                .margin_left = 0,
                .margin_right = 0,
                .offset = pitch * @as(f32, @floatFromInt(start)) + marginOffset(patch, margins, room, used),
                .alignment = if (own == .auto) style.align_items orelse .start else own,
            });
        }
        std.mem.sort(FlexItem, items.items, {}, FlexItem.earlier);
        for (items.items, 0..) |*item, index|
            item.starts_line = index == 0 or items.items[index - 1].order != item.order;
        return .{
            .items = try items.toOwnedSlice(self.allocator),
            .left = self.left,
            .right = self.right,
            .top = self.y,
            .bottom = self.y,
            .row_gap = if (style.row_gap) |v| v.resolve(font.size, available) else 0,
            .line_height = null,
        };
    }

    fn planFlex(self: *Flow, node: *const html.Node, style: css.Style, font: Font, parent: *const Frame) !Flex {
        const available = self.right - self.left;
        const column = style.direction == .column;
        const column_gap = if (style.column_gap) |gap| @min(available, gap.resolve(font.size, available)) else 0;
        const row_gap = if (style.row_gap) |gap| @min(available, gap.resolve(font.size, available)) else 0;
        var items: std.ArrayList(FlexItem) = .empty;
        var child = node.first;
        while (child) |id| : (child = self.document.get(id).next) {
            const item = self.document.get(id);
            if (skipNode(item)) continue;
            if (item.tag == .text and std.mem.trim(u8, item.text, " \t\r\n\x0c").len == 0) continue;
            const patch = if (item.tag == .text) css.Style{} else self.document.cascade(id, self.viewport);
            if (patch.suppressed() or (item.control != null and item.control.?.kind == .hidden)) continue;
            if (try self.deferAbsolute(id, patch, parent)) continue;
            const preferred = if (!column and patch.basis != null and patch.basis.? == .length)
                patch.basis.?.length
            else
                patch.width;
            const item_font = styledFont(item, patch, font);
            const margins = patch.margins(item_font.size, available, 0);
            const margin_left = @min(margins.left, @max(0, available - 1));
            const margin_right = @min(margins.right, @max(0, available - margin_left - 1));
            const item_space = @max(1, available - margin_left - margin_right);
            const own = patch.align_self orelse .auto;
            const alignment = if (own == .auto) style.align_items orelse css.Align.stretch else own;
            const stretch = column and alignment == .stretch;
            const content = if (stretch) IntrinsicSize{} else self.intrinsicSize(id, patch, font, available);
            const width_px = if (preferred) |length|
                @max(content.fallback, length.resolve(item_font.size, available))
            else if (stretch)
                item_space
            else
                content.preferred;
            const limit = @min(item_space, maxWidth(patch, item_font, available));
            const min_width = flexMinimum(patch, item_font, available, @min(limit, width_px), content.minimum);
            const minimum = @max(1, @min(min_width, item_space));
            const maximum = @max(minimum, limit);
            const base = std.math.clamp(width_px, minimum, maximum);
            try items.append(self.allocator, .{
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
            });
        }

        // Stable ordering preserves source order within each order group.
        std.mem.sort(FlexItem, items.items, {}, FlexItem.earlier);
        if (!column) {
            var start: usize = 0;
            var occupied: f32 = 0;
            for (items.items, 0..) |item, index| {
                const outer_width = item.margin_left + item.width + item.margin_right;
                if (index != start and (style.wrap orelse false) and occupied + column_gap + outer_width > available + 0.01) {
                    placeFlexLine(items.items[start..index], available, column_gap, style.justify orelse .start);
                    start = index;
                    occupied = 0;
                }
                if (index != start) occupied += column_gap;
                occupied += outer_width;
            }
            placeFlexLine(items.items[start..], available, column_gap, style.justify orelse .start);
        }
        return .{
            .items = try items.toOwnedSlice(self.allocator),
            .left = self.left,
            .right = self.right,
            .top = self.y,
            .bottom = self.y,
            .line_height = if (!column and !(style.wrap orelse false)) parent.block.?.content_height else null,
            .row_gap = row_gap,
        };
    }

    const IntrinsicSize = struct {
        preferred: f32 = 0,
        minimum: f32 = 0,
        fallback: f32 = 0,
        control_width: f32 = 0,
    };

    fn intrinsicSize(self: *const Flow, root: NodeId, root_style: css.Style, inherited: Font, available: f32) IntrinsicSize {
        return self.intrinsicItem(root, root_style, inherited, available, 0);
    }

    // Adjacent items in a nested row contribute their combined widths.
    // Fall back to the iterative block measurement for very deep nesting.
    fn intrinsicItem(self: *const Flow, id: NodeId, style: css.Style, inherited: Font, available: f32, depth: usize) IntrinsicSize {
        const node = self.document.get(id);
        if (depth >= 32 or (style.display != .flex and style.display != .inline_flex) or
            style.direction == .column or node.control != null or node.replacement != null or node.first == null)
            return self.measureContent(id, style, inherited, available, depth);

        const font = styledFont(node, style, inherited);
        const gap = if (style.column_gap) |v| v.resolve(font.size, available) else 0;
        const padding = style.padding(font.size, available, 0);
        const inset = padding.left + padding.right + 2 * borderSize(style, font);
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

    fn flexMinimum(style: css.Style, font: Font, available: f32, basis: f32, content: f32) f32 {
        if (style.min_width) |w| if (w.unit != .auto) return w.resolve(font.size, available);
        if ((style.overflow_x orelse css.Overflow.visible).scrollable()) return 0;
        return @min(basis, content);
    }

    fn measureContent(self: *const Flow, root: NodeId, root_style: css.Style, inherited: Font, available: f32, depth: usize) IntrinsicSize {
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

            if (std.mem.eql(u8, node.name, "svg")) {
                if (self.svgGraphic(entry.id, font, available, self.viewport)) |icon| {
                    line += icon.width;
                    result.minimum = @max(result.minimum, icon.width + entry.outer);
                }
            } else if (!node.tag.invisible() and !style.suppressed()) {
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
                    if (cursor == null and count > 0) {
                        count -= 1;
                        cursor = pending[count];
                    }
                    continue;
                }
                var outer = entry.outer;
                if (entry.id != root and node.tag != .text) {
                    const padding = style.padding(font.size, available, 0);
                    const margins = style.margins(font.size, available, 0);
                    const border = borderSize(style, font);
                    const extra = if (node.control != null) 0 else padding.left + padding.right + border * 2;
                    line += margins.left + margins.right;
                    if (block) outer += margins.left + margins.right + extra;
                    // Definite widths constrain the contribution of a nested
                    // block to its parent's intrinsic size.
                    if (block and style.width != null and style.width.?.unit != .percent) {
                        const width_px = style.width.?.resolve(font.size, available) + if (style.border_box orelse false) @as(f32, 0) else extra;
                        line += width_px;
                        result.minimum = @max(result.minimum, width_px + margins.left + margins.right + entry.outer);
                        if (cursor == null and count > 0) {
                            count -= 1;
                            cursor = pending[count];
                        }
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
                    if (cursor == null and count > 0) {
                        count -= 1;
                        cursor = pending[count];
                    }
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
                    const min_word = if (font.wrap_anywhere and font.wrap_text) self.measure(word[0..sequenceLength(word[0])], font) else width_px;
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
            if (cursor == null and count > 0) {
                count -= 1;
                cursor = pending[count];
            }
        }
        const font = styledFont(self.document.get(root), root_style, inherited);
        const padding = root_style.padding(font.size, available, 0);
        const border = borderSize(root_style, font);
        // Native control measurements already include the border and padding.
        const insets = if (self.document.get(root).control != null) 0 else @ceil(padding.left + padding.right + border * 2);
        result.preferred = @ceil(@max(result.preferred, line)) + insets;
        result.minimum = if (font.wrap_text) @ceil(result.minimum) + insets else result.preferred;
        if (result.fallback > 0) result.fallback = @ceil(result.fallback) + insets;
        return result;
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

    const Column = struct {
        minimum: f32 = 0,
        preferred: f32 = 0,
        specified: bool = false,
    };
    const Span = struct { start: usize, end: usize, size: Column };

    // Measure ordinary cells first. A spanning cell contributes only the
    // deficit beyond the combined widths of the columns it covers.
    fn tableGrid(self: *Flow, node: *const html.Node, available: f32, font: Font) !Table {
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

    fn measureColumns(self: *Flow, row_id: NodeId, inherited: Font, available: f32, padding: f32, columns: *std.ArrayList(Column), spans: *std.ArrayList(Span)) !void {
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
                const pad = style.padding(cell_font.size, available, padding);
                const inset = if (style.border_box orelse false) 0 else pad.left + pad.right + 2 * borderSize(style, cell_font);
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
            const space_width = if (self.pending_space and self.x > self.left) self.measure(" ", font) else 0;
            self.pending_space = false;
            if (font.wrap_text and self.x > self.left and self.x + space_width + self.width(word, font) > self.right) {
                self.breakLine();
            } else {
                self.x += space_width;
            }
            while (word.len > 0) {
                var len: usize = @min(word.len, 256);
                while (len < word.len and word[len] & 0xc0 == 0x80) len -= 1;
                var width_px = self.measure(word[0..len], font);
                if (font.wrap_text and width_px > self.right - self.x) {
                    len = @max(sequenceLength(word[0]), fitPrefix(self.measure, word[0..len], font, self.right - self.x));
                    width_px = self.measure(word[0..len], font);
                }
                if (!font.wrap_text and font.clip_text and width_px > self.right - self.x) {
                    try self.clipWord(word[0..len], font, target);
                    return;
                }
                try self.drawRun(word[0..len], width_px, font, target);
                word = word[len..];
                if (font.wrap_text and word.len > 0) self.breakLine();
            }
        }
    }

    fn clipWord(self: *Flow, word: []const u8, font: Font, target: ?NodeId) !void {
        const room = self.right - self.x;
        if (room <= 0) return;
        const ellipsis_width = if (font.ellipsis) self.measure("…", font) else 0;
        const draw_ellipsis = ellipsis_width > 0 and ellipsis_width <= room;
        const available = if (draw_ellipsis) room - ellipsis_width else room;
        const low = fitPrefix(self.measure, word, font, available);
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

    fn width(self: *Flow, text: []const u8, font: Font) f32 {
        if (text.len > 256) return self.right - self.left + 1;
        return self.measure(text, font);
    }

    fn imageWidth(item: html.Image, style: css.Style, font: Font, available: f32, height: ?f32) f32 {
        if (style.width) |w| return w.resolve(font.size, available);
        if (height) |h| return h * item.width / item.height;
        return item.width;
    }

    fn imageBox(self: *Flow, handle: ?*anyopaque, target: ?NodeId, image_width: f32, image_height: f32) !void {
        if (image_width <= 0 or image_height <= 0) return;
        if (self.x > self.left and self.x + image_width > self.right) self.breakLine();
        const rect: Rect = .{ .x = self.x, .y = self.y, .width = image_width, .height = image_height };
        if (handle) |pixels| try self.append(.{ .rect = rect, .content = .{ .image = pixels } });
        if (target) |id| try self.result.hits.append(self.allocator, .{ .clip = self.clip, .rect = rect, .node = id });
        self.x += rect.width;
        self.line_height = @max(self.line_height, rect.height);
        self.pending_space = false;
    }
};

fn styledFont(node: *const html.Node, style: css.Style, inherited: Font) Font {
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

fn borderSize(style: css.Style, font: Font) f32 {
    return if (style.border_width) |length| @min(12, length.resolve(font.size, font.size)) else 0;
}

fn maxWidth(style: css.Style, font: Font, available: f32) f32 {
    const limit = style.max_width orelse return available;
    return if (limit.unit == .auto) available else limit.resolve(font.size, available);
}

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

fn placeFlexLine(items: []FlexItem, width: f32, gap: f32, justify: css.Justify) void {
    if (items.len == 0) return;
    items[0].starts_line = true;
    const gaps: f32 = @floatFromInt(items.len - 1);
    const usable = @max(@as(f32, @floatFromInt(items.len)), width - gaps * gap);
    var total: f32 = 0;
    for (items) |item| total += item.margin_left + item.width + item.margin_right;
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
            total += item.margin_left + item.width + item.margin_right;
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
        offset += item.margin_left + item.width + item.margin_right + separation;
    }
}

// The whole run is known to overflow. Find the longest fitting prefix
// without splitting a UTF-8 sequence. Clipping and wrapping share metrics.
fn fitPrefix(measure: Measure, word: []const u8, font: Font, available: f32) usize {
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

pub fn buttonLabelWidth(style: css.Style, font: Font, width: f32) f32 {
    const pad = style.padding(font.size, width, 7);
    return @max(0, width - pad.left - pad.right - 2 * borderSize(style, font));
}

// Both native painters and layout consume exactly the same label lines.
pub const ButtonLines = struct {
    remaining: []const u8,

    pub fn next(self: *ButtonLines, measure: Measure, font: Font, available: f32) ?[]const u8 {
        const text = std.mem.trimStart(u8, self.remaining, " ");
        if (text.len == 0 or available <= 0) return null;
        var end: usize = @min(256, text.len);
        while (end < text.len and text[end] & 0xc0 == 0x80) end -= 1;
        if (measure(text[0..end], font) > available) end = fitPrefix(measure, text[0..end], font, available);
        if (end == 0) return null;
        if (end < text.len and text[end] != ' ') {
            if (std.mem.lastIndexOfScalar(u8, text[0..end], ' ')) |space| end = space;
        }
        self.remaining = text[end..];
        return text[0..end];
    }
};

fn sequenceLength(byte: u8) usize {
    return std.unicode.utf8ByteSequenceLength(byte) catch 1;
}

test "shared layout wraps, records hit targets and resolves element anchors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const doc = try html.Document.parse(allocator, "<p id=top><a href=/next>hello lovely world</a></p>", false);
    const measure = struct {
        fn run(text: []const u8, _: Font) f32 {
            return @as(f32, @floatFromInt(text.len)) * 8;
        }
    }.run;
    // At 115px the first two words fit inside the default 8px margins.
    const wider = try Layout.make(allocator, &doc, 115, measure);
    try std.testing.expectEqual(wider.commands.items[0].rect.y, wider.commands.items[1].rect.y);
    const layout = try Layout.make(allocator, &doc, 105, measure);
    try std.testing.expectEqual(@as(usize, 3), layout.commands.items.len);
    try std.testing.expect(layout.commands.items[1].rect.y > layout.commands.items[0].rect.y);
    const hit = layout.hits.items[0];
    try std.testing.expectEqualStrings("/next", doc.get(layout.hit(hit.rect.x + 1, hit.rect.y + 1).?).href);
    try std.testing.expect(layout.anchors.contains(doc.find("top").?));
}

test "documents can exceed the former node and nesting limits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var source: std.ArrayList(u8) = .empty;
    const depth = 50_000;
    for (0..depth) |_| try source.appendSlice(allocator, "<DiV>");
    try source.appendSlice(allocator, "<span id=deep>Inside</span>");
    for (0..depth) |_| try source.appendSlice(allocator, "</dIv>");
    try source.appendSlice(allocator, "<p id=after>After</p>");

    const doc = try html.Document.parse(allocator, source.items, false);
    try std.testing.expect(doc.nodes.items.len > depth);
    try std.testing.expectEqualStrings("InsideAfter", try doc.textContent(allocator, 0));
    const first = doc.get(0).first.?;
    try std.testing.expectEqual(doc.find("after"), doc.get(first).next);

    const measure = struct {
        fn run(text: []const u8, _: Font) f32 {
            return @as(f32, @floatFromInt(text.len)) * 8;
        }
    }.run;
    const layout = try Layout.make(allocator, &doc, 800, measure);
    try std.testing.expectEqual(@as(usize, 2), layout.commands.items.len);
    try std.testing.expectEqualStrings("Inside", layout.commands.items[0].content.text.value);
    try std.testing.expectEqualStrings("After", layout.commands.items[1].content.text.value);
    try std.testing.expect(layout.anchors.contains(doc.find("deep").?));
    try std.testing.expect(layout.commands.items[0].rect.y < layout.commands.items[1].rect.y);
}

test "registry tables keep column positions and wrapped rows across window widths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source =
        "<noscript><p>JavaScript is disabled.</p></noscript>" ++
        "<table><thead><tr><th>TLD<th>Status<th>Type<th>Manager<th>Script<th>System<th>Sort" ++
        "<tbody><tr><td><a href='/domains/root/db/example'>.example</a><td>Active<td>Generic" ++
        "<td>The registry operator has a deliberately long name in this fixture that wraps on narrow windows" ++
        "<td>Latn<td>Latin<td>en_example" ++
        "<tr><td>.next<td>Retired<td>Generic<td><td>Latn<td>Latin<td>en_next</table><p>Footer";
    const doc = try html.Document.parse(allocator, source, false);
    const lookup = struct {
        fn measure(text: []const u8, _: Font) f32 {
            return @as(f32, @floatFromInt(text.len)) * 7;
        }

        fn run(layout: *const Layout, word: []const u8) ?Command {
            // Verify the entire label even when it spans multiple lines.
            for (layout.commands.items, 0..) |first, i| {
                var remaining = word;
                for (layout.commands.items[i..]) |command| {
                    if (command.content != .text) break;
                    const part = command.content.text.value;
                    if (!std.mem.startsWith(u8, remaining, part)) break;
                    remaining = remaining[part.len..];
                    if (remaining.len == 0) return first;
                }
            }
            return null;
        }
    };
    for ([_]f32{ 960, 430 }) |window_width| {
        const layout = try Layout.make(allocator, &doc, window_width, lookup.measure);
        const tld_heading = lookup.run(&layout, "TLD").?;
        const manager_heading = lookup.run(&layout, "Manager").?;
        const active = lookup.run(&layout, "Active").?;
        const retired = lookup.run(&layout, "Retired").?;
        const country = lookup.run(&layout, "Latn").?;
        const manager = lookup.run(&layout, "registry").?;
        const wrapped = lookup.run(&layout, "windows").?;
        const footer = lookup.run(&layout, "Footer").?;
        try std.testing.expect(manager_heading.rect.x > tld_heading.rect.x);
        try std.testing.expectEqual(active.rect.x, retired.rect.x);
        try std.testing.expect(country.rect.x > manager.rect.x);
        try std.testing.expect(wrapped.rect.y < retired.rect.y);
        try std.testing.expect(retired.rect.y < footer.rect.y);
        try std.testing.expect(lookup.run(&layout, "JavaScript") != null);
        const link = layout.hits.items[0];
        try std.testing.expectEqualStrings("/domains/root/db/example", doc.get(layout.hit(link.rect.x + 1, link.rect.y + 1).?).href);
    }
}

test "flex rows align cards, respond to width rules and omit hidden overlays" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const doc = try html.Document.parse(
        allocator,
        "<style> .cards { display:flex; flex-wrap:wrap; gap:12px 1rem } " ++
            ".cards > .card { flex:1 1 200px; margin-left:1rem; padding:0 8px } " ++
            ".card .tooltip { position:absolute; visibility:hidden } " ++
            "@media (max-width:500px) { .cards > .card { flex:0 0 100%; margin-left:0 } }" ++
            "</style><div class=cards><div class=card>First<span class=tooltip>Tooltip</span></div>" ++
            "<div class=card>Second</div></div><p>Footer</p>",
        false,
    );
    const lookup = struct {
        fn measure(text: []const u8, _: Font) f32 {
            return @as(f32, @floatFromInt(text.len)) * 7;
        }

        fn findText(layout: *const Layout, value: []const u8) ?Rect {
            for (layout.commands.items) |command| {
                if (command.content == .text and std.mem.eql(u8, command.content.text.value, value)) return command.rect;
            }
            return null;
        }
    };

    const wide = try Layout.make(allocator, &doc, 900, lookup.measure);
    const first_wide = lookup.findText(&wide, "First").?;
    const second_wide = lookup.findText(&wide, "Second").?;
    try std.testing.expectEqual(first_wide.y, second_wide.y);
    try std.testing.expect(second_wide.x > first_wide.x + 200);
    try std.testing.expect(lookup.findText(&wide, "Tooltip") == null);

    const narrow = try Layout.make(allocator, &doc, 480, lookup.measure);
    const first_narrow = lookup.findText(&narrow, "First").?;
    const second_narrow = lookup.findText(&narrow, "Second").?;
    const footer = lookup.findText(&narrow, "Footer").?;
    try std.testing.expectEqual(first_narrow.x, second_narrow.x);
    try std.testing.expect(second_narrow.y >= first_narrow.y + first_narrow.height + 12);
    try std.testing.expect(footer.y > second_narrow.y);
}

test "flex headings and picture fallback stay readable and inline link spacing is applied" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const doc = try html.Document.parse(
        allocator,
        "<style>.heading, .title, .detail, .icon { display:flex } " ++
            ".heading { justify-content:space-between; flex-wrap:wrap } " ++
            ".title h1 {font-size:2rem; margin:0} " ++
            ".icon, .icon img { width:24px; flex-shrink:0 } .icon {margin-right:14px} " ++
            "nav a { margin-left:4px; padding:4px 6px; text-decoration:none }" ++
            "</style><nav><a href=/domains>Domains</a><a href=/protocols>Protocols</a></nav>" ++
            "<div class=heading><div class=title><h1>.courses</h1></div><span>Active</span></div>" ++
            "<div class=detail><div class=icon><img alt=Address src=address.svg></div><div>Street</div></div>",
        false,
    );
    const lookup = struct {
        fn measure(value: []const u8, font: Font) f32 {
            return @as(f32, @floatFromInt(value.len)) * font.size * 0.55;
        }

        fn find(layout: *const Layout, value: []const u8) ?Command {
            for (layout.commands.items) |command| {
                if (command.content == .text and std.mem.eql(u8, command.content.text.value, value)) return command;
            }
            return null;
        }
    };
    for ([_]f32{ 1000, 430 }) |width| {
        const layout = try Layout.make(allocator, &doc, width, lookup.measure);
        const title = lookup.find(&layout, ".courses") orelse return error.SplitTitle;
        const active = lookup.find(&layout, "Active").?;
        try std.testing.expectEqual(@as(f32, 32), title.content.text.font.size);
        try std.testing.expectEqual(title.rect.y, active.rect.y);

        const address = lookup.find(&layout, "Address") orelse return error.SplitFallback;
        const street = lookup.find(&layout, "Street").?;
        try std.testing.expectEqual(address.rect.y, street.rect.y);
        try std.testing.expect(street.rect.x >= address.rect.x + address.rect.width + 14);

        const domains = lookup.find(&layout, "Domains").?;
        const protocols = lookup.find(&layout, "Protocols").?;
        try std.testing.expectEqual(domains.rect.y, protocols.rect.y);
        try std.testing.expectApproxEqAbs(domains.rect.x + domains.rect.width + 16, protocols.rect.x, 0.01);
        try std.testing.expect(!protocols.content.text.font.underline);
        try std.testing.expectEqualStrings("/protocols", doc.get(layout.hit(protocols.rect.x + 1, protocols.rect.y + 1).?).href);
    }
}

test "padded inline blocks in a nowrap flex header fit without splitting links" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const doc = try html.Document.parse(
        allocator,
        "<style>.bar {display:flex; justify-content:flex-end; white-space:nowrap}" ++
            ".group {flex-basis:15px; padding-right:15px} .group.links {flex:0 0 auto}" ++
            ".item {display:inline-block; padding-left:15px} .item a {display:inline-block}" ++
            "</style><div class=bar><div class='group links'>" ++
            "<div class=item><a href=/mail>Gmail</a></div>" ++
            "<div class=item><a href=/images>Images</a></div></div></div>",
        false,
    );
    const lookup = struct {
        fn measure(value: []const u8, font: Font) f32 {
            return @as(f32, @floatFromInt(value.len)) * font.size * 0.55;
        }

        fn find(result: *const Layout, value: []const u8) !Rect {
            for (result.commands.items) |command| {
                if (command.content == .text and std.mem.eql(u8, command.content.text.value, value))
                    return command.rect;
            }
            return error.SplitOrMissingLink;
        }
    };

    for ([_]f32{ 1000, 430 }) |width| {
        const result = try Layout.make(allocator, &doc, width, lookup.measure);
        const mail = try lookup.find(&result, "Gmail");
        const images = try lookup.find(&result, "Images");
        try std.testing.expectEqual(mail.y, images.y);
        try std.testing.expect(images.x >= mail.x + mail.width + 15);
        try std.testing.expect(images.x + images.width < width);
        try std.testing.expectEqualStrings("/images", doc.get(result.hit(images.x + 1, images.y + 1).?).href);
    }
}

test "nowrap table cells with hidden overflow do not paint across neighboring cells" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const doc = try html.Document.parse(
        allocator,
        "<style>.manager {white-space:nowrap; overflow:hidden; text-overflow:ellipsis}</style>" ++
            "<table><tr><th>Manager</th><th>Script</th></tr>" ++
            "<tr><td class=manager>LongAuthorityNameWithManyCharactersWithoutSpaces</td><td>Latn</td></tr></table>",
        false,
    );
    const measure = struct {
        fn run(value: []const u8, _: Font) f32 {
            return @as(f32, @floatFromInt(std.unicode.utf8CountCodepoints(value) catch value.len)) * 8;
        }
    };
    const page = try Layout.make(allocator, &doc, 280, measure.run);
    var ellipsis: ?Rect = null;
    var next_cell: ?Rect = null;
    for (page.commands.items) |command| {
        if (command.content != .text) continue;
        const value = command.content.text.value;
        if (std.mem.eql(u8, value, "…")) ellipsis = command.rect;
        if (std.mem.eql(u8, value, "Latn")) next_cell = command.rect;
    }
    const clipped = ellipsis orelse return error.NoEllipsis;
    const script = next_cell orelse return error.NoSecondCell;
    try std.testing.expectApproxEqAbs(clipped.y, script.y, 1);
    try std.testing.expect(clipped.x + clipped.width < script.x);
}

const TestPage = struct {
    fn measure(text: []const u8, _: Font) f32 {
        return @as(f32, @floatFromInt(text.len)) * 8;
    }

    fn findText(layout: *const Layout, value: []const u8) ?Command {
        for (layout.commands.items) |command|
            if (command.content == .text and std.mem.eql(u8, command.content.text.value, value)) return command;
        return null;
    }
};

test "auto margins, box sizing and canvas colors follow the containing block" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<html><body style="margin:0;background:rgb(12 34 56)">
        \\<main style="width:100%;max-width:400px;box-sizing:border-box;margin:20px auto;padding:16px;
        \\  border:2px solid #123;border-radius:12px;background:white">
        \\<p style="margin:0">Article</p></main>
        \\<div style="width:120px;margin-left:auto;background:#abcd">End</div></body></html>
    , false);
    for ([_]f32{ 800, 320 }) |viewport| {
        const layout = try Layout.make(a, &doc, viewport, TestPage.measure);
        try std.testing.expectEqual(@as(u32, 0xff0c2238), layout.canvas);
        const box = layout.commands.items[0];
        try std.testing.expectEqual(@min(viewport, 400), box.rect.width);
        try std.testing.expectEqual((viewport - box.rect.width) / 2, box.rect.x);
        try std.testing.expectEqual(@as(f32, 12), box.content.box.radius);
        try std.testing.expectEqual(box.rect.x + 18, TestPage.findText(&layout, "Article").?.rect.x);
        try std.testing.expectEqual(viewport - 120, TestPage.findText(&layout, "End").?.rect.x);
        try std.testing.expectEqual(@as(u32, 0xddaabbcc), layout.commands.items[2].content.box.background);
    }
}

test "text alignment moves paint, links and control hit areas together on every line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0;text-align:center;line-height:1.5">
        \\<a href="/chapters">hello<br>go</a>
        \\<div style="text-align:right"><input id="q" style="width:120px"></div>
        \\<a href="/read" style="display:block;padding:10px">Book</a>
        \\<div style="font-size:20px">Larger</div></body>
    , false);
    const layout = try Layout.make(a, &doc, 400, TestPage.measure);
    const hello = TestPage.findText(&layout, "hello").?.rect;
    const go = TestPage.findText(&layout, "go").?.rect;
    try std.testing.expectEqual(@as(f32, 180), hello.x);
    try std.testing.expectEqual(@as(f32, 192), go.x);
    try std.testing.expectEqual(@as(f32, 24), go.y - hello.y);
    try std.testing.expectEqualStrings("/chapters", doc.get(layout.hit(go.x + 1, go.y + 1).?).href);
    try std.testing.expect(layout.hit(2, go.y + 1) == null);
    const field = layout.fieldRect(doc.find("q").?).?;
    try std.testing.expectEqual(@as(f32, 280), field.x);
    try std.testing.expectEqual(doc.find("q"), layout.hit(281, field.y + 1));
    const book = TestPage.findText(&layout, "Book").?.rect;
    try std.testing.expectEqualStrings("/read", doc.get(layout.hit(1, book.y - 5).?).href);
    try std.testing.expectEqual(@as(f32, 30), TestPage.findText(&layout, "Larger").?.rect.height);
}

test "row color comes from the page and HTML background takes precedence over body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<html style="background:#eee"><body style="background:white"><table>
        \\<tr><td>Plain</td></tr><tr style="background:rgba(20,40,60,0.5)"><td>Color</td></tr>
        \\</table></body></html>
    , false);
    const layout = try Layout.make(a, &doc, 500, TestPage.measure);
    try std.testing.expectEqual(@as(u32, 0xffeeeeee), layout.canvas);
    try std.testing.expectEqual(@as(usize, 4), layout.commands.items.len);
    try std.testing.expectEqual(@as(u32, 0xffffffff), layout.commands.items[0].content.box.background);
    try std.testing.expectEqual(@as(u32, 0x8014283c), layout.commands.items[2].content.box.background);
}

test "inherit font choices and preserve preformatted lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a, "<body style='font-family:Missing, serif'><em>Emphasis</em><pre>\n  code\n    more</pre>" ++
        "<p style='font-family:system-ui;font-style:italic'>Label</p>", false);
    const layout = try Layout.make(a, &doc, 400, TestPage.measure);
    const emphasis = TestPage.findText(&layout, "Emphasis").?.content.text.font;
    try std.testing.expect(emphasis.italic and emphasis.family == .serif);
    const code = TestPage.findText(&layout, "code").?;
    const more = TestPage.findText(&layout, "more").?;
    try std.testing.expect(code.content.text.font.family == .monospace);
    try std.testing.expectEqual(code.rect.x + 16, more.rect.x);
    try std.testing.expectEqual(code.rect.y + code.rect.height, more.rect.y);
    const label = TestPage.findText(&layout, "Label").?.content.text.font;
    try std.testing.expect(label.italic and label.family == .sans);
}

test "emergency wrapping fits as much text as possible without splitting UTF-8" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a, "<body style='margin:0'>abcdeféghi</body>", false);
    const layout = try Layout.make(a, &doc, 56, TestPage.measure);
    try std.testing.expectEqual(@as(usize, 2), layout.commands.items.len);
    try std.testing.expectEqualStrings("abcdef", layout.commands.items[0].content.text.value);
    try std.testing.expectEqualStrings("éghi", layout.commands.items[1].content.text.value);
}

test "absolute children resolve against the nearest positioned padding box and leave flow intact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0">
        \\<div style="position:relative;margin:10px;padding:5px;border:2px solid">
        \\<div style="display:flex"><button id="action" style="width:10%;position:absolute;top:2px;right:4px">Go</button>
        \\<input id="entry" style="height:32px"></div></div>
        \\<div>Following</div>
    , false);
    const layout = try Layout.make(a, &doc, 424, TestPage.measure);
    const action = doc.find("action").?;
    const button = layout.fieldRect(action).?;
    try std.testing.expectEqual(@as(f32, 40), button.width);
    try std.testing.expectEqual(@as(f32, 368), button.x);
    try std.testing.expectEqual(@as(f32, 14), button.y);
    try std.testing.expectEqual(@as(f32, 17), layout.fieldRect(doc.find("entry").?).?.x);
    try std.testing.expectEqual(@as(f32, 66), TestPage.findText(&layout, "Following").?.rect.y);
    try std.testing.expectEqual(action, layout.fields.items[0].node);
}

test "nested media rules hide collapsed drawers and ordered flex columns keep their reading width" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<html><style>
        \\:root { --space: .25rem }
        \\main { display: flex; flex-wrap: wrap }
        \\.wrapper .rail {
        \\  @media (width < 50rem) {
        \\    &:not(.expanded, [open]) .panel { display: none }
        \\  }
        \\  .panel { width: calc(var(--space) * 50) }
        \\}
        \\aside { order: 1; width: 80px }
        \\ul { list-style: none }
        \\</style><body style="margin:0"><main class=wrapper>
        \\<aside>Ads</aside><div class=rail><div class=panel><ul><li>Index</li></ul></div></div>
        \\<article style="flex:1 0 0%">Story</article></main>
        \\<div class=wrapper><div class="rail expanded"><div class=panel>Open</div></div></div>
        \\</body></html>
    , false);
    for ([_]f32{ 390, 800, 1200 }) |width| {
        const page = try Layout.make(a, &doc, width, TestPage.measure);
        const story = TestPage.findText(&page, "Story").?.rect;
        const ad = TestPage.findText(&page, "Ads").?.rect;
        try std.testing.expectEqual(width >= 800, TestPage.findText(&page, "Index") != null);
        try std.testing.expect(TestPage.findText(&page, "Open") != null);
        try std.testing.expect(TestPage.findText(&page, "•") == null);
        try std.testing.expectApproxEqAbs(@as(f32, if (width >= 800) 200 else 1), story.x, 1);
        try std.testing.expectApproxEqAbs(width - 80, ad.x, 1);
    }
}

test "intrinsic widths include content following many hidden siblings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var markup: std.ArrayList(u8) = .empty;
    try markup.appendSlice(a, "<div style='display:flex'><div>");
    for (0..50) |_| try markup.appendSlice(a, "<span hidden>skip</span>");
    try markup.appendSlice(a, "LongerContent</div><div>Next</div></div>");
    const doc = try html.Document.parse(a, markup.items, false);
    const page = try Layout.make(a, &doc, 390, TestPage.measure);
    const text = TestPage.findText(&page, "LongerContent").?.rect;
    try std.testing.expect(TestPage.findText(&page, "Next").?.rect.x >= text.x + text.width);
}

test "off-canvas panels with negative viewport margins leave room for the main column" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<style>.grid,.tray{display:flex}.tray{margin-right:-100vw}
        \\.panel{width:100vw} main{flex:1 0 0%}</style>
        \\<div class=grid><div><div class=tray><div class=panel></div></div></div><main>Story</main></div>
    , false);
    for ([_]f32{ 390, 1000 }) |width| {
        const page = try Layout.make(a, &doc, width, TestPage.measure);
        try std.testing.expect(TestPage.findText(&page, "Story").?.rect.x < 24);
    }
}

test "nested flex toolbars shrink and wrap labels without losing button targets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<style>body{margin:0}.row{display:flex;gap:8px;justify-content:space-between}
        \\@media screen and (max-width:480px){.first{width:100%}}</style>
        \\<body><div class=row><button class=first id=first>Table of contents</button>
        \\<div class=row><button id=second>More info</button><button id=third>Read more stories</button></div></div></body>
    , false);
    for ([_]f32{ 320, 390, 768 }) |viewport| {
        const page = try Layout.make(a, &doc, viewport, TestPage.measure);
        try std.testing.expectEqual(viewport, page.width);
        var last: f32 = 0;
        var wrapped = false;
        for ([_][]const u8{ "first", "second", "third" }) |name| {
            const id = doc.find(name).?;
            const rect = page.fieldRect(id).?;
            try std.testing.expect(rect.x >= last and rect.x + rect.width <= viewport + 0.01);
            try std.testing.expectEqual(id, page.hit(rect.x + rect.width / 2, rect.y + rect.height / 2).?);
            last = rect.x + rect.width;
            wrapped = wrapped or rect.height > 40;
        }
        try std.testing.expectEqual(viewport < 480, wrapped);
    }
}

test "flex constraints redistribute space and used control widths are resolved once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><div style="display:flex;gap:10px">
        \\<input id=left style="width:50%;min-width:0;flex-grow:1;max-width:120px">
        \\<input id=right style="flex:1;min-width:0"></div>
        \\<div style="display:flex"><div style="min-width:0;flex:1 1 auto">
        \\abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz</div><button id=go style="flex:none">Go</button></div></body>
    , false);
    const page = try Layout.make(a, &doc, 400, TestPage.measure);
    try std.testing.expectEqual(@as(f32, 120), page.fieldRect(doc.find("left").?).?.width);
    try std.testing.expectEqual(@as(f32, 270), page.fieldRect(doc.find("right").?).?.width);
    try std.testing.expectEqual(@as(f32, 400), page.width);
    const go = page.fieldRect(doc.find("go").?).?;
    try std.testing.expectApproxEqAbs(@as(f32, 400), go.x + go.width, 0.01);
}

test "overflow clips nested slides, positioned controls and hit regions to the padding box" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><div style="width:180px;overflow:hidden;position:relative">
        \\<div style="display:flex;overflow-x:clip;width:160px">
        \\<div style="flex:none;width:120px">Visible</div>
        \\<a href=/more id=link style="flex:none;width:120px;background:red">More</a>
        \\<button id=off style="flex:none">Offscreen</button></div>
        \\<div style="position:absolute;top:40px;left:0;width:100px"><button id=outside>Outside</button></div>
        \\</div></body>
    , false);
    const page = try Layout.make(a, &doc, 200, TestPage.measure);
    try std.testing.expectEqual(@as(f32, 200), page.width);
    try std.testing.expectEqual(doc.find("link").?, page.hit(129, 5).?);
    try std.testing.expect(page.hit(165, 5) == null);
    try std.testing.expect(page.fields.items.len == 0);
    var partial = false;
    for (page.commands.items) |command| {
        try std.testing.expect(command.visibleRect().x + command.visibleRect().width <= 160);
        if (command.content == .box) {
            try std.testing.expect(command.needsClip());
            try std.testing.expectEqual(@as(f32, 40), command.visibleRect().width);
            partial = true;
        }
    }
    try std.testing.expect(partial);
}

test "unclipped preformatted lines remain reachable and resize removes horizontal overflow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><pre><a href=/code id=code>0123456789012345678901234567890123456789</a></pre></body>
    , false);
    const narrow = try Layout.make(a, &doc, 200, TestPage.measure);
    try std.testing.expectEqual(@as(f32, 320), narrow.width);
    const hit = narrow.hits.items[0];
    try std.testing.expectEqual(doc.find("code").?, narrow.hit(300, hit.rect.y + 1).?);
    const wide = try Layout.make(a, &doc, 500, TestPage.measure);
    try std.testing.expectEqual(@as(f32, 500), wide.width);
}

test "button label lines wrap at spaces and split long tokens at character boundaries" {
    var lines = ButtonLines{ .remaining = "A short label 🍎🍎🍎" };
    for ([_][]const u8{ "A short", "label", "🍎🍎", "🍎" }) |part|
        try std.testing.expectEqualStrings(part, lines.next(TestPage.measure, .{}, 64).?);
    try std.testing.expect(lines.next(TestPage.measure, .{}, 64) == null);
}

test "explicit padding replaces default button chrome in a narrow flex header" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><div style="display:flex;justify-content:flex-end;gap:5px">
        \\<button style="padding:0 5px">Save</button>
        \\<button id=small style="padding:0 5px">X</button></div></body>
    , false);
    const page = try Layout.make(a, &doc, 65, TestPage.measure);
    try std.testing.expectEqual(@as(f32, 65), page.width);
    try std.testing.expectEqual(@as(f32, 18), page.fieldRect(doc.find("small").?).?.width);
}

test "nested clips move with aligned inline boxes and retain the image aspect ratio" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = try html.Document.parse(a,
        \\<body style="margin:0;text-align:right"><div style="display:inline-block;overflow:hidden;width:100px;height:20px">
        \\<a href=/image><img src=/test></a></div></body>
    , false);
    var handle: u8 = 0;
    doc.nodes.items[doc.images.items[0]].image = .{ .handle = &handle, .width = 100, .height = 80 };
    const page = try Layout.make(a, &doc, 300, TestPage.measure);
    const image = page.commands.items[0];
    try std.testing.expect(image.content == .image);
    try std.testing.expectEqual(@as(f32, 80), image.rect.height);
    try std.testing.expectEqual(Rect{ .x = 200, .y = 0, .width = 100, .height = 20 }, image.visibleRect());
    try std.testing.expect(page.hit(230, 10) != null);
    try std.testing.expect(page.hit(230, 40) == null);
}

test "inline tables grow past their declared height and keep caption links above the next thumbnail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = try html.Document.parse(a,
        \\<style>body{margin:0}table{display:inline-table;width:175px;height:180px}
        \\img{height:140px}td{padding:7px}</style><body>
        \\<table><tr><td><img src=/first></td></tr>
        \\<tr><td><a href=/details id=details>Two animals in a winter garden<div>photos.example</div></a></td></tr></table><table>
        \\<tr><td><img src=/second></td></tr><tr><td>Short</td></tr></table><table>
        \\<tr><td><a id=third href=/third><img src=/third></a></td></tr></table></body>
    , false);
    var handle: u8 = 0;
    for (doc.images.items) |id| doc.nodes.items[id].image = .{ .handle = &handle, .width = 140, .height = 140 };
    for ([_]f32{ 350, 200 }) |width| {
        const page = try Layout.make(a, &doc, width, TestPage.measure);
        var images: [3]Rect = undefined;
        var count: usize = 0;
        for (page.commands.items) |command| {
            if (command.content != .image) continue;
            images[count] = command.rect;
            count += 1;
        }
        try std.testing.expectEqual(images.len, count);
        try std.testing.expectEqual(width == 350, images[1].y == images[0].y);
        const caption = TestPage.findText(&page, "photos.example").?;
        const source = caption.visibleRect();
        try std.testing.expectEqual(caption.rect.height, source.height);
        const next = if (width == 350) images[2] else images[1];
        try std.testing.expect(source.y >= images[0].y + images[0].height);
        try std.testing.expect(next.y >= source.y + source.height);
        try std.testing.expectEqual(doc.find("details").?, page.hit(source.x + 2, source.y + source.height - 1).?);
        try std.testing.expectEqual(doc.find("third").?, page.hit(images[2].x + 2, images[2].y + 2).?);
    }
}

test "row and cell heights are lower bounds and a taller table still reserves its height" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<style>body,td{margin:0;padding:0}</style><body>
        \\<table style="height:200px"><tbody>
        \\<tr style="height:50px"><td>First</td></tr>
        \\<tr><td style="height:10px">Second<br>Wrapped</td><td>Side</td></tr>
        \\<tr><td style="height:60px">Third</td></tr>
        \\<tr><td>Last</td></tr></tbody></table><div>After</div></body>
    , false);
    const page = try Layout.make(a, &doc, 600, TestPage.measure);
    const second = TestPage.findText(&page, "Second").?.rect;
    const wrapped = TestPage.findText(&page, "Wrapped").?.rect;
    const third = TestPage.findText(&page, "Third").?.rect;
    try std.testing.expectEqual(@as(f32, 50), second.y);
    try std.testing.expect(third.y >= wrapped.y + wrapped.height);
    try std.testing.expectEqual(third.y + 60, TestPage.findText(&page, "Last").?.rect.y);
    try std.testing.expectEqual(@as(f32, 200), TestPage.findText(&page, "After").?.rect.y);
}

test "aligned flex items move clips, anchors, editors and positioned children together" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0;--align:center;--ink:rebeccapurple">
        \\<div style="display:flex;height:100px;align-items:var(--align);justify-content:space-evenly">
        \\<a href="/jump" id=link style="width:100px;height:30px;position:relative;overflow:hidden;background:var(--ink)">
        \\<span style="position:absolute;left:4px;top:3px">Jump</span></a>
        \\<input id=q style="width:100px;height:32px;align-self:flex-end">
        \\</div></body>
    , false);
    const page = try Layout.make(a, &doc, 500, TestPage.measure);
    const link = doc.find("link").?;
    const q = doc.find("q").?;
    const field = page.fieldRect(q).?;
    try std.testing.expectEqual(@as(f32, 300), field.x);
    try std.testing.expectEqual(@as(f32, 100), field.y + field.height);
    try std.testing.expectEqual(field.y, page.anchors.get(q).?);
    try std.testing.expectEqual(q, page.hit(302, 98).?);
    try std.testing.expectEqual(@as(f32, 35), page.anchors.get(link).?);
    try std.testing.expectEqual(@as(u32, 0xff663399), page.commands.items[0].content.box.background);
    try std.testing.expectEqual(@as(f32, 35), page.commands.items[0].rect.y);
    const jump = TestPage.findText(&page, "Jump").?;
    try std.testing.expectEqual(@as(f32, 104), jump.rect.x);
    try std.testing.expectEqual(@as(f32, 38), jump.rect.y);
    try std.testing.expectEqual(jump.rect, jump.visibleRect());
    try std.testing.expectEqual(link, page.hit(110, 40).?);
    try std.testing.expect(page.hit(110, 1) == null);
}

test "wrapped flex rows align independently and columns align across the available width" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><style>main,section{display:flex;align-items:center} main{flex-wrap:wrap;row-gap:10px}
        \\section{flex-direction:column} div{width:100px;height:20px}</style>
        \\<main><div style="height:60px"></div><div>A</div><div>B</div><div style="height:40px"></div></main>
        \\<section><div>C</div><div style="align-self:end">D</div></section></body>
    , false);
    const page = try Layout.make(a, &doc, 220, TestPage.measure);
    try std.testing.expectEqual(@as(f32, 20), TestPage.findText(&page, "A").?.rect.y);
    try std.testing.expectEqual(@as(f32, 80), TestPage.findText(&page, "B").?.rect.y);
    try std.testing.expectEqual(@as(f32, 60), TestPage.findText(&page, "C").?.rect.x);
    try std.testing.expectEqual(@as(f32, 120), TestPage.findText(&page, "D").?.rect.x);
}

test "responsive links can inherit wrapping and color without styling placeholder anchors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<style>body{margin:0;color:#124} a:any-link {color:blue;white-space:nowrap}
        \\a:link {font-weight:bold;color:inherit}
        \\@media(max-width:100px){a:any-link{white-space:inherit}}</style>
        \\<body><a href=/more>Public resources</a><a>Stub</a></body>
    , false);
    const narrow = try Layout.make(a, &doc, 96, TestPage.measure);
    const first = TestPage.findText(&narrow, "Public").?;
    const second = TestPage.findText(&narrow, "resources").?;
    try std.testing.expectEqual(@as(f32, 96), narrow.width);
    try std.testing.expect(second.rect.y > first.rect.y);
    try std.testing.expect(first.content.text.font.bold);
    try std.testing.expectEqual(@as(u32, 0xff112244), first.content.text.font.color);
    try std.testing.expect(!TestPage.findText(&narrow, "Stub").?.content.text.font.bold);
    const wide = try Layout.make(a, &doc, 240, TestPage.measure);
    try std.testing.expect(!TestPage.findText(&wide, "Public").?.content.text.font.wrap_text);
}

test "centered table spans share column edges and preserve intrinsic marker widths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><center><table width="80%" bgcolor="#eee" cellpadding="0" cellspacing="0">
        \\<tr><td bgcolor="#f60"><table width="100%" cellpadding="0" cellspacing="0">
        \\<tr><td align="right">1.</td><td style="width:14px"></td><td>First</td></tr>
        \\<tr><td colspan="2"></td><td><a id=more href="/more">Details</a></td></tr>
        \\<tr><td align="right">20.</td><td></td><td>Another very long title with enough text to wrap on small screens</td></tr>
        \\<tr><td colspan="3">Full</td></tr></table></td></tr></table></center></body>
    , false);
    for ([_]f32{ 360, 1000 }) |width| {
        const page = try Layout.make(a, &doc, width, TestPage.measure);
        const outer = page.commands.items[0];
        const inner = page.commands.items[1];
        try std.testing.expectEqual(@as(u32, 0xffeeeeee), outer.content.box.background);
        try std.testing.expectEqual(@as(u32, 0xffff6600), inner.content.box.background);
        try std.testing.expectEqual(width * 0.1, inner.rect.x);
        try std.testing.expectEqual(width * 0.8, inner.rect.width);
        const first = TestPage.findText(&page, "First").?.rect;
        const details = TestPage.findText(&page, "Details").?.rect;
        const marker = TestPage.findText(&page, "1.").?.rect;
        try std.testing.expectEqual(first.x, details.x);
        try std.testing.expectEqual(first.x, TestPage.findText(&page, "Another").?.rect.x);
        try std.testing.expectEqual(marker.x + marker.width + 14, first.x);
        try std.testing.expect(first.x < outer.rect.x + 50);
        try std.testing.expect(details.y >= first.y + first.height);
        try std.testing.expectEqual(doc.find("more").?, page.hit(details.x + 1, details.y + 1).?);
        try std.testing.expectEqual(inner.rect.x, TestPage.findText(&page, "Full").?.rect.x);
    }
}

test "cell spacing and vertical alignment move contents while backgrounds cover the row" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><table cellspacing=3 cellpadding=2>
        \\<tr height="60"><td valign=top>Top</td><td bgcolor=blue><a id=m href="/m">Middle</a></td>
        \\<td valign=top style="vertical-align:bottom">Bottom</td></tr></table></body>
    , false);
    const page = try Layout.make(a, &doc, 480, TestPage.measure);
    const top = TestPage.findText(&page, "Top").?.rect;
    const middle = TestPage.findText(&page, "Middle").?.rect;
    const bottom = TestPage.findText(&page, "Bottom").?.rect;
    try std.testing.expectEqual(@as(f32, 5), top.x);
    try std.testing.expectEqual(@as(f32, 5), top.y);
    try std.testing.expectEqual(@as(f32, 33), middle.y + middle.height / 2);
    try std.testing.expectEqual(@as(f32, 61), bottom.y + bottom.height);
    try std.testing.expectEqual(doc.find("m").?, page.hit(middle.x + 2, middle.y + 2).?);
    try std.testing.expectEqual(@as(f32, 60), page.commands.items[1].rect.height);
}

test "equal grid tracks use row lines, gaps and the nearest container's inline size" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><style>
        \\section { container-type:inline-size;display:grid;grid-template-columns:repeat(4,minmax(0, 1fr));column-gap:10px }
        \\nav,article { grid-column:1/-1;grid-row-start:1 }
        \\@container not (min-width:400px) {
        \\ nav ~ article { --space:max(1rem, 2 * 12px);margin-block-start:calc(var(--space) + 6px) }
        \\}
        \\@media(min-width:700px){ @container (min-width:400px) {
        \\ article { grid-column:span 2/span 2; grid-column-start:2 }
        \\ nav { grid-column:1/span 1 }
        \\}}
        \\</style>
        \\<section style="width:430px"><nav>A</nav><article>B</article><div style="grid-column:1/-1">C</div></section>
        \\<section style="width:300px"><nav>D</nav> <article>E</article></section></body>
    , false);
    const page = try Layout.make(a, &doc, 800, TestPage.measure);
    const left = TestPage.findText(&page, "A").?.rect;
    const center = TestPage.findText(&page, "B").?.rect;
    try std.testing.expectEqual(@as(f32, 110), center.x);
    try std.testing.expectEqual(left.y, center.y);
    try std.testing.expect(TestPage.findText(&page, "C").?.rect.y >= left.y + left.height);
    const top = TestPage.findText(&page, "D").?.rect;
    const body = TestPage.findText(&page, "E").?.rect;
    try std.testing.expectEqual(top.x, body.x);
    try std.testing.expectEqual(top.y + 30, body.y);
}

test "wrapped flex navigation measures the entire row and distributes auto margins before justification" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><div style="display:flex;justify-content:center">
        \\<div><nav style="display:flex;gap:10px;overflow:hidden"><div>One</div><div>Two</div></nav></div>
        \\<div style="margin-inline-start:auto">End</div></div></body>
    , false);
    const page = try Layout.make(a, &doc, 320, TestPage.measure);
    try std.testing.expectEqual(@as(f32, 0), TestPage.findText(&page, "One").?.rect.x);
    const two = TestPage.findText(&page, "Two").?.visibleRect();
    try std.testing.expectEqual(@as(f32, 34), two.x);
    try std.testing.expectEqual(@as(f32, 24), two.width);
    try std.testing.expectEqual(@as(f32, 296), TestPage.findText(&page, "End").?.rect.x);
}

test "inline SVG paths use the current color, auto aspect ratio and enclosing link" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><a id="brand" href="/" style="color:#123456">
        \\<svg viewBox="0 0 20 10" fill="none" width="90" style="height:15px;width:auto">
        \\<path fill="currentColor" d="M0 0L20 10L0 10Z"/><path fill="red" opacity="0" d="M0 0L1 1Z"/>
        \\<script>inert</script></svg></a></body>
    , false);
    const page = try Layout.make(a, &doc, 320, TestPage.measure);
    var paths: usize = 0;
    for (page.commands.items) |cmd| if (cmd.content == .path) {
        paths += 1;
        try std.testing.expectEqual(@as(u32, 0xff123456), cmd.content.path.fill);
        try std.testing.expectEqual(@as(f32, 30), cmd.rect.width);
        try std.testing.expectEqual(doc.find("brand"), page.hit(cmd.rect.x + 1, cmd.rect.y + 1));
    };
    try std.testing.expectEqual(@as(usize, 1), paths);
    try std.testing.expect(TestPage.findText(&page, "inert") == null);
}

test "clipped positioned labels and closed dialogs do not extend the viewport" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><dialog>Closed</dialog><dialog open>Open</dialog>
        \\<span style="position:absolute;top:0;left:500px;clip-path:inset(50%)">Clipped</span>
        \\<div style="position:fixed;opacity:0;pointer-events:none">Drawer</div></body>
    , false);
    const page = try Layout.make(a, &doc, 320, TestPage.measure);
    for ([_][]const u8{ "Closed", "Drawer", "Clipped" }) |label| try std.testing.expect(TestPage.findText(&page, label) == null);
    try std.testing.expect(TestPage.findText(&page, "Open") != null);
    try std.testing.expectEqual(@as(f32, 320), page.width);
}

test "inset clipping includes the background and hit region and restores the parent clip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><a id=link href="/" style="display:block;overflow:hidden;clip-path:inset(25% 10px);background:red;height:40px">Text</a>
        \\<div>Outside</div></body>
    , false);
    const page = try Layout.make(a, &doc, 200, TestPage.measure);
    try std.testing.expectEqual(Rect{ .x = 10, .y = 10, .width = 180, .height = 20 }, page.commands.items[0].visibleRect());
    try std.testing.expectEqual(doc.find("link"), page.hit(15, 15));
    try std.testing.expect(page.hit(15, 5) == null);
    try std.testing.expect(page.hit(2, 15) == null);
    const next = TestPage.findText(&page, "Outside").?;
    try std.testing.expectEqual(next.rect, next.visibleRect());
}
