//! Build an arena-owned document from UTF-8. The input can be released
//! after parsing. Script collection is opt-in and never executes code.
const std = @import("std");
const Allocator = std.mem.Allocator;
const eql = std.ascii.eqlIgnoreCase;
const html = @import("document.zig");
const sheets = @import("../css/sheet.zig");
const declarations = @import("../css/declarations.zig");
const tokens = @import("tokens.zig");
const trim = tokens.trim;
const decode = tokens.decode;
const htmlSpace = tokens.htmlSpace;
const Tag = html.Tag;
const NodeId = html.NodeId;
const Node = html.Node;
const Document = html.Document;

pub fn fromText(allocator: Allocator, text: []const u8) !Document {
    var doc: Document = .{ .allocator = allocator };
    const root = try doc.append(null, .{ .tag = .root });
    const pre = try doc.append(root, .{
        .tag = .pre,
        .name = "pre",
        .inline_style = try declarations.parse(allocator, "white-space: pre-wrap"),
    });
    _ = try doc.append(pre, .{ .tag = .text, .text = try allocator.dupe(u8, text) });
    return doc;
}

pub fn parse(allocator: Allocator, source: []const u8, allow_scripts: bool) !Document {
    if (!std.unicode.utf8ValidateSlice(source)) return error.InvalidUtf8;
    var builder = Builder{
        .doc = .{ .allocator = allocator },
        .reader = .{ .remaining = source },
        .allow_scripts = allow_scripts,
    };
    defer builder.open.deinit(allocator);
    defer builder.seen_attributes.deinit(allocator);
    _ = try builder.doc.append(null, .{ .tag = .root });
    while (builder.reader.next()) |token| switch (token) {
        .text => |text| _ = try builder.doc.append(builder.open.parent(), .{ .tag = .text, .text = try decode(allocator, text) }),
        .start => |tag| try builder.start(tag),
        .end => |name| {
            if (allow_scripts) builder.trackInert(name, null);
            builder.open.close(name);
        },
    };
    try builder.doc.orderLayers();
    return builder.doc;
}

const Builder = struct {
    const inert_containers = [_][]const u8{ "template", "svg", "math", "noembed", "noframes" };

    doc: Document,
    reader: tokens.Reader,
    open: OpenElements = .{},
    seen_attributes: OpenElements.Names = .empty,
    allow_scripts: bool,
    script_tokenization_supported: bool = true,
    inert_depths: [inert_containers.len]usize = @splat(0),

    // Track literal tag boundaries independently of implied HTML end tags.
    // A mismatched close must never make an inert script executable.
    fn trackInert(self: *Builder, name: []const u8, attributes: ?[]const u8) void {
        for (inert_containers, &self.inert_depths) |container, *depth| {
            if (!eql(name, container)) continue;
            if (attributes) |raw| {
                if ((eql(name, "svg") or eql(name, "math")) and std.mem.eql(u8, trim(raw), "/")) return;
                depth.* += 1;
            } else depth.* -|= 1;
            return;
        }
    }

    fn start(self: *Builder, token: tokens.StartTag) !void {
        const allocator = self.doc.allocator;
        const name = try std.ascii.allocLowerString(allocator, token.name);
        const tag = tagFor(name);
        if (self.allow_scripts) self.trackInert(name, token.attributes);
        if (tag == .pre or tag == .textarea) self.reader.skipInitialNewline();
        const open = &self.open;
        if (tag == .li) open.closeListItem();
        if (tag.block()) open.close("p");
        if (tag == .body) open.close("head");
        open.closeImpliedTableElements(tag);
        if (tag == .form and open.names.contains("form")) return;
        open.closeImpliedOptions(tag);

        const node = try self.parseElement(tag, name, token.attributes);
        const id = try self.doc.append(open.parent(), node);
        try self.indexElement(id, &node);
        switch (tag) {
            .textarea => node.control.?.initial_value = try decode(allocator, self.reader.rawText(name)),
            .title => {
                const text = self.reader.rawText(name);
                if (self.doc.title.len == 0) self.doc.title = try decode(allocator, trim(text));
            },
            .style => {
                self.doc.nodes.items[id].sheet = try sheets.parse(allocator, self.reader.rawText(name));
                try self.doc.styles.append(allocator, id);
            },
            .script => try self.readScript(id, &node),
            .noscript => if (self.allow_scripts) {
                _ = self.reader.rawText(name);
            } else try open.push(allocator, node.name, id),
            .hidden => {
                if (eql(name, "plaintext")) {
                    self.reader.remaining = "";
                } else if (eql(name, "iframe") or eql(name, "xmp")) {
                    _ = self.reader.rawText(name);
                } else try open.push(allocator, node.name, id);
            },
            else => if (!isVoid(name) and !(open.names.contains("svg") and std.mem.endsWith(u8, trim(token.attributes), "/"))) {
                try open.push(allocator, node.name, id);
            },
        }
    }

    fn indexElement(self: *Builder, id: NodeId, node: *const Node) !void {
        const doc = &self.doc;
        const names = &self.open.names;
        const tag = node.tag;
        if (node.control != null) try doc.controls.append(doc.allocator, id);
        if (tag == .img and (node.src.len != 0 or node.getAttribute("srcset") != null))
            try doc.images.append(doc.allocator, id);
        if (tag == .link and node.hasRelation("stylesheet") and node.href.len != 0)
            try doc.styles.append(doc.allocator, id);
        if (tag != .base and tag != .a and tag != .area and tag != .link) return;
        if (names.contains("template") or names.contains("svg") or names.contains("math")) return;
        if (tag == .base) {
            if (doc.base_href == null) doc.base_href = node.getAttribute("href");
        } else if (node.href.len != 0 and (node.hasRelation("prev") or node.hasRelation("next"))) {
            try doc.sequence_links.append(doc.allocator, id);
        }
    }

    fn readScript(self: *Builder, id: NodeId, node: *const Node) !void {
        const text = self.reader.rawText(node.name);
        if (!self.allow_scripts) return;
        // A matching end tag may still be inside HTML's double-escaped script data.
        if (std.mem.indexOf(u8, text, "<!--") != null and std.ascii.findIgnoreCase(text, "<script") != null)
            self.script_tokenization_supported = false;
        if (!self.script_tokenization_supported or node.unsupported_script or
            !std.mem.allEqual(usize, &self.inert_depths, 0)) return;
        if (node.script_type.len != 0 and !eql(node.script_type, "text/javascript") and !eql(node.script_type, "application/javascript")) return;
        self.doc.nodes.items[id].text = try self.doc.allocator.dupe(u8, text);
        try self.doc.scripts.append(self.doc.allocator, id);
    }

    fn parseElement(self: *Builder, tag: Tag, name: []const u8, raw: []const u8) !Node {
        const allocator = self.doc.allocator;
        var node: Node = .{ .tag = tag, .name = name };
        switch (tag) {
            .form => {
                node.form = try allocator.create(html.Form);
                node.form.?.* = .{};
            },
            .input, .textarea, .select, .button => {
                node.control = try allocator.create(html.Control);
                node.control.?.* = .{ .kind = switch (tag) {
                    .textarea => .multiline,
                    .select => .select,
                    .button => .submit,
                    else => .text,
                } };
            },
            .option => {
                node.option = try allocator.create(html.Option);
                node.option.?.* = .{};
            },
            else => {},
        }

        var attrs = tokens.Attributes{ .input = raw };
        var attributes: std.ArrayList(html.Attribute) = .empty;
        self.seen_attributes.clearRetainingCapacity();
        const script_start_valid = raw.len == 0 or htmlSpace(raw[0]);
        var nonceable = tag == .script and script_start_valid;
        while (attrs.next()) |attr| {
            const seen = try self.seen_attributes.getOrPut(allocator, attr.name);
            if (seen.found_existing) {
                nonceable = false;
                continue;
            }
            seen.value_ptr.* = 0;
            const attr_value = try decode(allocator, attr.value);
            if (nonceable and (markupInScriptAttribute(attr.name) or markupInScriptAttribute(attr_value)))
                nonceable = false;
            try attributes.append(allocator, .{
                .name = try allocator.dupe(u8, attr.name),
                .value = if (eql(attr.name, "nonce")) "" else attr_value,
            });
            try self.applyAttribute(&node, attr.name, attr.value, attr_value);
        }
        if (!nonceable or attrs.malformed) node.script_nonce = "";
        if (tag == .script and (!script_start_valid or attrs.malformed))
            node.unsupported_script = true;
        node.attributes = attributes.items;
        return node;
    }

    fn applyAttribute(self: *Builder, node: *Node, name: []const u8, raw: []const u8, value: []const u8) !void {
        const allocator = self.doc.allocator;
        const tag = node.tag;
        if (eql(name, "style")) {
            node.inline_style = try declarations.parse(allocator, value);
        } else if (eql(name, "id")) {
            node.id = value;
        } else if (eql(name, "class")) {
            node.class = value;
        } else if (eql(name, "href")) {
            node.href = value;
        } else if (eql(name, "src")) {
            node.src = value;
            if (tag == .script) node.has_script_src = true;
        } else if (eql(name, "alt")) {
            node.alt = value;
        } else if (eql(name, "rel")) {
            node.rel = value;
        } else if (eql(name, "type")) {
            if (node.control) |control| {
                if (tag == .input or tag == .button) control.kind = fieldKind(tag, raw);
            } else if (tag == .script) {
                node.script_type = try allocator.dupe(u8, raw);
            }
        } else if (tag == .script and self.allow_scripts and eql(name, "nonce")) {
            // Authorize only literal tokens until attributes use the HTML tokenizer.
            node.script_nonce = try allocator.dupe(u8, raw);
        } else if (tag == .meta and eql(name, "http-equiv") and eql(trim(value), "content-security-policy")) {
            self.doc.meta_csp = true;
        } else if (tag == .script and (eql(name, "async") or
            eql(name, "nomodule") or eql(name, "integrity") or eql(name, "crossorigin") or
            eql(name, "referrerpolicy")))
        {
            node.unsupported_script = true;
        } else if (eql(name, "hidden")) {
            node.hidden = true;
        } else if (eql(name, "disabled")) {
            node.disabled = true;
        } else if (node.control) |control| {
            try readControlAttribute(allocator, control, name, raw, value);
        } else if (node.form) |form| {
            if (eql(name, "action")) form.action = value;
            if (eql(name, "method")) form.method = html.Method.parse(raw);
            if (eql(name, "enctype")) form.encoding = try allocator.dupe(u8, raw);
            if (eql(name, "novalidate")) form.no_validate = true;
        } else if (node.option) |option| {
            if (eql(name, "value")) option.value = value;
            if (eql(name, "label")) option.label = value;
            if (eql(name, "selected")) option.selected = true;
        } else if (tag == .label and eql(name, "for")) {
            node.label_for = value;
        }
    }
};

const OpenElements = struct {
    const Entry = struct {
        name: []const u8,
        id: NodeId,
        previous: ?usize,
    };
    const Names = std.HashMapUnmanaged([]const u8, usize, struct {
        pub fn hash(_: @This(), name: []const u8) u64 {
            var state = std.hash.Fnv1a_64.init();
            for (name) |byte| state.update(&.{std.ascii.toLower(byte)});
            return state.final();
        }

        pub fn eql(_: @This(), left: []const u8, right: []const u8) bool {
            return std.ascii.eqlIgnoreCase(left, right);
        }
    }, std.hash_map.default_max_load_percentage);

    stack: std.ArrayList(Entry) = .empty,
    names: Names = .empty,

    fn deinit(self: *OpenElements, allocator: Allocator) void {
        self.stack.deinit(allocator);
        self.names.deinit(allocator);
    }

    fn parent(self: *const OpenElements) NodeId {
        return if (self.stack.getLastOrNull()) |entry| entry.id else 0;
    }

    fn push(self: *OpenElements, allocator: Allocator, name: []const u8, id: NodeId) !void {
        const index = self.stack.items.len;
        try self.stack.ensureUnusedCapacity(allocator, 1);
        const entry = try self.names.getOrPut(allocator, name);
        const previous = if (entry.found_existing) entry.value_ptr.* else null;
        entry.value_ptr.* = index;
        self.stack.appendAssumeCapacity(.{ .name = name, .id = id, .previous = previous });
    }

    fn close(self: *OpenElements, name: []const u8) void {
        const index = self.names.get(name) orelse return;
        self.popTo(index);
    }

    fn closeListItem(self: *OpenElements) void {
        const index = self.names.get("li") orelse return;
        if (index < (self.names.get("ol") orelse 0) or index < (self.names.get("ul") orelse 0)) return;
        self.popTo(index);
    }

    fn closeImpliedTableElements(self: *OpenElements, tag: Tag) void {
        if (!tag.tableCell() and tag != .tr and !tag.tableSection()) return;
        const table = self.names.get("table") orelse return;
        for ([_][]const u8{ "thead", "tbody", "tfoot", "tr", "td", "th" }, 0..) |name, i| {
            if (tag.tableCell() and i < 4) continue;
            if (tag == .tr and i < 3) continue;
            if (self.names.get(name)) |index| {
                if (index > table) self.popTo(index);
            }
        }
    }

    fn closeImpliedOptions(self: *OpenElements, tag: Tag) void {
        if (tag != .option and tag != .optgroup) return;
        const select = self.names.get("select") orelse return;
        if (self.names.get("option")) |index| if (index > select) self.popTo(index);
        if (tag == .optgroup) {
            if (self.names.get("optgroup")) |index| if (index > select) self.popTo(index);
        }
    }

    fn popTo(self: *OpenElements, index: usize) void {
        while (self.stack.items.len > index) {
            const entry = self.stack.pop().?;
            if (entry.previous) |previous| {
                self.names.getPtr(entry.name).?.* = previous;
            } else {
                _ = self.names.remove(entry.name);
            }
        }
    }
};

fn markupInScriptAttribute(attribute: []const u8) bool {
    for ([_][]const u8{ "<link", "<script", "<style" }) |prefix| {
        if (std.ascii.findIgnoreCase(attribute, prefix) != null) return true;
    }
    return false;
}

fn readControlAttribute(allocator: Allocator, control: *html.Control, name: []const u8, raw: []const u8, value: []const u8) !void {
    if (eql(name, "name")) control.name = value;
    if (eql(name, "value")) control.initial_value = value;
    if (eql(name, "placeholder")) control.placeholder = value;
    if (eql(name, "form")) control.owner = value;
    if (eql(name, "formaction")) control.action = value;
    if (eql(name, "formmethod")) control.method = html.Method.parse(raw);
    if (eql(name, "formenctype")) control.encoding = try allocator.dupe(u8, raw);
    if (eql(name, "checked")) {
        control.initial_checked = true;
        control.checked = true;
    }
    if (eql(name, "required")) control.required = true;
    if (eql(name, "readonly")) control.read_only = true;
    if (eql(name, "multiple")) control.multiple = true;
    if (eql(name, "formnovalidate")) control.no_validate = true;
}

fn fieldKind(tag: Tag, value: []const u8) html.FieldKind {
    if (eql(value, "submit")) return .submit;
    if (eql(value, "reset")) return .reset;
    if (eql(value, "button")) return .button;
    if (tag == .button) return .submit;
    const kinds = .{ .password, .checkbox, .radio, .hidden };
    inline for (kinds) |kind| {
        if (eql(value, @tagName(kind))) return kind;
    }
    for ([_][]const u8{ "file", "image", "date", "datetime-local", "time", "month", "week", "color", "range" }) |unsupported| {
        if (eql(value, unsupported)) return .unsupported;
    }
    return .text;
}

fn tagFor(name: []const u8) Tag {
    if (std.meta.stringToEnum(Tag, name)) |tag| return switch (tag) {
        // Internal node kinds are not HTML element names.
        .root, .text, .hidden => .unknown,
        else => tag,
    };
    for ([_][]const u8{ "iframe", "xmp", "plaintext", "template", "svg", "math", "object", "audio", "video", "canvas" }) |tag| {
        if (std.mem.eql(u8, name, tag)) return .hidden;
    }
    return .unknown;
}

fn isVoid(name: []const u8) bool {
    for ([_][]const u8{ "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr" }) |tag| {
        if (std.mem.eql(u8, name, tag)) return true;
    }
    return false;
}
