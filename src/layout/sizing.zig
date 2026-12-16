//! Intrinsic measurements read the document and font metrics without
//! moving the layout cursor or emitting drawing commands.
const std = @import("std");
const html = @import("../html/document.zig");
const css = @import("../css/style.zig");
const forms = @import("../html/forms.zig");
const svg = @import("../images/svg.zig");
const Allocator = std.mem.Allocator;
const NodeId = html.NodeId;

const typography = @import("text.zig");
const Font = typography.Font;
const styledFont = typography.styledFont;
const Flow = @import("flow.zig");
const max_depth = 32;

pub fn skipNode(node: *const html.Node) bool {
    return node.tag.invisible() and !std.mem.eql(u8, node.name, "svg");
}

pub fn itemStyle(flow: *const Flow, id: NodeId, grid: bool) ?css.Style {
    const node = flow.document.get(id);
    if (skipNode(node)) return null;
    if (node.tag == .text and std.mem.trim(u8, node.text, " \t\r\n\x0c").len == 0) return null;
    const style = if (grid) flow.document.cascade(id, flow.viewport) else flow.styleFor(id);
    if (style.suppressed() or (node.control != null and node.control.?.kind == .hidden)) return null;
    return style;
}

pub const Graphic = struct {
    id: NodeId,
    view: svg.ViewBox,
    width: f32,
    height: f32,
    fill: u32,
    color: u32,
};

pub fn svgGraphic(flow: *const Flow, id: NodeId, font: Font, width_px: f32, height_px: f32) ?Graphic {
    const node = flow.document.get(id);
    const style = flow.document.cascade(id, flow.viewport);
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
fn buttonGraphic(flow: *const Flow, id: NodeId, font: Font, available: f32) ?Graphic {
    var parent = id;
    while (true) {
        const wrapper = flow.document.get(parent);
        if (wrapper.replacement != null) return null;
        var child = wrapper.first;
        var content: ?NodeId = null;
        while (child) |index| : (child = flow.document.get(index).next) {
            const node = flow.document.get(index);
            if (node.tag == .text and std.mem.trim(u8, node.text, " \t\r\n\x0c").len == 0) continue;
            if (node.hidden or skipNode(node)) continue;
            if (node.tag == .text) return null;
            const style = flow.document.cascade(index, flow.viewport);
            if (style.suppressed() or style.visible == false) continue;
            if (content != null) return null;
            content = index;
        }
        parent = content orelse return null;
        if (std.mem.eql(u8, flow.document.get(parent).name, "svg")) return svgGraphic(flow, parent, font, available, available);
    }
}

// Reuse the button contents for preferred width, wrapping and drawing.
// A row can supply the final width without measuring the label first.
pub const Control = struct {
    width: f32,
    icon: ?Graphic = null,
    label: []const u8 = "",

    pub fn deinit(self: Control, allocator: Allocator) void {
        allocator.free(self.label);
    }
};

pub fn measureControl(flow: *const Flow, id: NodeId, style: css.Style, font: Font, available: f32, in_row: bool) !Control {
    const node = flow.document.get(id);
    const kind = node.control.?.kind;
    const width: ?f32 = if (in_row) available else if (style.width) |w| @max(1, w.resolve(font.size, available)) else null;
    if (node.tag == .button) {
        if (buttonGraphic(flow, id, font, available)) |icon| return .{
            .icon = icon,
            .width = width orelse (icon.width + horizontalInsets(style, font, available, 8)),
        };
    }
    const preferred: f32 = switch (kind) {
        .hidden => return .{ .width = 0 },
        .checkbox, .radio => @max(16, font.size),
        .multiline => 320,
        .select => 166,
        .text, .password => 220,
        .unsupported => 136,
        .button, .submit, .reset => {
            if (width != null and (node.tag != .button or !font.wrap_text)) return .{ .width = width.? };
            const label = try forms.buttonText(flow.document, flow.allocator, id, flow.viewport);
            const used = width orelse if (label.len > typography.max_run_bytes)
                available
            else
                flow.measure(label, font) + horizontalInsets(style, font, available, 12);
            return .{ .label = label, .width = used };
        },
    };
    return .{ .width = width orelse preferred };
}

pub const IntrinsicSize = struct {
    preferred: f32 = 0,
    minimum: f32 = 0,
    fallback: f32 = 0,
};

pub fn intrinsicSize(flow: *const Flow, root: NodeId, root_style: css.Style, inherited: Font, available: f32) IntrinsicSize {
    return intrinsicItem(flow, root, root_style, inherited, available, 0);
}

// Adjacent items in a nested row contribute their combined widths.
// Fall back to the iterative block measurement for very deep nesting.
fn intrinsicItem(flow: *const Flow, id: NodeId, style: css.Style, inherited: Font, available: f32, depth: usize) IntrinsicSize {
    const node = flow.document.get(id);
    if (depth >= max_depth or (style.display != .flex and style.display != .inline_flex) or
        style.direction == .column or node.control != null or node.replacement != null or node.first == null)
        return measureContent(flow, id, style, inherited, available, depth);

    const font = styledFont(node, style, inherited);
    const gap = if (style.column_gap) |v| v.resolve(font.size, available) else 0;
    const inset = horizontalInsets(style, font, available, 0);
    var result: IntrinsicSize = .{};
    var child = node.first;
    var first = true;
    while (child) |key| : (child = flow.document.get(key).next) {
        const part = flow.document.get(key);
        const child_style = itemStyle(flow, key, false) orelse continue;
        if (child_style.position == .absolute or child_style.position == .fixed) continue;
        const size = intrinsicItem(flow, key, child_style, font, available, depth + 1);
        const child_font = styledFont(part, child_style, font);
        const margins = child_style.margins(child_font.size, available, 0);
        const extra = margins.left + margins.right;
        const separation = if (first) 0 else gap;
        first = false;
        const preferred = if (child_style.width) |w| @max(size.fallback, w.resolve(child_font.size, available)) else size.preferred;
        const limit = maxWidth(child_style, child_font, available);
        const basis = @min(limit, preferred);
        const minimum = flexMinimum(child_style, child_font, available, basis, size.minimum);
        result.preferred += basis + extra + separation;
        const required = if (child_style.shrink == 0) basis else minimum;
        if (style.wrap orelse false) {
            result.minimum = @max(result.minimum, required + extra);
        } else result.minimum += required + extra + separation;
        result.fallback = @max(result.fallback, size.fallback);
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

fn measureContent(flow: *const Flow, root: NodeId, root_style: css.Style, inherited: Font, available: f32, depth: usize) IntrinsicSize {
    const Entry = struct { id: NodeId, inherited: Font, outer: f32 = 0 };
    // One current node plus pending siblings on the path to it.
    var buffer: [max_depth + 1]Entry = undefined;
    var pending: std.ArrayList(Entry) = .initBuffer(&buffer);
    pending.appendAssumeCapacity(.{ .id = root, .inherited = inherited });
    var result: IntrinsicSize = .{};
    var line: f32 = 0;
    var pending_space = false;
    while (pending.pop()) |entry| {
        if (line >= available or result.preferred >= available) break;
        const node = flow.document.get(entry.id);
        if (entry.id != root and node.next != null)
            pending.appendAssumeCapacity(.{ .id = node.next.?, .inherited = entry.inherited, .outer = entry.outer });
        const style = if (entry.id == root) root_style else flow.styleFor(entry.id);
        const font = styledFont(node, style, entry.inherited);

        if (std.mem.eql(u8, node.name, "svg")) {
            if (svgGraphic(flow, entry.id, font, available, flow.viewport)) |icon| {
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
        if (entry.id != root and depth < max_depth and (style.display == .flex or style.display == .inline_flex) and
            style.direction != .column and style.width == null and node.control == null)
        {
            const size = intrinsicItem(flow, entry.id, style, entry.inherited, available, depth + 1);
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
        if (node.control != null) {
            const control = measureControl(flow, entry.id, style, font, available, false) catch Control{ .width = 90 };
            defer control.deinit(flow.allocator);
            line += control.width;
            // A wrapping button can shrink to its longest word plus its padding.
            var minimum = control.width;
            if (node.tag == .button and font.wrap_text) {
                var words = std.mem.tokenizeAny(u8, control.label, " \t\r\n");
                var longest: f32 = 0;
                while (words.next()) |word| {
                    const width = if (word.len > typography.max_run_bytes) available else flow.measure(word, font);
                    longest = @max(longest, width);
                }
                if (longest > 0) minimum = @min(minimum, longest + available - buttonLabelWidth(style, font, available));
            }
            result.minimum = @max(result.minimum, @min(minimum, available));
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
        var rest = text;
        while (typography.nextToken(&rest)) |word| {
            if (std.ascii.isWhitespace(word[0])) {
                pending_space = true;
                continue;
            }
            const width_px = if (word.len <= typography.max_run_bytes) flow.measure(word, font) else available;
            if (pending_space and line > 0) line += flow.measure(" ", font);
            pending_space = false;
            line += width_px;
            const first = typography.sequenceLength(word[0]);
            const min_word = if (font.wrap_anywhere and font.wrap_text and first < word.len) flow.measure(word[0..first], font) else width_px;
            result.minimum = @max(result.minimum, min_word + outer);
            if (fallback) result.fallback = @max(result.fallback, width_px);
            if (line >= available) break;
        }
        if (node.replacement == null and node.first != null)
            pending.appendBounded(.{ .id = node.first.?, .inherited = font, .outer = outer }) catch break;
    }
    const font = styledFont(flow.document.get(root), root_style, inherited);
    // Native control measurements already include the border and padding.
    const insets = if (flow.document.get(root).control != null) 0 else @ceil(horizontalInsets(root_style, font, available, 0));
    result.preferred = @ceil(@max(result.preferred, line)) + insets;
    result.minimum = if (font.wrap_text) @ceil(result.minimum) + insets else result.preferred;
    if (result.fallback > 0) result.fallback = @ceil(result.fallback) + insets;
    return result;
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

pub fn auto(length: ?css.Length) bool {
    return if (length) |value| value.unit == .auto else false;
}

pub fn marginOffset(style: css.Style, margins: css.Sides, available: f32, width: f32) f32 {
    if (!auto(style.margin_left)) return margins.left;
    const free = @max(0, available - width - margins.right);
    return if (auto(style.margin_right)) free / 2 else free;
}
