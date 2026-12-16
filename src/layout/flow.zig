//! Shared cursor and drawing state for a single layout pass. Each mark
//! records where a run of content starts so a later alignment moves its
//! drawing commands, hit targets, clipping and anchors together.
const std = @import("std");
const html = @import("../html/document.zig");
const css = @import("../css/style.zig");
const svg = @import("../images/svg.zig");
const typography = @import("text.zig");
const Font = typography.Font;
const Measure = typography.Measure;
const Run = typography.Run;
const Allocator = std.mem.Allocator;
const NodeId = html.NodeId;
const Flow = @This();

pub const max_commands = 100_000;

pub const Rect = extern struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,

    fn move(self: *Rect, dx: f32, dy: f32) void {
        self.x += dx;
        self.y += dy;
    }

    pub fn contains(self: Rect, x: f32, y: f32) bool {
        return x >= self.x and y >= self.y and x < self.x + self.width and y < self.y + self.height;
    }
};

// Resolve overflow and shape clips in creation order after
// block heights and inline alignment are known, including positioned children.
pub const Clip = struct {
    parent: ?*Clip,
    left: f32 = -std.math.inf(f32),
    top: f32 = -std.math.inf(f32),
    right: f32 = std.math.inf(f32),
    bottom: f32 = std.math.inf(f32),

    fn intersect(self: *const Clip, rect: Rect) Rect {
        const x = @max(self.left, rect.x);
        const y = @max(self.top, rect.y);
        const width = @min(self.right, rect.x + rect.width) - x;
        const height = @min(self.bottom, rect.y + rect.height) - y;
        return .{ .x = x, .y = y, .width = @max(0, width), .height = @max(0, height) };
    }
};

pub const Field = struct {
    id: NodeId,
    font: Font,
    enabled: bool,
    label: ?*const typography.ButtonLabel,
};

pub const Command = struct {
    rect: Rect,
    clip: ?*const Clip = null,

    content: union(enum) {
        box: struct { background: u32, border: u32, thickness: f32, radius: f32 = 0 },
        text: struct { value: []const u8, font: Font },
        image: *anyopaque,
        path: svg.Path,
        field: Field,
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

pub const Anchors = std.array_hash_map.Auto(NodeId, f32);
pub const Mark = struct {
    anchors: usize = 0,
    boxes: usize = 0,
    clips: usize = 0,
    commands: usize = 0,
    hits: usize = 0,
};

pub const Inherited = struct {
    font: Font = .{},
    target: ?NodeId = null,
    containing: ?*const Rect = null,
};

const Positioned = struct { id: NodeId, clip: ?*Clip, parent: Inherited };

const VectorKey = struct { image: *const svg.Image, width: u32, height: u32 };

vectors: std.AutoHashMapUnmanaged(VectorKey, []const svg.Path) = .empty,
allocator: Allocator,
document: *const html.Document,
measure: Measure,
viewport: f32,
canvas_node: ?NodeId,
clip: ?*Clip = null,
clips: std.ArrayList(*Clip) = .empty,
containing_boxes: std.ArrayList(*Rect) = .empty,
positioned: std.ArrayList(Positioned) = .empty,
alignment: css.TextAlign = .left,
start: Mark = .{},
commands: std.ArrayList(Command) = .empty,
hits: std.ArrayList(Hit) = .empty,
fields: std.ArrayList(Hit) = .empty,
backgrounds: std.ArrayList(*css.BackgroundImage) = .empty,
anchors: Anchors = .empty,
height: f32 = 0,
width: f32 = 0,
canvas: u32 = 0,
left: f32,
right: f32,
x: f32,
y: f32,
line_height: f32 = 0,
pending_space: bool = false,

pub fn styleFor(self: *const Flow, id: NodeId) css.Style {
    return switch (self.document.get(id).tag) {
        .text, .root => .{},
        else => self.document.cascade(id, self.viewport),
    };
}

pub fn append(self: *Flow, command: Command) !void {
    if (self.commands.items.len == max_commands) return error.LayoutTooLarge;
    var clipped = command;
    clipped.clip = self.clip;
    try self.commands.append(self.allocator, clipped);
}

pub fn finish(self: *Flow) !void {
    for (self.clips.items) |clip| {
        if (clip.parent) |parent| {
            clip.left = @max(clip.left, parent.left);
            clip.top = @max(clip.top, parent.top);
            clip.right = @min(clip.right, parent.right);
            clip.bottom = @min(clip.bottom, parent.bottom);
        }
    }
    self.width = self.viewport;
    var used: usize = 0;
    for (self.commands.items) |command| {
        const rect = command.visibleRect();
        if (command.clip != null and (rect.width <= 0 or rect.height <= 0)) continue;
        self.width = @max(self.width, rect.x + rect.width);
        self.height = @max(self.height, rect.y + rect.height);
        self.commands.items[used] = command;
        used += 1;
    }
    self.commands.items.len = used;
    used = 0;
    for (self.hits.items) |hit| {
        const rect = if (hit.clip) |clip| clip.intersect(hit.rect) else hit.rect;
        if (rect.width <= 0 or rect.height <= 0) continue;
        const visible = Hit{ .rect = rect, .node = hit.node };
        self.hits.items[used] = visible;
        used += 1;
        if (self.document.get(hit.node).control != null) try self.fields.append(self.allocator, visible);
    }
    self.hits.items.len = used;

    // Paint order must not change Tab order.
    if (self.positioned.items.len > 0) std.mem.sort(Hit, self.fields.items, {}, struct {
        fn before(_: void, a: Hit, b: Hit) bool {
            return a.node < b.node;
        }
    }.before);
}

pub fn recordAnchor(self: *Flow, id: NodeId, y: f32) !void {
    if (self.document.get(id).id.len != 0) try self.anchors.put(self.allocator, id, y);
}

pub fn mark(self: *const Flow) Mark {
    return .{
        .anchors = self.anchors.count(),
        .boxes = self.containing_boxes.items.len,
        .clips = self.clips.items.len,
        .commands = self.commands.items.len,
        .hits = self.hits.items.len,
    };
}

pub fn translate(self: *Flow, start: Mark, end: Mark, dx: f32, dy: f32) void {
    for (self.clips.items[start.clips..end.clips]) |clip| {
        clip.left += dx;
        clip.right += dx;
        clip.top += dy;
        clip.bottom += dy;
    }
    for (self.containing_boxes.items[start.boxes..end.boxes]) |box| box.move(dx, dy);
    for (self.commands.items[start.commands..end.commands]) |*command| command.rect.move(dx, dy);
    for (self.hits.items[start.hits..end.hits]) |*hit| hit.rect.move(dx, dy);
    if (dy != 0) {
        for (self.anchors.values()[start.anchors..end.anchors]) |*y| y.* += dy;
    }
}

pub fn breakLine(self: *Flow) void {
    if (self.line_height > 0 and self.alignment != .left and self.x < self.right) {
        const offset = (self.right - self.x) / (if (self.alignment == .center) @as(f32, 2) else 1);
        self.translate(self.start, self.mark(), offset, 0);
    }
    self.setFlowBounds(self.left, self.right, self.y + self.line_height);
}

pub fn setFlowBounds(self: *Flow, left: f32, right: f32, top: f32) void {
    self.start = self.mark();
    self.left = left;
    self.right = right;
    self.x = left;
    self.y = top;
    self.line_height = 0;
    self.pending_space = false;
}

pub fn pushClip(self: *Flow) !*Clip {
    const clip = try self.allocator.create(Clip);
    clip.* = .{ .parent = self.clip };
    try self.clips.append(self.allocator, clip);
    self.clip = clip;
    return clip;
}

pub fn advanceInline(self: *Flow, amount: f32) void {
    if (amount > 0) self.x = @min(self.right, self.x + amount);
}

fn whitespace(self: *Flow, token: []const u8, font: Font) void {
    if (!font.preformatted) {
        self.pending_space = true;
        return;
    }
    self.line_height = @max(self.line_height, font.lineHeight());
    switch (token[0]) {
        '\n', '\r' => self.breakLine(),
        '\t' => {
            const tab = @max(1, self.measure(" ", font) * 8);
            self.x += tab - @mod(self.x - self.left, tab);
        },
        else => self.x += self.measure(" ", font) * @as(f32, @floatFromInt(token.len)),
    }
}

pub fn words(self: *Flow, text: []const u8, font: Font, target: ?NodeId) !void {
    var rest = text;
    while (typography.nextToken(&rest)) |token| {
        if (std.ascii.isWhitespace(token[0])) {
            self.whitespace(token, font);
            continue;
        }
        var word = token;
        while (word.len > 0) {
            var run = Run.init(self.measure, word, font);
            if (word.len == token.len) {
                // A word spanning multiple runs starts on a fresh line.
                self.prepareInline(font, if (run.text.len == word.len) run.width else std.math.inf(f32));
            } else if (font.wrap_text) self.breakLine();

            const room = self.right - self.x;
            if (font.wrap_text) {
                run = run.fit(self.measure, font, room, .wrap);
            } else if (font.clip_text and run.width > room) {
                return self.clipWord(run, font, target, room);
            }
            try self.drawRun(run, font, target);
            word = word[run.text.len..];
        }
    }
}

fn clipWord(self: *Flow, run: Run, font: Font, target: ?NodeId, room: f32) !void {
    if (room <= 0) return;
    const ellipsis = if (font.ellipsis) Run.init(self.measure, "…", font) else Run{};
    const show = ellipsis.width > 0 and ellipsis.width <= room;
    const label = run.fit(self.measure, font, if (show) room - ellipsis.width else room, .clip);
    if (label.text.len > 0) try self.drawRun(label, font, target);
    if (show) try self.drawRun(ellipsis, font, target);
    self.x = self.right;
}

fn drawRun(self: *Flow, run: Run, font: Font, target: ?NodeId) !void {
    const height = font.lineHeight();
    const rect: Rect = .{ .x = self.x, .y = self.y, .width = @max(1, run.width), .height = height };
    try self.append(.{ .rect = rect, .content = .{ .text = .{ .value = run.text, .font = font } } });
    try self.addHit(target, rect);
    self.x += run.width;
    self.line_height = @max(self.line_height, height);
}

pub fn prepareInline(self: *Flow, font: Font, width: f32) void {
    const space = if (self.pending_space and self.x > self.left) self.measure(" ", font) else 0;
    self.pending_space = false;
    if (font.wrap_text and self.x > self.left and self.x + space + width > self.right) {
        self.breakLine();
    } else self.x += space;
}

// Keep absolute children out of the row plan. Their offsets depend on
// the containing box's final size, which is known after normal flow.
pub fn deferAbsolute(self: *Flow, id: NodeId, style: css.Style, parent: Inherited) !bool {
    if (style.position != .absolute or style.top == null or
        (style.left == null and style.right == null)) return false;
    try self.positioned.append(self.allocator, .{ .id = id, .clip = self.clip, .parent = parent });
    return true;
}

pub fn available(self: *const Flow) f32 {
    return self.right - self.left;
}

pub fn drawVector(self: *Flow, image_data: *const svg.Image, rect: Rect) !void {
    if (rect.width <= 0 or rect.height <= 0) return;
    const key: VectorKey = .{ .image = image_data, .width = @bitCast(rect.width), .height = @bitCast(rect.height) };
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

pub fn addHit(self: *Flow, target: ?NodeId, rect: Rect) !void {
    if (target) |id| try self.hits.append(self.allocator, .{ .clip = self.clip, .rect = rect, .node = id });
}
