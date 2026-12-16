const std = @import("std");
const parser = @import("parser.zig");
const html = @import("document.zig");
const nav = @import("../net/navigation.zig");

const Allocator = std.mem.Allocator;
const NodeId = html.NodeId;
const spaces = " \t\r\n\x0c";
pub const max_value_bytes = 64 * 1024;
pub const max_body_bytes = 256 * 1024;

pub fn owner(doc: *const html.Document, id: NodeId) ?NodeId {
    const control = doc.get(id).control orelse return null;
    if (control.owner) |name| {
        const target = doc.find(name) orelse return null;
        return if (doc.get(target).form != null) target else null;
    }
    var parent = doc.get(id).parent;
    while (parent) |index| : (parent = doc.get(index).parent) {
        if (doc.get(index).form != null) return index;
    }
    return null;
}

pub fn disabled(doc: *const html.Document, id: NodeId) bool {
    if (doc.get(id).disabled) return true;
    const option = doc.get(id).tag == .option;
    var branch = id;
    while (doc.get(branch).parent) |index| : (branch = index) {
        const parent = doc.get(index);
        if ((parent.tag == .optgroup or parent.tag == .select) and parent.disabled and option) return true;
        if (parent.tag == .fieldset and parent.disabled) {
            var child = parent.first;
            while (child) |child_id| : (child = doc.get(child_id).next) {
                if (doc.get(child_id).tag == .legend) break;
            }
            if (child != branch) return true;
        }
    }
    return false;
}

pub fn labeledControl(doc: *const html.Document, id: NodeId) ?NodeId {
    const label = doc.get(id);
    if (label.tag != .label) return null;
    if (label.label_for) |name| {
        const target = doc.find(name) orelse return null;
        const control = doc.get(target).control orelse return null;
        return if (control.kind != .hidden) target else null;
    }
    for (doc.controls.items) |candidate| {
        if (doc.get(candidate).control.?.kind == .hidden or candidate <= id) continue;
        var parent = doc.get(candidate).parent;
        while (parent) |ancestor| : (parent = doc.get(ancestor).parent) {
            if (ancestor == id) return candidate;
            if (ancestor < id) break;
        }
    }
    return null;
}

pub fn optionsFor(doc: *const html.Document, id: NodeId) OptionIterator {
    return .{ .doc = doc, .cursor = doc.get(id).first };
}

pub const OptionIterator = struct {
    doc: *const html.Document,
    cursor: ?NodeId,
    after_group: ?NodeId = null,

    pub fn next(self: *OptionIterator) ?NodeId {
        while (true) {
            const id = self.cursor orelse {
                self.cursor = self.after_group orelse return null;
                self.after_group = null;
                continue;
            };
            const node = self.doc.get(id);
            self.cursor = node.next;
            if (node.tag == .option) return id;
            if (node.tag == .optgroup) {
                self.after_group = node.next;
                self.cursor = node.first;
            }
        }
    }
};

pub fn selected(doc: *const html.Document, id: NodeId) ?NodeId {
    if (doc.get(id).control.?.selection) |choice| return choice;
    var options = optionsFor(doc, id);
    var first: ?NodeId = null;
    var explicitly_selected: ?NodeId = null;
    while (options.next()) |choice| {
        if (first == null and !disabled(doc, choice)) first = choice;
        if (doc.get(choice).option.?.selected) explicitly_selected = choice;
    }
    return explicitly_selected orelse first;
}

pub fn optionText(doc: *const html.Document, allocator: Allocator, id: NodeId, purpose: enum { label, value }) ![]u8 {
    const option = doc.get(id).option.?;
    if (if (purpose == .label) option.label else option.value) |text| return allocator.dupe(u8, text);
    const original = try doc.textContent(allocator, id);
    defer allocator.free(original);
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    var tokens = std.mem.tokenizeAny(u8, original, spaces);
    while (tokens.next()) |token| {
        if (result.items.len != 0) try result.append(allocator, ' ');
        try result.appendSlice(allocator, token);
    }
    return result.toOwnedSlice(allocator);
}

pub fn buttonText(doc: *const html.Document, allocator: Allocator, id: NodeId, viewport: f32) ![]u8 {
    const node = doc.get(id);
    const control = node.control.?;
    if (node.tag == .button) {
        // A button is labeled by its contents. The value attribute belongs
        // to form submission, and an icon-only button has no text to paint.
        return doc.contentText(allocator, id, viewport);
    } else if (control.initial_value) |value| {
        return allocator.dupe(u8, value);
    }
    return allocator.dupe(u8, switch (control.kind) {
        .submit => "Submit",
        .reset => "Reset",
        else => "",
    });
}

pub fn edit(control: *html.Control, allocator: Allocator, data: []const u8) !void {
    if (!control.kind.editable() or control.read_only or data.len > max_value_bytes or
        !std.unicode.utf8ValidateSlice(data)) return;
    const value = try allocator.dupe(u8, data);
    if (control.edited_value) |old| allocator.free(old);
    control.edited_value = value;
}

const RadioGroup = struct {
    form: ?NodeId,
    name: []const u8,
};

const RadioGroups = std.HashMapUnmanaged(RadioGroup, void, struct {
    pub fn hash(_: @This(), group: RadioGroup) u64 {
        var state = std.hash.Wyhash.init(0);
        const id = group.form orelse std.math.maxInt(NodeId);
        state.update(std.mem.asBytes(&id));
        state.update(group.name);
        return state.final();
    }

    pub fn eql(_: @This(), left: RadioGroup, right: RadioGroup) bool {
        return left.form == right.form and std.mem.eql(u8, left.name, right.name);
    }
}, std.hash_map.default_max_load_percentage);

pub fn normalizeRadios(doc: *const html.Document, allocator: Allocator) !void {
    var groups: RadioGroups = .empty;
    defer groups.deinit(allocator);
    var remaining = doc.controls.items.len;
    while (remaining > 0) {
        remaining -= 1;
        const id = doc.controls.items[remaining];
        const field = doc.get(id).control.?;
        if (field.kind != .radio or !field.checked or field.name.len == 0) continue;
        const group = try groups.getOrPut(allocator, .{ .form = owner(doc, id), .name = field.name });
        if (group.found_existing) field.checked = false;
    }
}

pub fn setRadio(doc: *const html.Document, id: NodeId) void {
    const target = doc.get(id).control.?;
    target.checked = true;
    if (target.name.len == 0) return;
    const form = owner(doc, id);
    for (doc.controls.items) |candidate| {
        if (candidate == id) continue;
        const field = doc.get(candidate).control.?;
        if (field.kind == .radio and field.checked and std.mem.eql(u8, target.name, field.name) and owner(doc, candidate) == form)
            field.checked = false;
    }
}

pub fn reset(doc: *const html.Document, allocator: Allocator, form: NodeId) !void {
    for (doc.controls.items) |id| {
        if (owner(doc, id) != form) continue;
        const control = doc.get(id).control.?;
        if (control.edited_value) |text| allocator.free(text);
        control.edited_value = null;
        control.selection = null;
        control.checked = control.initial_checked;
    }
    try normalizeRadios(doc, allocator);
}

pub fn implicitSubmitter(doc: *const html.Document, form: NodeId) !?NodeId {
    var blockers: usize = 0;
    for (doc.controls.items) |id| {
        if (owner(doc, id) != form) continue;
        const kind = doc.get(id).control.?.kind;
        if (kind == .submit) return if (disabled(doc, id)) error.SubmitterDisabled else id;
        if ((kind == .text or kind == .password) and !disabled(doc, id)) blockers += 1;
    }
    if (blockers > 1) return error.NoImplicitSubmitter;
    return null;
}

pub fn missingRequired(doc: *const html.Document, form: NodeId, submitter: ?NodeId) ?NodeId {
    if (doc.get(form).form.?.no_validate) return null;
    if (submitter) |id| if (doc.get(id).control.?.no_validate) return null;
    for (doc.controls.items) |id| {
        const field = doc.get(id).control.?;
        if (!field.required or field.read_only or disabled(doc, id) or owner(doc, id) != form) continue;
        switch (field.kind) {
            .text, .password, .multiline => if (field.value().len == 0) return id,
            .checkbox => if (!field.checked) return id,
            .radio => {
                if (field.checked) continue;
                if (field.name.len == 0) return id;
                const checked = for (doc.controls.items) |candidate| {
                    const other = doc.get(candidate).control.?;
                    if (other.kind == .radio and other.checked and std.mem.eql(u8, other.name, field.name) and
                        owner(doc, candidate) == form) break true;
                } else false;
                if (!checked) return id;
            },
            .select => {
                const choice = selected(doc, id) orelse return id;
                const node = doc.get(choice);
                if (disabled(doc, choice) or (node.option.?.value != null and node.option.?.value.?.len == 0)) return id;
            },
            else => {},
        }
    }
    return null;
}

pub const Request = struct {
    url: []u8,
    body: ?[]u8,

    pub fn deinit(self: Request, allocator: Allocator) void {
        allocator.free(self.url);
        if (self.body) |body| allocator.free(body);
    }
};

pub fn request(allocator: Allocator, doc: *const html.Document, base: []const u8, form_id: NodeId, submitter: ?NodeId) !Request {
    const form = doc.get(form_id).form.?;
    const button = if (submitter) |id| doc.get(id).control else null;
    if (button != null and button.?.kind != .submit) return error.InvalidSubmitter;
    const override_action = if (button) |field| field.action else null;
    const action = std.mem.trim(u8, override_action orelse form.action, spaces);
    const method = (if (button) |field| field.method else null) orelse form.method;
    if (method == .dialog) return error.UnsupportedMethod;
    const encoding = (if (button) |field| field.encoding else null) orelse form.encoding;
    if (method == .post and encoding.len > 0 and !std.ascii.eqlIgnoreCase(encoding, "application/x-www-form-urlencoded"))
        return error.UnsupportedEncoding;

    const target = if (action.len != 0)
        try nav.resolve(allocator, doc.base_url orelse base, action)
    else empty: {
        _ = try nav.checked(base);
        break :empty try allocator.dupe(u8, base);
    };
    defer allocator.free(target);

    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(allocator);
    for (doc.controls.items) |id| {
        const field = doc.get(id).control.?;
        if (field.name.len == 0 or disabled(doc, id) or owner(doc, id) != form_id) continue;
        switch (field.kind) {
            .unsupported, .reset, .button => continue,
            .checkbox, .radio => if (!field.checked) continue,
            .submit => if (submitter != id) continue,
            .select => {
                const choice = selected(doc, id) orelse continue;
                if (disabled(doc, choice)) continue;
                const text = try optionText(doc, allocator, choice, .value);
                defer allocator.free(text);
                try appendPair(allocator, &encoded, field.name, text);
                continue;
            },
            else => {},
        }
        const value = if (field.kind == .hidden and std.mem.eql(u8, field.name, "_charset_")) "UTF-8" else field.value();
        try appendPair(allocator, &encoded, field.name, value);
    }
    if (method == .post) {
        const url = try allocator.dupe(u8, target);
        errdefer allocator.free(url);
        return .{ .url = url, .body = try encoded.toOwnedSlice(allocator) };
    }

    const path_and_query = nav.withoutFragment(target);
    const path = path_and_query[0 .. std.mem.indexOfScalar(u8, path_and_query, '?') orelse path_and_query.len];
    const fragment = target[path_and_query.len..];
    const url = if (encoded.items.len == 0)
        try std.mem.concat(allocator, u8, &.{ path, fragment })
    else
        try std.mem.concat(allocator, u8, &.{ path, "?", encoded.items, fragment });
    errdefer allocator.free(url);
    if (url.len > nav.max_url) return error.FormTooLarge;
    return .{ .url = url, .body = null };
}

fn appendPair(allocator: Allocator, output: *std.ArrayList(u8), name: []const u8, value: []const u8) !void {
    if (output.items.len != 0) try appendBounded(allocator, output, "&");
    try encode(allocator, output, name);
    try appendBounded(allocator, output, "=");
    try encode(allocator, output, value);
}

fn appendBounded(allocator: Allocator, output: *std.ArrayList(u8), bytes: []const u8) !void {
    if (bytes.len > max_body_bytes - output.items.len) return error.FormTooLarge;
    try output.appendSlice(allocator, bytes);
}

fn encode(allocator: Allocator, output: *std.ArrayList(u8), value: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (value, 0..) |byte, index| {
        switch (byte) {
            'A'...'Z', 'a'...'z', '0'...'9', '*', '-', '.', '_' => try appendBounded(allocator, output, &.{byte}),
            ' ' => try appendBounded(allocator, output, "+"),
            '\r' => try appendBounded(allocator, output, "%0D%0A"),
            '\n' => if (index == 0 or value[index - 1] != '\r') try appendBounded(allocator, output, "%0D%0A"),
            else => try appendBounded(allocator, output, &.{ '%', hex[byte >> 4], hex[byte & 15] }),
        }
    }
}

test "GET serializes successful controls in document order and replaces the action query" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const doc = try parser.parse(
        arena.allocator(),
        "<form id=s action='/search?old=yes#results'><input type=hidden name=lang value=en>" ++
            "<input id=query name=q required><input type=checkbox name=omit><input type=checkbox name=yes checked>" ++
            "<fieldset disabled><legend><input name=keep value=one></legend><input name=skip value=two></fieldset>" ++
            "<select name=sort><option>a<option selected value=recent>Recent</select>" ++
            "<button id=go name=mode value='go!'>Go</button><button name=skip value=other>Other</button>" ++
            "</form><input form=s name=outside value=café>",
        false,
    );
    const form = doc.find("s").?;
    const field = doc.find("query").?;
    try std.testing.expectEqual(field, missingRequired(&doc, form, null).?);
    try edit(doc.get(field).control.?, a, "zig & C++");
    defer a.free(doc.get(field).control.?.edited_value.?);
    try std.testing.expect(missingRequired(&doc, form, null) == null);
    const submission = try request(a, &doc, "https://example.org/a", form, doc.find("go"));
    defer submission.deinit(a);
    try std.testing.expect(submission.body == null);
    try std.testing.expectEqualStrings("https://example.org/search?lang=en&q=zig+%26+C%2B%2B&yes=on&keep=one&sort=recent&mode=go%21&outside=caf%C3%A9#results", submission.url);
}

test "POST honors submit overrides and preserves text area line breaks" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const doc = try parser.parse(
        arena.allocator(),
        "<form id=f><textarea name=notes>\nLine 1\nLine &amp; 2</textarea>" ++
            "<input type=password name=key value=abc><input type=submit id=send formaction=save formmethod=post></form>",
        false,
    );
    const submission = try request(a, &doc, "https://example.org/forms/index", doc.find("f").?, doc.find("send"));
    defer submission.deinit(a);
    try std.testing.expectEqualStrings("https://example.org/forms/save", submission.url);
    try std.testing.expectEqualStrings("notes=Line+1%0D%0ALine+%26+2&key=abc", submission.body.?);
}

test "radio groups and selects restore their initial values on reset" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const doc = try parser.parse(arena.allocator(), "<form id=f><label for=other>Pick other</label><input id=first type=radio name=group checked>" ++
        "<input id=other type=radio name=group checked><input id=check type=checkbox checked>" ++
        "<input id=text name=q value=initial><select id=menu name=menu>" ++
        "<optgroup disabled><option id=disabled>Excluded</optgroup><option id=original selected>Original<option id=new>New" ++
        "</select></form>", false);
    const first = doc.find("first").?;
    const other = doc.find("other").?;
    const menu = doc.find("menu").?;
    const check = doc.get(doc.find("check").?).control.?;
    const text = doc.get(doc.find("text").?).control.?;
    try normalizeRadios(&doc, a);
    try std.testing.expect(!doc.get(first).control.?.checked);
    try std.testing.expect(doc.get(other).control.?.checked);
    try std.testing.expect(disabled(&doc, doc.find("disabled").?));
    setRadio(&doc, first);
    check.checked = false;
    try edit(text, a, "edited");
    doc.get(menu).control.?.selection = doc.find("new").?;
    try std.testing.expect(!doc.get(other).control.?.checked);
    try std.testing.expectEqual(doc.find("new"), selected(&doc, menu));
    try reset(&doc, a, doc.find("f").?);
    try std.testing.expectEqual(doc.find("original"), selected(&doc, menu));
    try std.testing.expect(doc.get(other).control.?.checked and check.checked);
    try std.testing.expectEqualStrings("initial", text.value());
}

test "relative form action uses base href and missing action uses the document URL" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const url = "https://books.example/chapters/list?original";
    var doc = try parser.parse(arena.allocator(), "<base href='../index/'><form id=explicit action=find><input name=q value=novels></form>" ++
        "<form id=implicit><input name=q value=poems></form>", false);
    try doc.freezeBase(url, "");
    const a = std.testing.allocator;
    const first = try request(a, &doc, url, doc.find("explicit").?, null);
    defer first.deinit(a);
    try std.testing.expectEqualStrings("https://books.example/index/find?q=novels", first.url);
    const second = try request(a, &doc, url, doc.find("implicit").?, null);
    defer second.deinit(a);
    try std.testing.expectEqualStrings("https://books.example/chapters/list?q=poems", second.url);
}

test "button labels distinguish contents, missing values and explicit empty values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parser.parse(arena.allocator(),
        \\<button value=sent></button><button value=x>  Look <strong>up</strong>  </button>
        \\<button aria-label=Search><svg viewBox="0 0 1 1"><title>Search</title><path d="M0 0"/></svg></button>
        \\<input type=submit><input type=submit value=""><input type=reset><input type=button>
    , false);
    const labels = [_][]const u8{ "", "Look up", "", "Submit", "", "Reset", "" };
    try std.testing.expectEqual(labels.len, doc.controls.items.len);
    for (doc.controls.items, labels) |id, expected| {
        const label = try buttonText(&doc, std.testing.allocator, id, 800);
        defer std.testing.allocator.free(label);
        try std.testing.expectEqualStrings(expected, label);
    }
}

test "button labels follow CSS visibility without changing the DOM text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try parser.parse(a,
        \\<style>.extra{display:none}@media (min-width:600px){.extra{display:inline}}</style>
        \\<button>Read<span class=extra> more</span><span style="visibility:hidden"> tooltip</span></button>
    , false);
    const id = doc.controls.items[0];
    try std.testing.expectEqualStrings("Read", try buttonText(&doc, a, id, 390));
    try std.testing.expectEqualStrings("Read more", try buttonText(&doc, a, id, 800));
    try std.testing.expectEqualStrings("Read more tooltip", try doc.textContent(a, id));
}
