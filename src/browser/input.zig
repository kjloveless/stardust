const std = @import("std");
const html = @import("../document.zig");
const nav = @import("../navigation.zig");
const forms = @import("../forms.zig");
const allocator = std.heap.c_allocator;
const Rect = @import("../layout.zig").Rect;
const Page = @import("../page.zig").Page;
const paint = @import("../paint.zig");
const NodeId = html.NodeId;
const Browser = @import("../browser.zig").Browser;
const scripts = @import("scripts.zig");
const demo_url = @import("../browser.zig").demo_url;

extern fn platform_form_open(u32, paint.Editor, c_int, [*:0]const u8, [*:0]const u8, bool) void;
extern fn platform_form_position(paint.Editor) void;
extern fn platform_form_close() void;
extern fn platform_form_page_focus() void;
extern fn platform_form_reveal(Rect) void;
extern fn platform_form_choose(Rect, [*]const FormChoice, usize) u32;
const FormChoice = extern struct { title: [*:0]const u8, disabled: bool };

pub fn reposition(self: *Browser, page: *Page) void {
    if (self.focused_field) |id| {
        if (paint.editor(&page.layout, &page.doc, self.width, id)) |editor| {
            platform_form_position(editor);
        } else if (page.layout.fieldRect(id) == null) {
            blurField(self);
        }
    }
}

pub fn blurField(self: *Browser) void {
    const id = self.focused_field orelse return;
    self.focused_field = null;
    if (self.page) |page| {
        if (page.doc.get(id).control.?.kind.editable()) platform_form_close();
        self.redraw(-1);
    }
}

fn focusField(self: *Browser, id: NodeId, reveal: bool) void {
    const page = self.page orelse return;
    const rect = page.layout.fieldRect(id) orelse return;
    if (reveal) platform_form_reveal(rect);
    if (self.focused_field == id) return;
    blurField(self);
    const field = page.doc.get(id).control.?;
    if (field.kind.editable()) {
        const value = allocator.dupeSentinel(u8, field.value(), 0) catch return;
        defer allocator.free(value);
        const hint = allocator.dupeSentinel(u8, field.placeholder, 0) catch return;
        defer allocator.free(hint);
        const kind: c_int = switch (field.kind) {
            .password => 2,
            .multiline => 3,
            else => 1,
        };
        const editor = paint.editor(&page.layout, &page.doc, self.width, id) orelse return;
        self.focused_field = id;
        platform_form_open(id, editor, kind, value, hint, field.read_only);
    } else {
        self.focused_field = id;
        platform_form_page_focus();
    }
    self.redraw(-1);
}

fn activateField(self: *Browser, id: NodeId, reveal: bool) void {
    const page = self.page orelse return;
    const field = page.doc.get(id).control.?;
    if (forms.disabled(&page.doc, id) or page.layout.fieldRect(id) == null) return;
    focusField(self, id, reveal);
    switch (field.kind) {
        .checkbox => field.checked = !field.checked,
        .radio => forms.setRadio(&page.doc, id),
        .select => chooseOption(self, page, id),
        .submit => if (forms.owner(&page.doc, id)) |form| submitForm(self, form, id),
        .reset => if (forms.owner(&page.doc, id)) |form| {
            forms.reset(&page.doc, allocator, form) catch self.state("Could not finish resetting the form.");
        },
        else => {},
    }
    if (self.page == page) self.redraw(-1);
}

fn chooseOption(self: *Browser, page: *Page, id: NodeId) void {
    const rect = page.layout.fieldRect(id) orelse return;
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const storage = scratch.allocator();
    var choices: std.ArrayList(FormChoice) = .empty;
    var ids: std.ArrayList(NodeId) = .empty;
    var options = forms.optionsFor(&page.doc, id);
    while (options.next()) |option| {
        const label = forms.optionText(&page.doc, storage, option, .label) catch return;
        const title = storage.dupeSentinel(u8, label, 0) catch return;
        choices.append(storage, .{ .title = title, .disabled = forms.disabled(&page.doc, option) }) catch return;
        ids.append(storage, option) catch return;
    }
    if (ids.items.len == 0) return;
    const generation = self.page_generation;
    const choice = platform_form_choose(rect, choices.items.ptr, choices.items.len);
    if (self.page_generation != generation or choice == 0 or choice > ids.items.len) return;
    const option = ids.items[choice - 1];
    if (!forms.disabled(&page.doc, option)) page.doc.get(id).control.?.selection = option;
}

fn submitForm(self: *Browser, form: NodeId, submitter: ?NodeId) void {
    const page = self.page orelse return;
    if (self.pending != null and self.pending.?.body != null) {
        self.state("A form submission is already in progress.");
        return;
    }
    if (forms.missingRequired(&page.doc, form, submitter)) |required| {
        focusField(self, required, true);
        self.state("Fill in the required field before submitting.");
        return;
    }
    const base = self.history.current() orelse page.url;
    const submission = forms.request(allocator, &page.doc, base, form, submitter) catch |err| {
        self.state(switch (err) {
            error.UnsupportedMethod => "This form uses an unsupported submission method.",
            error.UnsupportedEncoding => "This form requires an unsupported upload format.",
            error.FormTooLarge => "The form data exceeds Stardust’s submission size limit.",
            error.ExpectedHttpsUrl, error.InvalidUrl => "This form requires a valid HTTPS destination.",
            else => "Could not prepare the form submission.",
        });
        return;
    };
    defer submission.deinit(allocator);
    self.beginNavigation(submission.url, .visit, submission.body, .link);
}

pub fn resolveLink(self: *const Browser, page: *const Page, href: []const u8) ![]const u8 {
    const base = self.history.current() orelse page.url;
    if (std.mem.eql(u8, base, demo_url)) {
        _ = try nav.checked(href);
        return allocator.dupe(u8, href);
    }
    return nav.resolve(allocator, page.doc.base_url orelse base, href);
}

pub fn targetAt(self: *const Browser, x: f32, y: f32) ?NodeId {
    const page = self.page orelse return null;
    const id = page.layout.hit(x, y) orelse return null;
    if (page.doc.get(id).control != null and !forms.disabled(&page.doc, id)) return id;
    if (forms.labeledControl(&page.doc, id)) |field| {
        if (!forms.disabled(&page.doc, field) and page.layout.fieldRect(field) != null) return id;
    }
    if (page.doc.get(id).tag == .a and page.doc.get(id).getAttribute("href") != null) return id;
    if (page.handlesClick(id)) return id;
    return null;
}

pub fn click(self: *Browser, x: f32, y: f32) void {
    const id = targetAt(self, x, y) orelse {
        blurField(self);
        return;
    };
    const page = self.page.?;
    if (page.handlesClick(id)) {
        if (page.script_job == null) {
            scripts.dispatch(self, .click, id);
        } else if (page.script_clicks.items.len < 32) {
            page.script_clicks.append(allocator, id) catch {};
        }
    }
    const node = page.doc.get(id);
    if (node.control != null) {
        activateField(self, id, false);
        return;
    }
    if (forms.labeledControl(&page.doc, id)) |field| {
        activateField(self, field, true);
        return;
    }
    blurField(self);
    if (node.tag != .a or node.getAttribute("href") == null) return;
    const url = resolveLink(self, page, node.href) catch {
        self.state("This link requires an HTTPS address.");
        return;
    };
    defer allocator.free(url);
    self.beginNavigation(url, .visit, null, .link);
}

pub fn edit(self: *Browser, id: NodeId, text: []const u8) void {
    if (self.focused_field != id) return;
    const page = self.page orelse return;
    const control = page.doc.get(id).control.?;
    forms.edit(control, allocator, text) catch self.state("Could not store the form input.");
}

pub fn end(self: *Browser, id: u32) void {
    if (self.focused_field == id) blurField(self);
}

pub const Key = enum(c_int) { tab = 1, backtab = 2, enter = 3, escape = 4, space = 5 };

fn tab(self: *Browser, page: *Page, backward: bool) bool {
    const fields = page.layout.fields.items;
    if (fields.len == 0) return false;
    var next: usize = if (backward) fields.len - 1 else 0;
    if (self.focused_field) |id| {
        for (fields, 0..) |field, index| {
            if (field.node != id) continue;
            const at_edge = if (backward) index == 0 else index + 1 == fields.len;
            if (at_edge) {
                blurField(self);
                return false;
            }
            next = if (backward) index - 1 else index + 1;
            break;
        }
    }
    focusField(self, fields[next].node, true);
    return true;
}

pub fn keyDown(self: *Browser, key: Key) bool {
    const page = self.page orelse return false;
    if (key == .tab or key == .backtab) return tab(self, page, key == .backtab);
    const id = self.focused_field orelse return false;
    const field = page.doc.get(id).control.?;
    if (key == .escape) {
        blurField(self);
        platform_form_page_focus();
    } else if (!field.kind.editable()) {
        activateField(self, id, true);
    } else if (key == .enter and field.kind != .multiline) {
        const form = forms.owner(&page.doc, id) orelse return false;
        const submitter = forms.implicitSubmitter(&page.doc, form) catch return true;
        submitForm(self, form, submitter);
    } else return false;
    return true;
}
