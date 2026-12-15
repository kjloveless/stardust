const std = @import("std");
const css = @import("css.zig");
const svg = @import("svg.zig");
const nav = @import("navigation.zig");
const Allocator = std.mem.Allocator;
const eql = std.ascii.eqlIgnoreCase;

pub const NodeId = u32;
pub const Tag = enum {
    root,
    text,
    html,
    head,
    title,
    body,
    div,
    main,
    article,
    section,
    nav,
    header,
    footer,
    h1,
    h2,
    h3,
    h4,
    h5,
    h6,
    p,
    ul,
    ol,
    li,
    a,
    img,
    button,
    form,
    input,
    textarea,
    select,
    option,
    optgroup,
    label,
    fieldset,
    legend,
    span,
    strong,
    em,
    b,
    i,
    code,
    pre,
    blockquote,
    center,
    table,
    caption,
    thead,
    tbody,
    tfoot,
    tr,
    th,
    td,
    colgroup,
    col,
    noscript,
    br,
    hr,
    style,
    script,
    link,
    meta,
    base,
    area,
    hidden,
    unknown,

    pub fn block(self: Tag) bool {
        return switch (self) {
            .root, .html, .body, .div, .main, .article, .section, .nav, .header, .footer, .h1, .h2, .h3, .h4, .h5, .h6, .p, .ul, .ol, .li, .pre, .blockquote, .center, .table, .caption, .hr, .form, .fieldset => true,
            else => false,
        };
    }

    pub fn tableSection(self: Tag) bool {
        return self == .thead or self == .tbody or self == .tfoot;
    }

    pub fn tableCell(self: Tag) bool {
        return self == .th or self == .td;
    }

    pub fn invisible(self: Tag) bool {
        return switch (self) {
            .head, .title, .style, .script, .link, .meta, .base, .area, .colgroup, .col, .option, .optgroup, .hidden => true,
            else => false,
        };
    }
};

pub const FieldKind = enum {
    text,
    password,
    multiline,
    checkbox,
    radio,
    select,
    submit,
    reset,
    button,
    hidden,
    unsupported,

    pub fn editable(self: FieldKind) bool {
        return self == .text or self == .password or self == .multiline;
    }
};

pub const Method = enum {
    get,
    post,
    dialog,

    fn parse(value: []const u8) Method {
        if (eql(value, "post")) return .post;
        if (eql(value, "dialog")) return .dialog;
        return .get;
    }
};

pub const Form = struct {
    action: []const u8 = "",
    method: Method = .get,
    encoding: []const u8 = "",
    no_validate: bool = false,
};

pub const Control = struct {
    kind: FieldKind,
    name: []const u8 = "",
    owner: ?[]const u8 = null,
    initial_value: ?[]const u8 = null,
    placeholder: []const u8 = "",
    initial_checked: bool = false,
    required: bool = false,
    read_only: bool = false,
    multiple: bool = false,
    checked: bool = false,
    edited_value: ?[]u8 = null,
    selection: ?NodeId = null,
    action: ?[]const u8 = null,
    method: ?Method = null,
    encoding: ?[]const u8 = null,
    no_validate: bool = false,

    pub fn value(self: *const Control) []const u8 {
        if (self.edited_value) |current| return current;
        if (self.initial_value) |initial| return initial;
        return if (self.kind == .checkbox or self.kind == .radio) "on" else "";
    }
};

pub const Option = struct { value: ?[]const u8 = null, label: ?[]const u8 = null, selected: bool = false };

const Attribute = struct { name: []const u8, value: []const u8 };

pub const Node = struct {
    tag: Tag,
    name: []const u8 = "",
    text: []const u8 = "",
    id: []const u8 = "",
    class: []const u8 = "",
    href: []const u8 = "",
    src: []const u8 = "",
    alt: []const u8 = "",
    rel: []const u8 = "",
    script_type: []const u8 = "",
    script_nonce: []const u8 = "",
    has_script_src: bool = false,
    unsupported_script: bool = false,
    attributes: []const Attribute = &.{},
    inline_style: css.Declarations = .{},
    hidden: bool = false,
    disabled: bool = false,
    form: ?*Form = null,
    control: ?*Control = null,
    option: ?*Option = null,
    label_for: ?[]const u8 = null,
    parent: ?NodeId = null,
    previous_element: ?NodeId = null,
    first: ?NodeId = null,
    last: ?NodeId = null,
    next: ?NodeId = null,
    replacement: ?[]const u8 = null,
    sheet: css.Sheet = .{},
    style_active: bool = true,
    style_requested: bool = false,
    image_pending: bool = false,
    image: ?Image = null,
    vector: ?*const svg.Image = null,

    pub fn columnSpan(self: *const Node) usize {
        const raw = trim(self.getAttribute("colspan") orelse return 1);
        var n: usize = 0;
        for (raw) |c| {
            if (!std.ascii.isDigit(c)) break;
            n = n * 10 + (c - '0');
            if (n >= 1000) return 1000;
        }
        return @max(1, n);
    }

    pub fn dimension(self: *const Node, name: []const u8) ?css.Length {
        const raw = trim(self.getAttribute(name) orelse return null);
        if (raw.len == 0 or !std.ascii.isDigit(raw[0])) return null;
        const percent = raw[raw.len - 1] == '%';
        const value = std.fmt.parseFloat(f32, if (percent) raw[0 .. raw.len - 1] else raw) catch return null;
        if (!std.math.isFinite(value) or value < 0) return null;
        return .{ .value = @min(10000, value), .unit = if (percent) .percent else .px };
    }

    // HTML presentational hints have lower priority than every author rule.
    fn presentationalHints(self: *const Node, style: *css.Style) void {
        const table_part = self.tag == .table or self.tag.tableSection() or self.tag == .tr or self.tag.tableCell();
        if (table_part or self.tag == .body) {
            if (self.getAttribute("bgcolor")) |value| style.background = css.paint(trim(value));
        }
        if (self.tag == .table or self.tag.tableCell() or self.tag == .img or eql(self.name, "svg")) {
            style.width = self.dimension("width");
            style.height = self.dimension("height");
        }
        if (self.tag == .tr) style.height = self.dimension("height");
        if (table_part and self.tag != .table) {
            if (self.getAttribute("valign")) |value| {
                inline for (@typeInfo(css.VerticalAlign).@"enum".field_names) |key| {
                    if (eql(value, key)) style.vertical_align = @field(css.VerticalAlign, key);
                }
            }
            if (self.getAttribute("align")) |value| {
                if (eql(value, "left")) style.text_align = .left;
                if (eql(value, "center")) style.text_align = .center;
                if (eql(value, "right")) style.text_align = .right;
            }
        }
        if (self.tag == .table and eql(self.getAttribute("align") orelse "", "center")) {
            style.margin_left = .{ .unit = .auto, .value = 0 };
            style.margin_right = style.margin_left;
        }
    }

    pub fn hasRelation(self: *const Node, keyword: []const u8) bool {
        switch (self.tag) {
            .a, .area, .link, .form => {},
            else => return false,
        }
        var tokens = std.mem.tokenizeAny(u8, self.rel, " \t\r\n\x0c");
        while (tokens.next()) |token| {
            if (eql(token, keyword) or (eql(keyword, "prev") and eql(token, "previous"))) return true;
        }
        return false;
    }

    pub fn getAttribute(self: *const Node, name: []const u8) ?[]const u8 {
        for (self.attributes) |attribute| {
            if (eql(attribute.name, name)) return attribute.value;
        }
        return null;
    }
};

pub const Image = struct { handle: *anyopaque, width: f32, height: f32 };

// Static pages batch layout updates as images arrive. A new stylesheet or a
// viewport change invalidates computed styles, but decoding an image does not.
pub const StyleCache = struct {
    width: f32 = 0,
    entries: std.AutoHashMapUnmanaged(NodeId, css.Style) = .empty,
    variables: css.VariableCache = .{},
    containers: std.AutoHashMapUnmanaged(NodeId, f32) = .empty,

    fn clear(self: *StyleCache) void {
        self.entries.clearRetainingCapacity();
        self.variables.clear();
        self.containers.clearRetainingCapacity();
    }
};

pub const Document = struct {
    style_cache: ?*StyleCache = null,
    allocator: Allocator,
    nodes: std.ArrayList(Node) = .empty,
    styles: std.ArrayList(NodeId) = .empty,
    images: std.ArrayList(NodeId) = .empty,
    meta_csp: bool = false,
    base_href: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    sequence_links: std.ArrayList(NodeId) = .empty,
    scripts: std.ArrayList(NodeId) = .empty,
    controls: std.ArrayList(NodeId) = .empty,
    title: []const u8 = "",

    // Freeze the first base href against the response URL. An invalid first
    // base falls back to the document URL, never to a later base element.
    pub fn freezeBase(self: *Document, url: []const u8, csp: []const u8) !void {
        const href = self.base_href orelse return;
        // We don't yet track the position of meta policies in the tree.
        if (self.meta_csp) return;
        const target = nav.resolve(self.allocator, url, href) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        if (!allowsBase(csp, url, target)) return;
        self.base_url = target;
    }

    // HTML sequential link types. These are navigation destinations only.
    // Forms have their own submission algorithm and must not be followed as hrefs.
    pub fn sequenceTarget(self: *const Document, allocator: Allocator, url: []const u8, forward: bool) !?[]const u8 {
        for (self.sequence_links.items) |id| {
            const node = self.get(id);
            if (!node.hasRelation(if (forward) "next" else "prev")) continue;
            const target = nav.resolve(allocator, self.base_url orelse url, node.href) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            if (std.mem.eql(u8, target, url)) {
                allocator.free(target);
                continue;
            }
            return target;
        }
        return null;
    }

    pub fn append(self: *Document, parent: ?NodeId, value: Node) !NodeId {
        const id: NodeId = @intCast(self.nodes.items.len);
        try self.nodes.append(self.allocator, value);
        self.nodes.items[id].parent = parent;
        if (parent) |p| {
            const container = &self.nodes.items[p];
            if (container.last) |last| {
                const previous = self.get(last);
                self.nodes.items[id].previous_element = if (previous.name.len != 0) last else previous.previous_element;
                self.nodes.items[last].next = id;
            } else {
                container.first = id;
            }
            container.last = id;
        }
        return id;
    }

    pub fn get(self: *const Document, id: NodeId) *const Node {
        return &self.nodes.items[id];
    }

    pub fn parse(allocator: Allocator, source: []const u8, allow_scripts: bool) !Document {
        if (!std.unicode.utf8ValidateSlice(source)) return error.InvalidUtf8;
        var self: Document = .{ .allocator = allocator };
        _ = try self.append(null, .{ .tag = .root });
        var open: OpenElements = .{};
        defer open.deinit(allocator);
        var seen_attributes: OpenElements.Names = .empty;
        defer seen_attributes.deinit(allocator);
        var script_tokenization_supported = true;
        const inert_containers = [_][]const u8{ "template", "svg", "math", "noembed", "noframes" };
        var inert_depths: [inert_containers.len]usize = @splat(0);
        var cursor: usize = 0;
        while (cursor < source.len) {
            const remaining = source[cursor..];
            if (remaining[0] != '<') {
                const count = std.mem.indexOfScalar(u8, remaining, '<') orelse remaining.len;
                try self.addText(open.parent(), remaining[0..count]);
                cursor += count;
                continue;
            }
            if (std.mem.startsWith(u8, remaining, "<!--")) {
                cursor += if (std.mem.indexOf(u8, remaining[4..], "-->")) |end| 4 + end + 3 else remaining.len;
                continue;
            }
            if (remaining.len > 1 and (remaining[1] == '!' or remaining[1] == '?')) {
                cursor += if (std.mem.indexOfScalar(u8, remaining, '>')) |end| end + 1 else remaining.len;
                continue;
            }
            const closing = std.mem.startsWith(u8, remaining, "</");
            const start: usize = if (closing) 2 else 1;
            if (remaining.len <= start or !std.ascii.isAlphabetic(remaining[start])) {
                try self.addText(open.parent(), "<");
                cursor += 1;
                continue;
            }
            var name_end = start;
            while (name_end < remaining.len and nameChar(remaining[name_end])) : (name_end += 1) {}
            const end = tagEnd(remaining, name_end) orelse {
                try self.addText(open.parent(), remaining);
                break;
            };
            const name = remaining[start..name_end];
            cursor += end + 1;
            if (allow_scripts) for (inert_containers, &inert_depths) |container, *depth| {
                if (!eql(name, container)) continue;
                if (closing) {
                    depth.* -|= 1;
                } else if (!(eql(name, "svg") or eql(name, "math")) or
                    !std.mem.eql(u8, trim(remaining[name_end..end]), "/"))
                {
                    depth.* += 1;
                }
                break;
            };
            if (closing) {
                open.close(name);
                continue;
            }
            const tag = tagFor(name);
            if (tag == .pre and cursor < source.len) {
                if (source[cursor] == '\r') cursor += 1;
                if (cursor < source.len and source[cursor] == '\n') cursor += 1;
            }
            if (tag == .li) open.closeListItem();
            if (tag.block()) open.close("p");
            if (tag == .body) open.close("head");
            open.closeImpliedTableElements(tag);
            if (tag == .form and open.names.contains("form")) continue;
            open.closeImpliedOptions(tag);

            const normalized_name = try allocator.alloc(u8, name.len);
            var node: Node = .{ .tag = tag, .name = std.ascii.lowerString(normalized_name, name) };
            switch (tag) {
                .form => {
                    node.form = try allocator.create(Form);
                    node.form.?.* = .{};
                },
                .input, .textarea, .select, .button => {
                    node.control = try allocator.create(Control);
                    node.control.?.* = .{ .kind = switch (tag) {
                        .textarea => .multiline,
                        .select => .select,
                        .button => .submit,
                        else => .text,
                    } };
                },
                .option => {
                    node.option = try allocator.create(Option);
                    node.option.?.* = .{};
                },
                else => {},
            }
            var attrs = Attributes{ .input = remaining[name_end..end] };
            var attributes: std.ArrayList(Attribute) = .empty;
            seen_attributes.clearRetainingCapacity();
            const script_start_valid = name_end == end or htmlSpace(remaining[name_end]);
            var nonceable = tag == .script and script_start_valid;
            while (attrs.next()) |attr| {
                const seen = try seen_attributes.getOrPut(allocator, attr.name);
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
                if (eql(attr.name, "style")) {
                    node.inline_style = try css.parseDeclarations(allocator, attr_value);
                } else if (eql(attr.name, "id")) {
                    node.id = attr_value;
                } else if (eql(attr.name, "class")) {
                    node.class = attr_value;
                } else if (eql(attr.name, "href")) {
                    node.href = attr_value;
                } else if (eql(attr.name, "src")) {
                    node.src = attr_value;
                    if (tag == .script) node.has_script_src = true;
                } else if (eql(attr.name, "alt")) {
                    node.alt = attr_value;
                } else if (eql(attr.name, "rel")) {
                    node.rel = attr_value;
                } else if (eql(attr.name, "type")) {
                    if (node.control) |control| {
                        if (tag == .input or tag == .button) control.kind = fieldKind(tag, attr.value);
                    } else if (tag == .script) {
                        node.script_type = try allocator.dupe(u8, attr.value);
                    }
                } else if (tag == .script and allow_scripts and eql(attr.name, "nonce")) {
                    // Authorize only literal tokens until attributes use the HTML tokenizer.
                    node.script_nonce = try allocator.dupe(u8, attr.value);
                } else if (tag == .meta and eql(attr.name, "http-equiv") and eql(trim(try decode(allocator, attr.value)), "content-security-policy")) {
                    self.meta_csp = true;
                } else if (tag == .script and (eql(attr.name, "async") or
                    eql(attr.name, "nomodule") or eql(attr.name, "integrity") or eql(attr.name, "crossorigin") or
                    eql(attr.name, "referrerpolicy")))
                {
                    node.unsupported_script = true;
                } else if (eql(attr.name, "hidden")) {
                    node.hidden = true;
                } else if (eql(attr.name, "disabled")) {
                    node.disabled = true;
                } else if (node.control) |control| {
                    try readControlAttribute(allocator, control, attr.name, attr.value);
                } else if (node.form) |form| {
                    if (eql(attr.name, "action")) form.action = try decode(allocator, attr.value);
                    if (eql(attr.name, "method")) form.method = Method.parse(attr.value);
                    if (eql(attr.name, "enctype")) form.encoding = try allocator.dupe(u8, attr.value);
                    if (eql(attr.name, "novalidate")) form.no_validate = true;
                } else if (node.option) |option| {
                    if (eql(attr.name, "value")) option.value = try decode(allocator, attr.value);
                    if (eql(attr.name, "label")) option.label = try decode(allocator, attr.value);
                    if (eql(attr.name, "selected")) option.selected = true;
                } else if (tag == .label and eql(attr.name, "for")) {
                    node.label_for = try decode(allocator, attr.value);
                }
            }
            if (!nonceable or attrs.malformed) node.script_nonce = "";
            if (tag == .script and (!script_start_valid or attrs.malformed))
                node.unsupported_script = true;
            node.attributes = attributes.items;
            const id = try self.append(open.parent(), node);
            if ((tag == .base or tag == .a or tag == .area or tag == .link) and
                !open.names.contains("template") and !open.names.contains("svg") and !open.names.contains("math"))
            {
                if (tag == .base) {
                    if (self.base_href == null) self.base_href = node.getAttribute("href");
                } else if (node.href.len != 0 and (node.hasRelation("prev") or node.hasRelation("next"))) {
                    try self.sequence_links.append(allocator, id);
                }
            }
            if (node.control != null) try self.controls.append(allocator, id);
            if (tag == .img and (node.src.len != 0 or node.getAttribute("srcset") != null))
                try self.images.append(allocator, id);
            if (tag == .link and node.hasRelation("stylesheet") and node.href.len != 0)
                try self.styles.append(allocator, id);
            switch (tag) {
                .textarea => {
                    const raw = rawText(source, cursor, name);
                    cursor = raw.end;
                    const value = if (std.mem.startsWith(u8, raw.value, "\r\n"))
                        raw.value[2..]
                    else if (raw.value.len > 0 and (raw.value[0] == '\r' or raw.value[0] == '\n'))
                        raw.value[1..]
                    else
                        raw.value;
                    node.control.?.initial_value = try decode(allocator, value);
                },
                .style, .script, .title => {
                    const raw = rawText(source, cursor, name);
                    cursor = raw.end;
                    if (tag == .script and std.mem.indexOf(u8, raw.value, "<!--") != null and
                        std.ascii.findIgnoreCase(raw.value, "<script") != null)
                    {
                        // A matching end tag may still be inside HTML's double-escaped script data.
                        script_tokenization_supported = false;
                    }
                    if (tag == .title and self.title.len == 0) {
                        self.title = try decode(allocator, trim(raw.value));
                    } else if (tag == .style) {
                        self.nodes.items[id].sheet = try css.parse(allocator, raw.value);
                        try self.styles.append(allocator, id);
                    } else if (tag == .script and allow_scripts and script_tokenization_supported and
                        !node.unsupported_script and std.mem.allEqual(usize, &inert_depths, 0) and
                        (node.script_type.len == 0 or eql(node.script_type, "text/javascript") or eql(node.script_type, "application/javascript")))
                    {
                        self.nodes.items[id].text = try allocator.dupe(u8, raw.value);
                        try self.scripts.append(allocator, id);
                    }
                },
                .noscript => {
                    if (allow_scripts) {
                        cursor = rawText(source, cursor, name).end;
                    } else {
                        try open.push(allocator, node.name, id);
                    }
                },
                .hidden => {
                    if (eql(name, "iframe") or
                        eql(name, "xmp") or eql(name, "plaintext"))
                    {
                        cursor = if (eql(name, "plaintext")) source.len else rawText(source, cursor, name).end;
                    } else if (!isVoid(name)) {
                        try open.push(allocator, node.name, id);
                    }
                },
                else => if (!isVoid(name) and !(open.names.contains("svg") and
                    std.mem.endsWith(u8, trim(remaining[name_end..end]), "/")))
                {
                    try open.push(allocator, node.name, id);
                },
            }
        }
        try self.orderLayers();
        return self;
    }

    // A name reopens its original layer, even across external sheets that
    // finish downloading after later style elements have been parsed.
    fn orderLayers(self: *Document) !void {
        var named: std.StringHashMapUnmanaged(u32) = .empty;
        defer named.deinit(self.allocator);
        var next: u32 = 0;
        for (self.styles.items) |id| {
            for (self.get(id).sheet.layers) |*layer| {
                if (layer.name.len != 0) {
                    const entry = try named.getOrPut(self.allocator, layer.name);
                    if (entry.found_existing) {
                        layer.order = entry.value_ptr.*;
                        continue;
                    }
                    entry.value_ptr.* = next;
                }
                layer.order = next;
                next += 1;
            }
        }
    }

    fn addText(self: *Document, parent: NodeId, text: []const u8) !void {
        _ = try self.append(parent, .{ .tag = .text, .text = try decode(self.allocator, text) });
    }

    pub fn setStylesheet(self: *Document, id: NodeId, source: []const u8) !void {
        try self.installStylesheet(id, try css.parse(self.allocator, source));
    }

    pub fn installStylesheet(self: *Document, id: NodeId, sheet: css.Sheet) !void {
        self.nodes.items[id].sheet = sheet;
        if (self.style_cache) |cache| cache.clear();
        try self.orderLayers();
    }

    pub fn find(self: *const Document, id: []const u8) ?NodeId {
        if (id.len == 0) return null;
        for (self.nodes.items, 0..) |node, index| {
            if (std.mem.eql(u8, node.id, id)) return @intCast(index);
        }
        return null;
    }

    pub const Query = enum(u8) { first, all, matches, closest };

    pub fn query(self: *const Document, arena: Allocator, scope: NodeId, mode: Query, text: []const u8) ![]const NodeId {
        const selectors = try css.parseQuery(arena, text);
        var result: std.ArrayList(NodeId) = .empty;
        var current: ?NodeId = switch (mode) {
            .first, .all => self.get(scope).first,
            .matches, .closest => scope,
        };
        while (current) |id| {
            const node = self.get(id);
            for (selectors) |selector| {
                if (selector.matches(self, id)) {
                    try result.append(arena, id);
                    if (mode != .all) return result.items;
                    break;
                }
            }
            switch (mode) {
                .matches => break,
                .closest => current = node.parent,
                .first, .all => {
                    // Preorder traversal stays inside the receiver even for deep documents.
                    if (node.first != null and node.replacement == null) {
                        current = node.first;
                        continue;
                    }
                    var ancestor = id;
                    while (ancestor != scope and self.get(ancestor).next == null)
                        ancestor = self.get(ancestor).parent.?;
                    current = if (ancestor == scope) null else self.get(ancestor).next;
                },
            }
        }
        return result.items;
    }

    pub fn textContent(self: *const Document, allocator: Allocator, id: NodeId) ![]u8 {
        return self.contentText(allocator, id, null);
    }

    pub fn contentText(self: *const Document, allocator: Allocator, id: NodeId, viewport: ?f32) ![]u8 {
        var output: std.ArrayList(u8) = .empty;
        errdefer output.deinit(allocator);
        var pending: std.ArrayList(NodeId) = .empty;
        defer pending.deinit(allocator);
        var current: ?NodeId = id;
        while (current orelse pending.pop()) |index| {
            const node = self.get(index);
            current = if (index == id) null else node.next;
            if (viewport) |width| {
                if (node.tag.invisible()) continue;
                if (node.tag != .text) {
                    const style = self.cascade(index, width);
                    if (style.suppressed() or style.visible == false) continue;
                }
            }
            if (node.replacement orelse if (node.tag == .text) node.text else null) |text| {
                try output.appendSlice(allocator, text);
            } else if (node.first) |child| {
                if (current) |sibling| try pending.append(allocator, sibling);
                current = child;
            }
        }
        if (viewport != null) {
            var used: usize = 0;
            var whitespace = false;
            for (output.items) |ch| {
                if (htmlSpace(ch)) {
                    whitespace = true;
                    continue;
                }
                if (whitespace and used > 0) {
                    output.items[used] = ' ';
                    used += 1;
                }
                whitespace = false;
                output.items[used] = ch;
                used += 1;
            }
            output.items.len = used;
        }
        return output.toOwnedSlice(allocator);
    }

    pub fn containerWidth(self: *const Document, id: NodeId) ?f32 {
        const cache = self.style_cache orelse return null;
        return cache.containers.get(id);
    }

    // Intrinsic measurement can visit children before layout has established
    // their nearest query container. Discard those provisional results.
    pub fn setChildContainer(self: *const Document, id: NodeId, width: f32) !void {
        const cache = self.style_cache orelse return;
        var child = self.get(id).first;
        while (child) |key| : (child = self.get(key).next) {
            if (self.get(key).tag == .text) continue;
            const slot = try cache.containers.getOrPut(self.allocator, key);
            if (slot.found_existing and slot.value_ptr.* == width) continue;
            slot.value_ptr.* = width;
            _ = cache.entries.remove(key);
            cache.variables.invalidate(key);
        }
    }

    pub fn cascade(self: *const Document, id: NodeId, viewport: f32) css.Style {
        if (self.style_cache) |cache| {
            if (cache.width != viewport) {
                cache.width = viewport;
                cache.clear();
            }
            if (cache.entries.get(id)) |style| return style;
        }
        const node = self.get(id);
        var rules: css.Cascade = .{};
        node.presentationalHints(&rules.style);
        if (node.hidden or (eql(node.name, "dialog") and node.getAttribute("open") == null)) rules.style.display = .none;
        for (self.styles.items, 0..) |style, index| {
            const source = self.get(style);
            if (source.style_active) source.sheet.apply(self, id, index, viewport, &rules);
        }
        rules.applyInline(node.inline_style);
        const computed = rules.compute(self, id, viewport);
        if (self.style_cache) |cache| cache.entries.put(self.allocator, id, computed) catch {};
        return computed;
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

fn trim(value: []const u8) []const u8 {
    return std.mem.trim(u8, value, " \t\r\n\x0c");
}

fn htmlSpace(byte: u8) bool {
    return std.mem.indexOfScalar(u8, " \t\n\r\x0c", byte) != null;
}

fn nameChar(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == ':' or byte == '_';
}

fn markupInScriptAttribute(attribute: []const u8) bool {
    for ([_][]const u8{ "<link", "<script", "<style" }) |prefix| {
        if (std.ascii.findIgnoreCase(attribute, prefix) != null) return true;
    }
    return false;
}

fn readControlAttribute(allocator: Allocator, control: *Control, name: []const u8, value: []const u8) !void {
    if (eql(name, "name")) control.name = try decode(allocator, value) else if (eql(name, "value")) control.initial_value = try decode(allocator, value) else if (eql(name, "placeholder")) control.placeholder = try decode(allocator, value) else if (eql(name, "form")) control.owner = try decode(allocator, value) else if (eql(name, "formaction")) control.action = try decode(allocator, value) else if (eql(name, "formmethod")) control.method = Method.parse(value) else if (eql(name, "formenctype")) control.encoding = try allocator.dupe(u8, value) else if (eql(name, "checked")) {
        control.initial_checked = true;
        control.checked = true;
    } else if (eql(name, "required")) control.required = true else if (eql(name, "readonly")) control.read_only = true else if (eql(name, "multiple")) control.multiple = true else if (eql(name, "formnovalidate")) control.no_validate = true;
}

fn fieldKind(tag: Tag, value: []const u8) FieldKind {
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
    inline for (@typeInfo(Tag).@"enum".field_names, @typeInfo(Tag).@"enum".field_values) |field, value| {
        if (value > @backingInt(Tag.text) and value < @backingInt(Tag.hidden) and
            eql(name, field)) return @fromBackingInt(@intCast(value));
    }
    for ([_][]const u8{ "iframe", "noscript", "xmp", "plaintext", "template", "svg", "math", "object", "audio", "video", "canvas" }) |tag| {
        if (eql(name, tag)) return .hidden;
    }
    return .unknown;
}

fn isVoid(name: []const u8) bool {
    for ([_][]const u8{ "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr" }) |tag| {
        if (eql(name, tag)) return true;
    }
    return false;
}

fn tagEnd(source: []const u8, start: usize) ?usize {
    var quote: u8 = 0;
    for (source[start..], start..) |byte, index| {
        if (quote != 0) {
            if (byte == quote) quote = 0;
        } else switch (byte) {
            '\'', '"' => quote = byte,
            '>' => return index,
            else => {},
        }
    }
    return null;
}

fn rawText(source: []const u8, start: usize, name: []const u8) struct { value: []const u8, end: usize } {
    var i = start;
    while (std.mem.indexOfScalarPos(u8, source, i, '<')) |offset| {
        i = offset + 1;
        const limit = offset + 2 + name.len;
        if (limit >= source.len or source[offset + 1] != '/' or
            !eql(source[offset + 2 .. limit], name)) continue;
        if (source[limit] != '>' and !std.ascii.isWhitespace(source[limit])) continue;
        if (tagEnd(source, limit)) |end| return .{ .value = source[start..offset], .end = end + 1 };
    }
    return .{ .value = source[start..], .end = source.len };
}

// Parse an inert subset of standalone SVG images. No DOM, nested resource
// loads, scripts, XML entities or stylesheet evaluation are involved.
pub fn vectorImage(allocator: Allocator, data: []const u8) !?*const svg.Image {
    var source = trim(data);
    if (std.mem.startsWith(u8, source, "<?xml")) {
        const end = std.mem.indexOf(u8, source, "?>") orelse return null;
        source = trim(source[end + 2 ..]);
    }
    if (!std.mem.startsWith(u8, source, "<svg") or source.len <= 4 or !htmlSpace(source[4])) return null;
    const end = tagEnd(source, 4) orelse return null;
    var attrs = Attributes{ .input = source[4..end] };
    var view: ?svg.ViewBox = null;
    var width: ?f32 = null;
    var height: ?f32 = null;
    var fill: u32 = 0xff000000;
    while (attrs.next()) |attr| {
        if (eql(attr.name, "viewBox")) view = svg.ViewBox.parse(attr.value) catch return null;
        if (eql(attr.name, "width")) width = std.fmt.parseFloat(f32, attr.value) catch null;
        if (eql(attr.name, "height")) height = std.fmt.parseFloat(f32, attr.value) catch null;
        if (eql(attr.name, "fill")) fill = css.paint(attr.value) orelse return null;
    }
    const box = view orelse return null;
    const w = width orelse @as(f32, @floatCast(box.size[0]));
    const h = height orelse @as(f32, @floatCast(box.size[1]));
    if (!(w > 0 and w <= 10000 and h > 0 and h <= 10000)) return null;
    source = trim(source[end + 1 ..]);
    var shapes: std.ArrayList(svg.Image.Shape) = .empty;
    while (std.mem.startsWith(u8, source, "<path")) {
        if (source.len <= 5 or !htmlSpace(source[5])) return null;
        const close = tagEnd(source, 5) orelse return null;
        var path_attrs = Attributes{ .input = source[5..close] };
        var path: ?[]const u8 = null;
        var color = fill;
        while (path_attrs.next()) |attr| {
            if (eql(attr.name, "d")) path = attr.value;
            if (eql(attr.name, "fill")) color = css.paint(attr.value) orelse return null;
            if (eql(attr.name, "transform")) return null;
        }
        const empty = source[close - 1] == '/';
        source = trim(source[close + 1 ..]);
        if (!empty) {
            if (!std.mem.startsWith(u8, source, "</path>")) return null;
            source = trim(source[7..]);
        }
        if (color >> 24 != 0) try shapes.append(allocator, .{ .data = try allocator.dupe(u8, path orelse return null), .fill = color });
    }
    if (!std.mem.eql(u8, source, "</svg>") or shapes.items.len == 0) return null;
    const image = try allocator.create(svg.Image);
    image.* = .{ .width = w, .height = h, .view = box, .shapes = try shapes.toOwnedSlice(allocator) };
    return image;
}

const Attributes = struct {
    input: []const u8,
    malformed: bool = false,

    fn next(self: *Attributes) ?struct { name: []const u8, value: []const u8 } {
        while (self.input.len != 0 and (std.ascii.isWhitespace(self.input[0]) or self.input[0] == '/' or self.input[0] == '=')) {
            if (!htmlSpace(self.input[0])) self.malformed = true;
            self.input = self.input[1..];
        }
        if (self.input.len == 0) return null;
        var end: usize = 0;
        while (end < self.input.len and !std.ascii.isWhitespace(self.input[end]) and
            self.input[end] != '=' and self.input[end] != '/') : (end += 1)
        {}
        const name = self.input[0..end];
        if (std.mem.indexOfAny(u8, name, "\x00<\"'") != null or
            (end < self.input.len and self.input[end] == '\x0b'))
            self.malformed = true;
        self.input = trim(self.input[end..]);
        if (self.input.len == 0 or self.input[0] != '=') return .{ .name = name, .value = "" };
        self.input = trim(self.input[1..]);
        if (self.input.len == 0) return .{ .name = name, .value = "" };
        const quote = self.input[0];
        const value = if (quote == '\'' or quote == '"') quoted: {
            self.input = self.input[1..];
            end = std.mem.indexOfScalar(u8, self.input, quote) orelse self.input.len;
            if (end == self.input.len or (end + 1 < self.input.len and !htmlSpace(self.input[end + 1])))
                self.malformed = true;
            break :quoted self.input[0..end];
        } else unquoted: {
            end = 0;
            while (end < self.input.len and !std.ascii.isWhitespace(self.input[end])) : (end += 1) {}
            if (std.mem.indexOfAny(u8, self.input[0..end], "\x00\"'<=`") != null or
                (end < self.input.len and self.input[end] == '\x0b'))
                self.malformed = true;
            break :unquoted self.input[0..end];
        };
        if (end < self.input.len and (quote == '\'' or quote == '"')) end += 1;
        self.input = self.input[end..];
        return .{ .name = name, .value = value };
    }
};

fn decode(allocator: Allocator, input: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, input, '&') == null) return allocator.dupe(u8, input);
    var output: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        if (input[i] == '&') {
            const tail = input[i + 1 .. @min(input.len, i + 20)];
            if (std.mem.indexOfScalar(u8, tail, ';')) |end| {
                const entity = tail[0..end];
                const named = std.StaticStringMap(u21).initComptime(.{
                    .{ "amp", '&' },      .{ "lt", '<' },       .{ "gt", '>' },       .{ "quot", '"' },      .{ "apos", '\'' },
                    .{ "nbsp", 160 },     .{ "copy", 169 },     .{ "mdash", 0x2014 }, .{ "ndash", 0x2013 },  .{ "lsquo", 0x2018 },
                    .{ "rsquo", 0x2019 }, .{ "ldquo", 0x201c }, .{ "rdquo", 0x201d }, .{ "hellip", 0x2026 },
                });
                const codepoint = if (std.mem.startsWith(u8, entity, "#x") or std.mem.startsWith(u8, entity, "#X"))
                    std.fmt.parseInt(u21, entity[2..], 16) catch null
                else if (std.mem.startsWith(u8, entity, "#"))
                    std.fmt.parseInt(u21, entity[1..], 10) catch null
                else
                    named.get(entity);
                if (codepoint) |code| {
                    var encoded: [4]u8 = undefined;
                    const length = std.unicode.utf8Encode(if (code == 0) 0xfffd else code, &encoded) catch 0;
                    if (length > 0) {
                        try output.appendSlice(allocator, encoded[0..length]);
                        i += end + 1;
                        continue;
                    }
                }
            }
        }
        try output.append(allocator, input[i]);
    }
    return output.toOwnedSlice(allocator);
}

// Only interpret the supported base-uri source lists. A policy can
// restrict base URLs without restricting stylesheet or image origins.
fn allowsBase(header: []const u8, url: []const u8, target: []const u8) bool {
    var directives = std.mem.tokenizeAny(u8, header, ";,");
    while (directives.next()) |directive| {
        var words = std.mem.tokenizeAny(u8, directive, " \t\r\n\x0c");
        if (!eql(words.next() orelse continue, "base-uri")) continue;
        const source = words.next() orelse return false;
        if (!eql(source, "'self'") or !nav.sameOrigin(url, target) or words.next() != null) return false;
    }
    return true;
}

test "HTML links, entities, malformed shorthand, ordered resources and raw script" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try Document.parse(arena.allocator(), "<title>Fish &amp; chips</title><style>.item{color:red}</style><link rel=stylesheet href=/a.css>" ++
        "<p id=target class=item>Hello <a href='/b?x=1&amp;y=2'>world</a><p>Next" ++
        "<script>if (1 < 2) { document; }</script>", true);
    try std.testing.expectEqualStrings("Fish & chips", doc.title);
    try std.testing.expectEqual(@as(usize, 2), doc.styles.items.len);
    try std.testing.expectEqualStrings("/a.css", doc.get(doc.styles.items[1]).href);
    try std.testing.expectEqualStrings("Hello world", try doc.textContent(arena.allocator(), doc.find("target").?));
    try std.testing.expectEqual(@as(usize, 1), doc.scripts.items.len);
    try std.testing.expectEqualStrings("if (1 < 2) { document; }", doc.get(doc.scripts.items[0]).text);
}

test "script metadata distinguishes inline nonces from empty source attributes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try Document.parse(arena.allocator(), "<div id='' data-test='first &amp; second' DATA-TEST=duplicate></div>" ++
        "<script NoNcE='Cat+/='>inline()</script>" ++
        "<script nonce=Cat src=''>ignored()</script>", true);
    try std.testing.expectEqual(@as(usize, 2), doc.scripts.items.len);
    const element = doc.get(1);
    try std.testing.expectEqualStrings("", element.getAttribute("id").?);
    try std.testing.expectEqualStrings("first & second", element.getAttribute("DATA-TEST").?);
    try std.testing.expectEqual(@as(?[]const u8, null), element.getAttribute("missing"));
    const script = doc.get(doc.scripts.items[0]);
    try std.testing.expectEqualStrings("Cat+/=", script.script_nonce);
    try std.testing.expectEqualStrings("", script.getAttribute("nonce").?);
    try std.testing.expect(!script.has_script_src);
    try std.testing.expect(doc.get(doc.scripts.items[1]).has_script_src);
}

test "ambiguous, duplicated and inert script markup cannot supply a usable nonce" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try Document.parse(arena.allocator(), "<script nonce=Cat NoNcE=Cat>duplicate()</script>" ++
        "<script title='&lt;script' nonce=Cat>dangling()</script>" ++
        "<script= nonce=Cat>malformedName()</script>" ++
        "<script nonce='Cat'src=''>malformedAttributes()</script>" ++
        "<template><script nonce=Cat>inert()</script></template>" ++
        "<p><template><div><script nonce=Cat>stillInert()</script></div></template>" ++
        "<script><!--<script></script><script nonce=Cat>stillEscaped()</script>", true);
    try std.testing.expectEqual(@as(usize, 2), doc.scripts.items.len);
    for (doc.scripts.items) |id| try std.testing.expectEqualStrings("", doc.get(id).script_nonce);
}

test "cascade honors specificity, sheet order and inline declarations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var doc = try Document.parse(arena.allocator(), "<style>p{color:red} .x{color:green} #top{background:#abc}</style>" ++
        "<link rel=stylesheet href=a.css><p id=top class=x style='font-size:24px'>Hi", false);
    try doc.setStylesheet(doc.styles.items[1], "@charset \"utf-8\"; .x { color: blue; color: unsupported; } p { color: red }");
    const patch = doc.cascade(doc.find("top").?, 1000);
    try std.testing.expectEqual(@as(?u32, 0xff0000ff), patch.color);
    try std.testing.expectEqual(@as(?u32, 0xffaabbcc), patch.background);
    try std.testing.expectEqual(@as(f32, 24), patch.size.?.resolve(16, 16));
}

test "compound and ancestor selectors participate in the responsive cascade" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try Document.parse(
        arena.allocator(),
        "<style>.label { color: blue }" ++
            "div.a > div.b .label.highlight { color: red !important; margin: 2px 1rem 4px }" ++
            "@media (width <= 800px) { @media (min-width: 400px) { #label { color: green !important } } }" ++
            "span { padding-left: 3px }" ++
            "</style><div class=a><div class=b><section><div class=b>" ++
            "<span id=label class='label highlight' style='color: purple; padding: 2px 5px'>Name</span></div></section></div></div>",
        false,
    );
    const id = doc.find("label").?;
    const wide = doc.cascade(id, 1000);
    try std.testing.expectEqual(@as(?u32, 0xffff0000), wide.color);
    try std.testing.expectEqual(@as(?u32, 0xffff0000), doc.cascade(id, 399).color);
    try std.testing.expectEqual(@as(?u32, 0xff008000), doc.cascade(id, 800).color);
    const margin = wide.margins(12, 1000, 0);
    try std.testing.expectEqual(css.Sides{ .top = 2, .right = 16, .bottom = 4, .left = 16 }, margin);
    try std.testing.expectEqual(@as(f32, 5), wide.padding(12, 1000, 0).left);
}

test "DOM queries share CSS attribute matching, preserve tree order and stay scoped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const doc = try Document.parse(alloc,
        \\<style>[data-x='a, b > ]'] { display:none }</style>
        \\<main id='m'><a id='a' class='item link' data-x='a, b > ]'>A</a>
        \\<div><a id='b' href='/cats.jpg'>B</a></div></main><a id='other'></a>
    , false);
    const m = doc.find("m").?;
    const a = doc.find("a").?;
    const b = doc.find("b").?;
    try std.testing.expectEqual(css.Display.none, doc.cascade(a, 640).display.?);
    try std.testing.expectEqualSlices(NodeId, &.{ a, b }, try doc.query(alloc, m, .all, "#b, main > a.item[data-x='a, b > ]'], a"));
    try std.testing.expectEqualSlices(NodeId, &.{a}, try doc.query(alloc, m, .first, "[class~=link]"));
    try std.testing.expectEqualSlices(NodeId, &.{b}, try doc.query(alloc, b, .matches, "div > a[href^='/'][href$='.jpg'][href*=cat]"));
    try std.testing.expectEqualSlices(NodeId, &.{m}, try doc.query(alloc, b, .closest, "main"));
    try std.testing.expectEqualSlices(NodeId, &.{}, try doc.query(alloc, m, .all, "#m, #other"));
    for ([_][]const u8{ "", "a,", "a > ", "a, [", "[id=]", "[data-x='oops]" }) |bad|
        try std.testing.expectError(error.InvalidSelector, doc.query(alloc, m, .all, bad));
}

test "sequential links use HTML rel tokens, document order and the first base href" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const url = "https://books.example/volume/one.html";
    var doc = try Document.parse(arena.allocator(),
        \\<template><base href="/no/"><link rel=next href="ignored"></template>
        \\<base target=_self><base href="../read/"><base href="/wrong/">
        \\<meta rel="next" href="bad">
        \\<form rel="next" action="form" href="bad"></form>
        \\<link rel="next" href="javascript:alert(1)">
        \\<link rel="not-next" href="not-a-token">
        \\<link rel="alternate&#x09;NeXt" href="?cursor=AA%2BB&amp;lang=fr">
        \\<area rel="NOFOLLOW PREVIOUS" href="intro">
        \\<a rel="next" href="later">Later</a>
    , false);
    try doc.freezeBase(url, "");
    const next = (try doc.sequenceTarget(std.testing.allocator, url, true)).?;
    defer std.testing.allocator.free(next);
    try std.testing.expectEqualStrings("https://books.example/read/?cursor=AA%2BB&lang=fr", next);
    const prev = (try doc.sequenceTarget(std.testing.allocator, url, false)).?;
    defer std.testing.allocator.free(prev);
    try std.testing.expectEqualStrings("https://books.example/read/intro", prev);
}

test "invalid, empty and policy-restricted bases cannot be replaced by a later base" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const url = "https://books.example/volume/one";
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "<base href=''>", "", url },
        .{ "<base href='javascript:alert(1)'>", "", url },
        .{ "<base href='/books/'>", "BASE-URI 'none'", url },
        .{ "<base href='/books/'>", "base-uri 'self'", "https://books.example/books/" },
        .{ "<base href='https://other.example/'>", "base-uri 'self'", url },
        .{ "<base href='https://other.example/'>", "", "https://other.example/" },
        .{ "<meta http-equiv='Content-Security-Policy'><base href='/alt/'>", "", url },
    }) |case| {
        const markup = try std.mem.concat(arena.allocator(), u8, &.{ case[0], "<base href='/later/'>" });
        var doc = try Document.parse(arena.allocator(), markup, false);
        try doc.freezeBase(url, case[1]);
        try std.testing.expectEqualStrings(case[2], doc.base_url orelse url);
    }
}

test "unmarked page links do not imply sequential navigation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try Document.parse(arena.allocator(), "<a href='?start=20'>Next</a><a rel=previously href='?start=0'>Previous</a>", false);
    for ([_]bool{ true, false }) |forward|
        try std.testing.expect((try doc.sequenceTarget(std.testing.allocator, "https://books.example/", forward)) == null);
}

test "escaped selectors and layered declarations use document order, including late external styles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = try Document.parse(a,
        \\<html><link rel=stylesheet href=/base.css><style>
        \\@layer theme {
        \\  .u\:font-\[\'name\'\] {font-size:2rem}
        \\  .u\:hidden {visibility:hidden;position:absolute}
        \\  #test {color:blue;display:flex!important; height:10px}
        \\}
        \\@layer reset { #test {color:red;display:block!important} }
        \\div {height:20px}
        \\</style><div id=test class="u:hidden"></div></html>
    , false);
    const id = doc.find("test").?;
    var cache: StyleCache = .{};
    doc.style_cache = &cache;
    try std.testing.expectEqual(@as(?u32, 0xffff0000), doc.cascade(id, 400).color);
    try doc.setStylesheet(doc.styles.items[0], "@layer reset, theme;");
    const style = doc.cascade(id, 400);
    try std.testing.expect(style.suppressed());
    try std.testing.expectEqual(css.Display.block, style.display.?);
    try std.testing.expectEqual(@as(?u32, 0xff0000ff), style.color);
    try std.testing.expectEqual(@as(f32, 20), style.height.?.value);
}

test "dimension variables use the nearest declaration with matching case and viewport" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var doc = try Document.parse(arena.allocator(),
        \\<html><style>:root{--size:10px} @media (width >= 600px) { section{--size:30px} }
        \\div{width:var(--size);height:calc(var(--size) * 2)}</style>
        \\<section style="--Size:50px"><div id=box></div></section></html>
    , false);
    var cache: StyleCache = .{};
    doc.style_cache = &cache;
    const box = doc.find("box").?;
    try std.testing.expectEqual(@as(f32, 10), doc.cascade(box, 500).width.?.value);
    try std.testing.expectEqual(@as(f32, 60), doc.cascade(box, 600).height.?.value);
}

test "font size aliases resolve at their defining element and cycles terminate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try Document.parse(arena.allocator(),
        \\<style>.small{--size:var(--compact);--compact:.75rem} span{--compact:3rem;font-size:var(--size)}
        \\#cyclic{--a:var(--b);--b:var(--a);font-size:var(--a)}</style>
        \\<div class=small><span id=caption>Caption</span><span id=cyclic>Bad</span></div>
    , false);
    try std.testing.expectEqual(@as(f32, 12), doc.cascade(doc.find("caption").?, 320).size.?.resolve(16, 16));
    try std.testing.expect(doc.cascade(doc.find("cyclic").?, 320).size == null);
}

test "custom properties resolve across shorthands, functions and logical edges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try Document.parse(arena.allocator(),
        \\<html><style>
        \\:root { --rgb: 12, 34, 56; --gap: .25rem; --lh: calc(1.5 / 1.25); --edge: 2px solid rgba(var(--rgb), .5); }
        \\section { --indent: calc(var(--gap) * 3); --accent: teal !important; --accent: red }
        \\#card { padding: var(--indent) var(--gap); padding-right: 8px;
        \\  margin-inline: auto var(--indent); margin-block-start: var(--gap);
        \\  border: var(--edge); background-color: VAR(--missing, var(--accent));
        \\  color: var(--ink, rgb(4, 5, 6)); line-height: var(--lh);
        \\  gap: var(--gap) calc(5 * var(--gap)); font-family: var(--font, "A;B", serif) }
        \\</style><section><div id=card style="--gap:2px; padding-inline-start: 1px"></div></section></html>
    , false);
    const style = doc.cascade(doc.find("card").?, 800);
    try std.testing.expectEqual(css.Sides{ .top = 12, .right = 8, .bottom = 12, .left = 1 }, style.padding(16, 800, 0));
    try std.testing.expectEqual(css.Sides{ .top = 2, .right = 12, .bottom = 0, .left = 0 }, style.margins(16, 800, 0));
    try std.testing.expect(style.margin_left.?.unit == .auto);
    try std.testing.expectEqual(@as(u32, 0x800c2238), style.border_color.?);
    try std.testing.expectEqual(@as(f32, 2), style.border_width.?.value);
    try std.testing.expectEqual(@as(u32, 0xff008080), style.background.?);
    try std.testing.expectEqual(@as(u32, 0xff040506), style.color.?);
    try std.testing.expectEqual(@as(f32, 10), style.column_gap.?.value);
    try std.testing.expectEqual(@as(f32, 2), style.row_gap.?.value);
    try std.testing.expectEqual(@as(f32, 1.2), style.line_height.?.multiple);
    try std.testing.expectEqual(css.Family.serif, style.family.?);
}

test "invalid substitutions do not bring back losing declarations or join separate tokens" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try Document.parse(arena.allocator(),
        \\<style>div { --a:var(--b, red); --b:var(--a); --n:42; --bad:var(--missing);
        \\  background:var(--a, green); width:var(--n)px; height:10px; height:var(--bad);
        \\  padding-left:5px!important; padding:var(--bad); color:red; color:var(--n,blue);
        \\  border:var(--missing, 3px solid rgb(1 2 3 / 50%)) !important; border-width:4px }
        \\</style><div id=box></div>
    , false);
    const style = doc.cascade(doc.find("box").?, 320);
    try std.testing.expectEqual(@as(u32, 0xff008000), style.background.?);
    try std.testing.expect(style.width == null and style.height == null and style.color == null);
    try std.testing.expectEqual(@as(f32, 5), style.padding_left.?.value);
    try std.testing.expectEqual(@as(f32, 3), style.border_width.?.value);
    try std.testing.expectEqual(@as(u32, 0x80010203), style.border_color.?);
}

test "custom property cache follows late stylesheets and viewport changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var doc = try Document.parse(arena.allocator(),
        \\<html><link rel=stylesheet href=/theme.css>
        \\<style>div { color:var(--theme,red); flex-basis:var(--w,2vw); line-height:var(--h,3vw) }</style>
        \\<div id=item></div></html>
    , false);
    var cache: StyleCache = .{};
    doc.style_cache = &cache;
    const item = doc.find("item").?;
    try std.testing.expectEqual(@as(u32, 0xffff0000), doc.cascade(item, 400).color.?);
    try doc.setStylesheet(doc.styles.items[0], ":root{--theme:blue}@media(min-width:600px){:root{--theme:green}}");
    try std.testing.expectEqual(@as(u32, 0xff0000ff), doc.cascade(item, 400).color.?);
    const wide = doc.cascade(item, 800);
    try std.testing.expectEqual(@as(u32, 0xff008000), wide.color.?);
    try std.testing.expectEqual(@as(f32, 16), wide.basis.?.length.value);
    try std.testing.expectEqual(@as(f32, 24), wide.line_height.?.length.value);
}

test "screen width conjunctions and layered rules override table hints" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try Document.parse(arena.allocator(),
        \\<style>@layer theme { td {background:#abc;font-size:9pt;line-height:12pt} }
        \\@media only screen
        \\ and (min-width : 300px) and (max-width : 750px) { table {width:100%} }
        \\@media (min-width:2vw) {table{width:10%}}</style>
        \\<table id=list width="85%"><tr><td colspan="0" bgcolor=red id=one>Size</td>
        \\<td id=last colspan="9999999999"></td></tr></table>
    , false);
    const list = doc.find("list").?;
    for ([_]f32{ 299, 300, 390, 750, 751 }) |width| {
        const w = doc.cascade(list, width).width.?;
        try std.testing.expect(w.unit == .percent);
        try std.testing.expectEqual(@as(f32, if (width >= 300 and width <= 750) 100 else 85), w.value);
    }
    const cell = doc.find("one").?;
    const style = doc.cascade(cell, 390);
    try std.testing.expectEqual(@as(u32, 0xffaabbcc), style.background.?);
    try std.testing.expectEqual(@as(f32, 12), style.size.?.value);
    try std.testing.expectEqual(@as(f32, 16), style.line_height.?.length.value);
    try std.testing.expectEqual(@as(usize, 1), doc.get(cell).columnSpan());
    try std.testing.expectEqual(@as(usize, 1000), doc.get(doc.find("last").?).columnSpan());
}

test "standalone vector images only accept inert filled paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const input = "<svg viewBox='0 0 16 12'><path fill='#123' d='M0 0L8 8L16 0Z'/></svg>";
    const vector = (try vectorImage(a, input)).?;
    try std.testing.expectEqual(@as(f32, 16), vector.width);
    try std.testing.expectEqual(@as(f32, 12), vector.height);
    try std.testing.expectEqual(@as(u32, 0xff112233), vector.shapes[0].fill);
    try std.testing.expect(try vectorImage(a, "<svg viewBox='0 0 1 1'><script>run()</script></svg>") == null);
    try std.testing.expect(try vectorImage(a, "<svg viewBox='0 0 1 1'><image href='remote.png'/></svg>") == null);
}

test "escaped braces preserve following responsive rules, compound alternatives and sibling selectors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cache: StyleCache = .{};
    var doc = try Document.parse(a,
        \\<style>@layer utility {
        \\ .literal\{mark\} {color:red}
        \\ @media (min-width:400px) {
        \\ .group:not(.group .group) {width:120px}
        \\ .group > b + i {color:blue}
        \\ .group ~ div {--fluid:clamp(1rem, calc(1rem + (100vw - 400px) / 20), 2rem);font-size:var(--fluid)}
        \\ :where(#fluid, .unused){color:green}
        \\ div {color:red}
        \\ }}</style><body><div class=group id=outer><b>B</b> <i id=after>I</i><div class=group id=inner></div></div>
        \\ <span></span><div id=fluid></div></body>
    , false);
    doc.style_cache = &cache;
    try std.testing.expectEqual(@as(f32, 120), doc.cascade(doc.find("outer").?, 800).width.?.value);
    try std.testing.expect(doc.cascade(doc.find("inner").?, 800).width == null);
    try std.testing.expectEqual(@as(u32, 0xff0000ff), doc.cascade(doc.find("after").?, 800).color.?);
    const id = doc.find("fluid").?;
    try std.testing.expectEqual(@as(u32, 0xffff0000), doc.cascade(id, 800).color.?);
    try std.testing.expectEqual(@as(f32, 32), doc.cascade(id, 800).size.?.value);
    try std.testing.expectEqual(@as(f32, 21), doc.cascade(id, 500).size.?.value);
    try std.testing.expect(doc.cascade(id, 390).size == null);
}
