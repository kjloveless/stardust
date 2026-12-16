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
                try self.finishImage(outer, target);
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
            try self.enterBlock(&frame, frames.items, node, patch, .{
                .available = available,
                .height = height,
                .margin = margin,
                .padding = padding,
                .border = border,
                .border_color = border_color,
                .background = background,
            });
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

    fn beginCell(self: *Flow, row: *Row, grid: Table, span: usize) void {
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
        padding: css.Sides,
        border: f32,
        border_color: u32,
        background: u32,
    };

    fn enterBlock(self: *Flow, frame: *Frame, frames: []Frame, node: *const html.Node, patch: css.Style, box: Box) !void {
        const font = frame.font;
        const target = frame.target;
        const inset: css.Sides = .{
            .top = box.padding.top + box.border,
            .right = box.padding.right + box.border,
            .bottom = box.padding.bottom + box.border,
            .left = box.padding.left + box.border,
        };
        // A cell's specified height constrains its row. Leave the cell's
        // content in normal flow so wrapped lines can raise that minimum.
        if (frame.cell_row != null and box.height != null) {
            const row = &frames[frame.cell_row.?].row_state.?;
            const extra = if (patch.border_box orelse false) 0 else inset.top + inset.bottom;
            row.bottom = @max(row.bottom, row.top + box.height.? + extra);
        }
        const room = @max(1, self.right - self.left - box.margin.left - box.margin.right);
        var outer_width = room;
        var offset = box.margin.left;
        // Flex, table cells and inline boxes have already been sized by
        // their own formatting contexts.
        if (!frame.flex_item and frame.cell_row == null and frame.inline_box == null) {
            const extra = if (patch.border_box orelse false) 0 else inset.left + inset.right;
            const wanted = if (patch.width) |w| w.resolve(font.size, box.available) + extra else room;
            const minimum = if (patch.min_width) |w| w.resolve(font.size, box.available) + extra else 0;
            outer_width = @max(1, @min(room, @max(minimum, @min(wanted, maxWidth(patch, font, box.available) + extra))));
            offset = marginOffset(patch, box.margin, box.available, outer_width);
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
        const box_index = if (box.background != 0 or box.border != 0) self.result.commands.items.len else null;
        if (box_index != null) {
            try self.append(.{
                .rect = .{ .x = outer_left, .y = self.y, .width = outer_right - outer_left, .height = 0 },
                .content = .{ .box = .{ .background = box.background, .border = box.border_color, .thickness = box.border, .radius = if (patch.radius) |r| r.resolve(font.size, outer_width) else 0 } },
            });
        }
        if (box.height) |h| try self.backgroundImage(patch, font, outer_left, outer_width, h, box.border);
        const link = (node.tag == .a and node.getAttribute("href") != null) or
            (patch.background_image != null and patch.background_image.?.url.len != 0 and target != null and self.document.get(target.?).tag == .a);
        const hit_index = if (link) self.result.hits.items.len else null;
        if (link) try self.result.hits.append(self.allocator, .{ .clip = self.clip, .node = target.?, .rect = .{ .x = outer_left, .y = self.y, .width = outer_width, .height = 0 } });
        const containing = if (patch.position == .relative or patch.position == .absolute) try self.allocator.create(Rect) else null;
        if (containing) |bounds| {
            frame.containing = bounds;
            try self.containing_boxes.append(self.allocator, bounds);
        }
        frame.block = .{
            .content_height = if (box.height) |h| @max(0, h - (if (patch.border_box orelse false) inset.top + inset.bottom else 0)) else null,
            .containing = containing,
            .border = box.border,
            .hit_index = hit_index,
            .previous_clip = previous_clip,
            .shape = shape,
            .previous_alignment = self.alignment,
            .previous_left = self.left,
            .previous_right = self.right,
            .left = outer_left,
            .right = outer_right,
            .top = self.y,
            .margin_bottom = box.margin.bottom,
            .inset = inset,
            .box_index = box_index,
        };
        const clip_x = (patch.overflow_x orelse css.Overflow.visible).clips();
        const clip_y = (patch.overflow_y orelse css.Overflow.visible).clips();
        if (clip_x or clip_y) {
            const clip = try self.allocator.create(Clip);
            clip.* = .{ .parent = self.clip };
            if (clip_x) {
                clip.left = outer_left + box.border;
                clip.right = outer_right - box.border;
            }
            if (clip_y) clip.top = self.y + box.border;
            try self.clips.append(self.allocator, clip);
            self.clip = clip;
        }
        self.startLine();
        if (frame.cell_row != null) {
            const row = &frames[frame.cell_row.?].row_state.?;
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
            const lines = ButtonLines{ .remaining = label };
            const count = lines.count(self.measure, font, buttonLabelWidth(style, font, box_width));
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
    fn itemStyle(self: *Flow, id: NodeId, parent: *const Frame, grid: bool) !?css.Style {
        const node = self.document.get(id);
        if (skipNode(node)) return null;
        if (node.tag == .text and std.mem.trim(u8, node.text, " \t\r\n\x0c").len == 0) return null;
        const style = if (!grid and node.tag == .text) css.Style{} else self.document.cascade(id, self.viewport);
        if (style.suppressed() or (node.control != null and node.control.?.kind == .hidden)) return null;
        if (try self.deferAbsolute(id, style, parent)) return null;
        return style;
    }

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
            const patch = try self.itemStyle(id, parent, true) orelse continue;
            const item = self.document.get(id);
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
            const patch = try self.itemStyle(id, parent, false) orelse continue;
            const item = self.document.get(id);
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
                const outer_width = item.outerWidth();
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
        try self.finishImage(rect, target);
    }

    fn finishImage(self: *Flow, rect: Rect, target: ?NodeId) !void {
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

    pub fn count(self: ButtonLines, measure: Measure, font: Font, available: f32) f32 {
        var lines = self;
        var total: f32 = 0;
        while (lines.next(measure, font, available) != null) total += 1;
        return total;
    }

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

test {
    _ = @import("layout_tests.zig");
}
