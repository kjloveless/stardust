//! Replaced elements occupy a single slot in the line. SVG descendants
//! draw inside that slot and never become separate HTML interaction targets.
const std = @import("std");
const css = @import("../css/style.zig");
const html = @import("../html/document.zig");
const Flow = @import("flow.zig");
const sizing = @import("sizing.zig");
const typography = @import("text.zig");
const Font = typography.Font;
const NodeId = html.NodeId;
const Rect = Flow.Rect;
const Box = @import("box.zig");
const forms = @import("../html/forms.zig");
const svg = @import("../images/svg.zig");

pub fn inlineSvg(flow: *Flow, id: NodeId, font: Font, target: ?NodeId) !void {
    const icon = sizing.svgGraphic(flow, id, font, flow.available(), flow.viewport) orelse return;
    if (flow.x > flow.left and flow.x + icon.width > flow.right and font.wrap_text) flow.breakLine();
    const rect = Rect{ .x = flow.x, .y = flow.y, .width = icon.width, .height = icon.height };
    const before = flow.commands.items.len;
    try drawGraphic(flow, icon, rect);
    if (flow.commands.items.len != before) try finishImage(flow, rect, target);
}

fn drawGraphic(flow: *Flow, icon: sizing.Graphic, box: Rect) !void {
    const w = @min(icon.width, box.width);
    const h = @min(icon.height, box.height);
    if (w <= 0 or h <= 0) return;
    const rect = Rect{ .x = box.x + (box.width - w) / 2, .y = box.y + (box.height - h) / 2, .width = w, .height = h };
    var child = flow.document.get(icon.id).first;
    while (child) |id| : (child = flow.document.get(id).next) {
        const node = flow.document.get(id);
        if (!std.mem.eql(u8, node.name, "path")) continue;
        const style = flow.document.cascade(id, flow.viewport);
        if (style.suppressed() or style.visible == false) continue;
        if (style.opacity == 0 or (style.opacity == null and std.mem.eql(u8, node.getAttribute("opacity") orelse "", "0"))) continue;
        const fill = sizing.svgFill(node, style, icon.color, icon.fill);
        if (fill >> 24 == 0) continue;
        const segments = svg.parse(flow.allocator, node.getAttribute("d") orelse continue, icon.view, w, h) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        try flow.append(.{ .rect = rect, .content = .{ .path = .{ .segments = segments, .fill = fill } } });
    }
}

pub fn layoutControl(flow: *Flow, id: NodeId, style: css.Style, font: Font, in_row: bool, explicit_height: ?f32) !void {
    const node = flow.document.get(id);
    const kind = node.control.?.kind;
    const available = flow.available();
    const control = try sizing.measureControl(flow, id, style, font, available, in_row);
    if (control.width == 0) return;

    const margins = if (in_row) css.Sides.zero else style.margins(font.size, available, 0);
    const room = @max(1, available - margins.left - margins.right);
    const box_width = if (in_row) available else @min(room, control.width, sizing.maxWidth(style, font, available));
    const label = if (node.tag == .button and font.wrap_text and control.icon == null)
        try typography.ButtonLabel.wrap(flow.allocator, flow.measure, control.label, font, sizing.buttonLabelWidth(style, font, box_width))
    else
        null;
    if (label == null) control.deinit(flow.allocator);
    const height = explicit_height orelse if (control.icon) |icon| icon.height + 8 else switch (kind) {
        .checkbox, .radio => @max(16, font.size),
        .multiline => @max(68, font.size * 4),
        else => @max(27, font.size * 1.4 + 7, if (label) |text| text.count() * font.size * 1.35 + 7 else 0),
    };
    if (style.display == .block) flow.breakLine();
    flow.prepareInline(font, margins.left + box_width + margins.right);
    const rect: Rect = .{ .x = flow.x + margins.left, .y = flow.y + margins.top, .width = box_width, .height = height };
    const enabled = !forms.disabled(flow.document, id) and kind != .unsupported;
    const field: Flow.Field = .{ .id = id, .font = font, .enabled = enabled, .label = label };
    try flow.append(.{ .rect = rect, .content = .{ .field = field } });
    if (control.icon) |graphic_item| try drawGraphic(flow, graphic_item, rect);
    if (enabled) try flow.addHit(id, rect);
    try flow.recordAnchor(id, rect.y);
    flow.x = rect.x + rect.width + margins.right;
    flow.line_height = @max(flow.line_height, height + margins.top + margins.bottom);
    if (style.display == .block) flow.breakLine();
}

pub fn layoutImage(flow: *Flow, node: *const html.Node, style: css.Style, font: Font, target: ?NodeId, box: Box) !void {
    const available = box.available;
    const requested = if (node.image) |item|
        sizing.imageWidth(item, style, font, available, box.height)
    else if (node.vector) |vector|
        return layoutVector(flow, vector, style, font, target, box)
    else if (node.image_pending and style.width != null and box.height != null)
        style.width.?.resolve(font.size, available)
    else {
        if (node.alt.len != 0) try flow.words(node.alt, font, target);
        return;
    };

    // Pending images use the declared aspect ratio until pixels arrive.
    const image_width = @min(available, requested, sizing.maxWidth(style, font, available));
    if (box.kind != .inline_content) flow.x += sizing.marginOffset(style, box.margin, available, image_width);
    if (requested <= 0) return;
    const image_height = if (node.image) |item| image_width * item.height / item.width else box.height.? * image_width / requested;
    if (image_width <= 0 or image_height <= 0) return;
    if (flow.x > flow.left and flow.x + image_width > flow.right) flow.breakLine();
    const rect: Rect = .{ .x = flow.x, .y = flow.y, .width = image_width, .height = image_height };
    if (node.image) |item| try flow.append(.{ .rect = rect, .content = .{ .image = item.handle } });
    try finishImage(flow, rect, target);
}

fn layoutVector(flow: *Flow, vector: *const svg.Image, style: css.Style, font: Font, target: ?NodeId, box: Box) !void {
    const available = box.available;
    const border = box.border;
    const natural_width = if (box.height) |h| h * vector.width / vector.height else vector.width;
    const requested = if (style.width) |w| w.resolve(font.size, available) else natural_width;
    const w = @max(0, @min(available - 2 * border, requested, sizing.maxWidth(style, font, available)));
    const h = box.height orelse (w * vector.height / vector.width);
    if (flow.x > flow.left and flow.x + w + 2 * border > flow.right) flow.breakLine();
    const outer = Rect{ .x = flow.x, .y = flow.y, .width = w + 2 * border, .height = h + 2 * border };
    _ = try box.paint(flow, outer, 0);
    try flow.drawVector(vector, .{ .x = flow.x + border, .y = flow.y + border, .width = w, .height = h });
    return finishImage(flow, outer, target);
}

fn finishImage(flow: *Flow, rect: Rect, target: ?NodeId) !void {
    try flow.addHit(target, rect);
    flow.x += rect.width;
    flow.line_height = @max(flow.line_height, rect.height);
    flow.pending_space = false;
}
