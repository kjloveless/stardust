//! The document owns its nodes in insertion order. Store NodeIds across
//! append calls because growing the array can invalidate node pointers.
const std = @import("std");
const css = @import("../css/style.zig");
const sheets = @import("../css/sheet.zig");
const declarations = @import("../css/declarations.zig");
const selector_parser = @import("../css/selectors.zig");
const cascade_rules = @import("../css/cascade.zig");
const svg = @import("../images/svg.zig");
const nav = @import("../net/navigation.zig");
const Allocator = std.mem.Allocator;
const eql = std.ascii.eqlIgnoreCase;
const trim = @import("tokens.zig").trim;
const htmlSpace = @import("tokens.zig").htmlSpace;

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

    pub fn parse(value: []const u8) Method {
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

pub const Attribute = struct { name: []const u8, value: []const u8 };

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
    inline_style: declarations.Declarations = .{},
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
    sheet: sheets.Sheet = .{},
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
// Node IDs are dense. Keep a small slot per node and allocate the larger
// computed style only when needed. Reuse its storage across reflows.
pub const StyleCache = struct {
    const Slot = struct {
        style: ?*css.Style = null,
        valid: bool = false,
        container: ?f32 = null,
    };

    width: f32 = 0,
    slots: std.ArrayList(Slot) = .empty,
    variables: cascade_rules.VariableCache = .{},

    fn slot(self: *StyleCache, doc: *const Document, id: NodeId) !*Slot {
        if (self.slots.items.len < doc.nodes.items.len) {
            const added = doc.nodes.items.len - self.slots.items.len;
            @memset(try self.slots.addManyAsSlice(doc.allocator, added), .{});
        }
        return &self.slots.items[id];
    }

    fn clear(self: *StyleCache) void {
        for (self.slots.items) |*entry| entry.* = .{ .style = entry.style };
        self.variables.clear();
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

    // External sheets can arrive out of order. A named layer keeps the
    // order of its first appearance in the document.
    pub fn orderLayers(self: *Document) !void {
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

    pub fn setStylesheet(self: *Document, id: NodeId, source: []const u8) !void {
        try self.installStylesheet(id, try sheets.parse(self.allocator, source));
    }

    pub fn installStylesheet(self: *Document, id: NodeId, sheet: sheets.Sheet) !void {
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
        const selectors = try selector_parser.parseQuery(arena, text);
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
        return if (id < cache.slots.items.len) cache.slots.items[id].container else null;
    }

    // Intrinsic measurement can visit children before layout has established
    // their nearest query container. Discard those provisional results.
    pub fn setChildContainer(self: *const Document, id: NodeId, width: f32) !void {
        const cache = self.style_cache orelse return;
        var child = self.get(id).first;
        while (child) |key| : (child = self.get(key).next) {
            if (self.get(key).tag == .text) continue;
            const slot = try cache.slot(self, key);
            if (slot.container == width) continue;
            slot.container = width;
            slot.valid = false;
            cache.variables.invalidate(key);
        }
    }

    pub fn cascade(self: *const Document, id: NodeId, viewport: f32) css.Style {
        var slot: ?*StyleCache.Slot = null;
        if (self.style_cache) |cache| {
            if (cache.width != viewport) {
                cache.width = viewport;
                cache.clear();
            }
            slot = cache.slot(self, id) catch null;
            if (slot) |entry| if (entry.valid) return entry.style.?.*;
        }
        const node = self.get(id);
        var rules: cascade_rules.Cascade = .{};
        node.presentationalHints(&rules.style);
        if (node.hidden or (eql(node.name, "dialog") and node.getAttribute("open") == null)) rules.style.display = .none;
        cascade_rules.applyRules(self, id, viewport, &rules);
        const computed = rules.compute(self, id, viewport);
        if (slot) |entry| {
            if (entry.style == null) entry.style = self.allocator.create(css.Style) catch return computed;
            entry.style.?.* = computed;
            entry.valid = true;
        }
        return computed;
    }
};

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
