const std = @import("std");
const rendering = @import("layout.zig");
const parser = @import("../html/parser.zig");
const Layout = rendering.Layout;
const Font = rendering.Font;
const Command = rendering.Command;
const Rect = rendering.Rect;

const TestPage = struct {
    arena: std.heap.ArenaAllocator = std.heap.ArenaAllocator.init(std.testing.allocator),
    doc: @import("../html/document.zig").Document = undefined,
    metrics: rendering.Measure = measure,

    fn deinit(self: *TestPage) void {
        self.arena.deinit();
    }

    fn parse(self: *TestPage, source: []const u8) !void {
        self.doc = try parser.parse(self.arena.allocator(), source, false);
    }

    fn render(self: *TestPage, width: f32, source: []const u8) !Layout {
        try self.parse(source);
        return self.reflow(width);
    }

    fn reflow(self: *TestPage, width: f32) !Layout {
        return Layout.make(self.arena.allocator(), &self.doc, width, self.metrics);
    }

    fn narrowMeasure(text: []const u8, _: Font) f32 {
        return @as(f32, @floatFromInt(text.len)) * 7;
    }

    fn scaledMeasure(value: []const u8, font: Font) f32 {
        return @as(f32, @floatFromInt(value.len)) * font.size * 0.55;
    }

    fn findRect(layout: *const Layout, value: []const u8) ?Rect {
        return (findText(layout, value) orelse return null).rect;
    }

    fn measure(text: []const u8, _: Font) f32 {
        return @as(f32, @floatFromInt(text.len)) * 8;
    }

    fn findText(layout: *const Layout, value: []const u8) ?Command {
        for (layout.commands) |command|
            if (command.content == .text and std.mem.eql(u8, command.content.text.value, value)) return command;
        return null;
    }
};

test "shared layout wraps, records hit targets and resolves element anchors" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    try fixture.parse("<p id=top><a href=/next>hello lovely world</a></p>");
    // At 115px the first two words fit inside the default 8px margins.
    const wider = try fixture.reflow(115);
    try std.testing.expectEqual(wider.commands[0].rect.y, wider.commands[1].rect.y);
    const layout = try fixture.reflow(105);
    try std.testing.expectEqual(@as(usize, 3), layout.commands.len);
    try std.testing.expect(layout.commands[1].rect.y > layout.commands[0].rect.y);
    const hit = layout.hits[0];
    try std.testing.expectEqualStrings("/next", fixture.doc.get(layout.hit(hit.rect.x + 1, hit.rect.y + 1).?).href);
    try std.testing.expect(layout.anchors.contains(fixture.doc.find("top").?));
}

test "documents can exceed the former node and nesting limits" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const allocator = fixture.arena.allocator();
    var source: std.ArrayList(u8) = .empty;
    const depth = 50_000;
    for (0..depth) |_| try source.appendSlice(allocator, "<DiV>");
    try source.appendSlice(allocator, "<span id=deep>Inside</span>");
    for (0..depth) |_| try source.appendSlice(allocator, "</dIv>");
    try source.appendSlice(allocator, "<p id=after>After</p>");

    try fixture.parse(source.items);
    try std.testing.expect(fixture.doc.nodes.items.len > depth);
    try std.testing.expectEqualStrings("InsideAfter", try fixture.doc.textContent(allocator, 0));
    const first = fixture.doc.get(0).first.?;
    try std.testing.expectEqual(fixture.doc.find("after"), fixture.doc.get(first).next);

    const layout = try fixture.reflow(800);
    try std.testing.expectEqual(@as(usize, 2), layout.commands.len);
    try std.testing.expectEqualStrings("Inside", layout.commands[0].content.text.value);
    try std.testing.expectEqualStrings("After", layout.commands[1].content.text.value);
    try std.testing.expect(layout.anchors.contains(fixture.doc.find("deep").?));
    try std.testing.expect(layout.commands[0].rect.y < layout.commands[1].rect.y);
}

test "registry tables keep column positions and wrapped rows across window widths" {
    var fixture: TestPage = .{ .metrics = TestPage.narrowMeasure };
    defer fixture.deinit();
    const source =
        "<noscript><p>JavaScript is disabled.</p></noscript>" ++
        "<table><thead><tr><th>TLD<th>Status<th>Type<th>Manager<th>Script<th>System<th>Sort" ++
        "<tbody><tr><td><a href='/domains/root/db/example'>.example</a><td>Active<td>Generic" ++
        "<td>The registry operator has a deliberately long name in this fixture that wraps on narrow windows" ++
        "<td>Latn<td>Latin<td>en_example" ++
        "<tr><td>.next<td>Retired<td>Generic<td><td>Latn<td>Latin<td>en_next</table><p>Footer";
    try fixture.parse(source);
    const lookup = struct {
        fn run(layout: *const Layout, word: []const u8) ?Command {
            // Verify the entire label even when it spans multiple lines.
            for (layout.commands, 0..) |first, i| {
                var remaining = word;
                for (layout.commands[i..]) |command| {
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
        const layout = try fixture.reflow(window_width);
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
        const link = layout.hits[0];
        try std.testing.expectEqualStrings("/domains/root/db/example", fixture.doc.get(layout.hit(link.rect.x + 1, link.rect.y + 1).?).href);
    }
}

test "flex rows align cards, respond to width rules and omit hidden overlays" {
    var fixture: TestPage = .{ .metrics = TestPage.narrowMeasure };
    defer fixture.deinit();
    const wide = try fixture.render(
        900,
        "<style> .cards { display:flex; flex-wrap:wrap; gap:12px 1rem } " ++
            ".cards > .card { flex:1 1 200px; margin-left:1rem; padding:0 8px } " ++
            ".card .tooltip { position:absolute; visibility:hidden } " ++
            "@media (max-width:500px) { .cards > .card { flex:0 0 100%; margin-left:0 } }" ++
            "</style><div class=cards><div class=card>First<span class=tooltip>Tooltip</span></div>" ++
            "<div class=card>Second</div></div><p>Footer</p>",
    );
    const first_wide = TestPage.findRect(&wide, "First").?;
    const second_wide = TestPage.findRect(&wide, "Second").?;
    try std.testing.expectEqual(first_wide.y, second_wide.y);
    try std.testing.expect(second_wide.x > first_wide.x + 200);
    try std.testing.expect(TestPage.findRect(&wide, "Tooltip") == null);

    const narrow = try fixture.reflow(480);
    const first_narrow = TestPage.findRect(&narrow, "First").?;
    const second_narrow = TestPage.findRect(&narrow, "Second").?;
    const footer = TestPage.findRect(&narrow, "Footer").?;
    try std.testing.expectEqual(first_narrow.x, second_narrow.x);
    try std.testing.expect(second_narrow.y >= first_narrow.y + first_narrow.height + 12);
    try std.testing.expect(footer.y > second_narrow.y);
}

test "flex headings and picture fallback stay readable and inline link spacing is applied" {
    var fixture: TestPage = .{ .metrics = TestPage.scaledMeasure };
    defer fixture.deinit();
    try fixture.parse(
        "<style>.heading, .title, .detail, .icon { display:flex } " ++
            ".heading { justify-content:space-between; flex-wrap:wrap } " ++
            ".title h1 {font-size:2rem; margin:0} " ++
            ".icon, .icon img { width:24px; flex-shrink:0 } .icon {margin-right:14px} " ++
            "nav a { margin-left:4px; padding:4px 6px; text-decoration:none }" ++
            "</style><nav><a href=/domains>Domains</a><a href=/protocols>Protocols</a></nav>" ++
            "<div class=heading><div class=title><h1>.courses</h1></div><span>Active</span></div>" ++
            "<div class=detail><div class=icon><img alt=Address src=address.svg></div><div>Street</div></div>",
    );
    for ([_]f32{ 1000, 430 }) |width| {
        const layout = try fixture.reflow(width);
        const title = TestPage.findText(&layout, ".courses") orelse return error.SplitTitle;
        const active = TestPage.findText(&layout, "Active").?;
        try std.testing.expectEqual(@as(f32, 32), title.content.text.font.size);
        try std.testing.expectEqual(title.rect.y, active.rect.y);

        const address = TestPage.findText(&layout, "Address") orelse return error.SplitFallback;
        const street = TestPage.findText(&layout, "Street").?;
        try std.testing.expectEqual(address.rect.y, street.rect.y);
        try std.testing.expect(street.rect.x >= address.rect.x + address.rect.width + 14);

        const domains = TestPage.findText(&layout, "Domains").?;
        const protocols = TestPage.findText(&layout, "Protocols").?;
        try std.testing.expectEqual(domains.rect.y, protocols.rect.y);
        try std.testing.expectApproxEqAbs(domains.rect.x + domains.rect.width + 16, protocols.rect.x, 0.01);
        try std.testing.expect(!protocols.content.text.font.underline);
        try std.testing.expectEqualStrings("/protocols", fixture.doc.get(layout.hit(protocols.rect.x + 1, protocols.rect.y + 1).?).href);
    }
}

test "padded inline blocks in a nowrap flex header fit without splitting links" {
    var fixture: TestPage = .{ .metrics = TestPage.scaledMeasure };
    defer fixture.deinit();
    try fixture.parse(
        "<style>.bar {display:flex; justify-content:flex-end; white-space:nowrap}" ++
            ".group {flex-basis:15px; padding-right:15px} .group.links {flex:0 0 auto}" ++
            ".item {display:inline-block; padding-left:15px} .item a {display:inline-block}" ++
            "</style><div class=bar><div class='group links'>" ++
            "<div class=item><a href=/mail>Gmail</a></div>" ++
            "<div class=item><a href=/images>Images</a></div></div></div>",
    );

    for ([_]f32{ 1000, 430 }) |width| {
        const result = try fixture.reflow(width);
        const mail = TestPage.findRect(&result, "Gmail") orelse return error.SplitOrMissingLink;
        const images = TestPage.findRect(&result, "Images") orelse return error.SplitOrMissingLink;
        try std.testing.expectEqual(mail.y, images.y);
        try std.testing.expect(images.x >= mail.x + mail.width + 15);
        try std.testing.expect(images.x + images.width < width);
        try std.testing.expectEqualStrings("/images", fixture.doc.get(result.hit(images.x + 1, images.y + 1).?).href);
    }
}

test "nowrap table cells with hidden overflow do not paint across neighboring cells" {
    const measure = struct {
        fn run(value: []const u8, _: Font) f32 {
            return @as(f32, @floatFromInt(std.unicode.utf8CountCodepoints(value) catch value.len)) * 8;
        }
    };
    var fixture: TestPage = .{ .metrics = measure.run };
    defer fixture.deinit();
    const page = try fixture.render(
        280,
        "<style>.manager {white-space:nowrap; overflow:hidden; text-overflow:ellipsis}</style>" ++
            "<table><tr><th>Manager</th><th>Script</th></tr>" ++
            "<tr><td class=manager>LongAuthorityNameWithManyCharactersWithoutSpaces</td><td>Latn</td></tr></table>",
    );
    const clipped = TestPage.findRect(&page, "…") orelse return error.NoEllipsis;
    const script = TestPage.findRect(&page, "Latn") orelse return error.NoSecondCell;
    try std.testing.expectApproxEqAbs(clipped.y, script.y, 1);
    try std.testing.expect(clipped.x + clipped.width < script.x);
}

test "auto margins, box sizing and canvas colors follow the containing block" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    try fixture.parse(
        \\<html><body style="margin:0;background:rgb(12 34 56)">
        \\<main style="width:100%;max-width:400px;box-sizing:border-box;margin:20px auto;padding:16px;
        \\  border:2px solid #123;border-radius:12px;background:white">
        \\<p style="margin:0">Article</p></main>
        \\<div style="width:120px;margin-left:auto;background:#abcd">End</div></body></html>
    );
    for ([_]f32{ 800, 320 }) |viewport| {
        const layout = try fixture.reflow(viewport);
        try std.testing.expectEqual(@as(u32, 0xff0c2238), layout.canvas);
        const box = layout.commands[0];
        try std.testing.expectEqual(@min(viewport, 400), box.rect.width);
        try std.testing.expectEqual((viewport - box.rect.width) / 2, box.rect.x);
        try std.testing.expectEqual(@as(f32, 12), box.content.box.radius);
        try std.testing.expectEqual(box.rect.x + 18, TestPage.findRect(&layout, "Article").?.x);
        try std.testing.expectEqual(viewport - 120, TestPage.findRect(&layout, "End").?.x);
        try std.testing.expectEqual(@as(u32, 0xddaabbcc), layout.commands[2].content.box.background);
    }
}

test "text alignment moves paint, links and control hit areas together on every line" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const layout = try fixture.render(400,
        \\<body style="margin:0;text-align:center;line-height:1.5">
        \\<a href="/chapters">hello<br>go</a>
        \\<div style="text-align:right"><input id="q" style="width:120px"></div>
        \\<a href="/read" style="display:block;padding:10px">Book</a>
        \\<div style="font-size:20px">Larger</div></body>
    );
    const hello = TestPage.findRect(&layout, "hello").?;
    const go = TestPage.findRect(&layout, "go").?;
    try std.testing.expectEqual(@as(f32, 180), hello.x);
    try std.testing.expectEqual(@as(f32, 192), go.x);
    try std.testing.expectEqual(@as(f32, 24), go.y - hello.y);
    try std.testing.expectEqualStrings("/chapters", fixture.doc.get(layout.hit(go.x + 1, go.y + 1).?).href);
    try std.testing.expect(layout.hit(2, go.y + 1) == null);
    const field = layout.fieldRect(fixture.doc.find("q").?).?;
    try std.testing.expectEqual(@as(f32, 280), field.x);
    try std.testing.expectEqual(fixture.doc.find("q"), layout.hit(281, field.y + 1));
    const book = TestPage.findRect(&layout, "Book").?;
    try std.testing.expectEqualStrings("/read", fixture.doc.get(layout.hit(1, book.y - 5).?).href);
    try std.testing.expectEqual(@as(f32, 30), TestPage.findRect(&layout, "Larger").?.height);
}

test "row color comes from the page and HTML background takes precedence over body" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const layout = try fixture.render(500,
        \\<html style="background:#eee"><body style="background:white"><table>
        \\<tr><td>Plain</td></tr><tr style="background:rgba(20,40,60,0.5)"><td>Color</td></tr>
        \\</table></body></html>
    );
    try std.testing.expectEqual(@as(u32, 0xffeeeeee), layout.canvas);
    try std.testing.expectEqual(@as(usize, 4), layout.commands.len);
    try std.testing.expectEqual(@as(u32, 0xffffffff), layout.commands[0].content.box.background);
    try std.testing.expectEqual(@as(u32, 0x8014283c), layout.commands[2].content.box.background);
}

test "inherit font choices and preserve preformatted lines" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const layout = try fixture.render(400, "<body style='font-family:Missing, serif'><em>Emphasis</em><pre>\n  code\n    more</pre>" ++
        "<p style='font-family:system-ui;font-style:italic'>Label</p>");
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

test "preformatted tabs and CRLF keep their spacing alongside collapsed text" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const page = try fixture.render(
        400,
        "<body style='margin:0'><pre style='margin:0'>A\tB\r\n  C</pre>D \t\r\n E</body>",
    );
    const a = TestPage.findRect(&page, "A").?;
    const c = TestPage.findRect(&page, "C").?;
    try std.testing.expectEqual(64, TestPage.findRect(&page, "B").?.x);
    try std.testing.expectEqual(16, c.x);
    try std.testing.expectEqual(a.y + a.height, c.y);
    try std.testing.expectEqual(16, TestPage.findRect(&page, "E").?.x);
}

test "emergency wrapping fits as much text as possible without splitting UTF-8" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const layout = try fixture.render(56, "<body style='margin:0'>abcdeféghi</body>");
    try std.testing.expectEqual(@as(usize, 2), layout.commands.len);
    try std.testing.expectEqualStrings("abcdef", layout.commands[0].content.text.value);
    try std.testing.expectEqualStrings("éghi", layout.commands[1].content.text.value);
}

test "absolute children resolve against the nearest positioned padding box and leave flow intact" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const layout = try fixture.render(424,
        \\<body style="margin:0">
        \\<div style="position:relative;margin:10px;padding:5px;border:2px solid">
        \\<div style="display:flex"><button id="action" style="width:10%;position:absolute;top:2px;right:4px">Go</button>
        \\<input id="entry" style="height:32px"></div></div>
        \\<div>Following</div>
    );
    const action = fixture.doc.find("action").?;
    const button = layout.fieldRect(action).?;
    try std.testing.expectEqual(@as(f32, 40), button.width);
    try std.testing.expectEqual(@as(f32, 368), button.x);
    try std.testing.expectEqual(@as(f32, 14), button.y);
    try std.testing.expectEqual(@as(f32, 17), layout.fieldRect(fixture.doc.find("entry").?).?.x);
    try std.testing.expectEqual(@as(f32, 66), TestPage.findRect(&layout, "Following").?.y);
    try std.testing.expectEqual(action, layout.fields[0].node);
}

test "nested media rules hide collapsed drawers and ordered flex columns keep their reading width" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    try fixture.parse(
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
    );
    for ([_]f32{ 390, 800, 1200 }) |width| {
        const page = try fixture.reflow(width);
        const story = TestPage.findRect(&page, "Story").?;
        const ad = TestPage.findRect(&page, "Ads").?;
        try std.testing.expectEqual(width >= 800, TestPage.findText(&page, "Index") != null);
        try std.testing.expect(TestPage.findText(&page, "Open") != null);
        try std.testing.expect(TestPage.findText(&page, "•") == null);
        try std.testing.expectApproxEqAbs(@as(f32, if (width >= 800) 200 else 1), story.x, 1);
        try std.testing.expectApproxEqAbs(width - 80, ad.x, 1);
    }
}

test "intrinsic widths include content following many hidden siblings" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    var markup: std.ArrayList(u8) = .empty;
    try markup.appendSlice(a, "<div style='display:flex'><div>");
    for (0..50) |_| try markup.appendSlice(a, "<span hidden>skip</span>");
    try markup.appendSlice(a, "LongerContent</div><div>Next</div></div>");
    const page = try fixture.render(390, markup.items);
    const text = TestPage.findRect(&page, "LongerContent").?;
    try std.testing.expect(TestPage.findRect(&page, "Next").?.x >= text.x + text.width);
}

test "off-canvas panels with negative viewport margins leave room for the main column" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    try fixture.parse(
        \\<style>.grid,.tray{display:flex}.tray{margin-right:-100vw}
        \\.panel{width:100vw} main{flex:1 0 0%}</style>
        \\<div class=grid><div><div class=tray><div class=panel></div></div></div><main>Story</main></div>
    );
    for ([_]f32{ 390, 1000 }) |width| {
        const page = try fixture.reflow(width);
        try std.testing.expect(TestPage.findRect(&page, "Story").?.x < 24);
    }
}

test "nested flex toolbars shrink and wrap labels without losing button targets" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    try fixture.parse(
        \\<style>body{margin:0}.row{display:flex;gap:8px;justify-content:space-between}
        \\@media screen and (max-width:480px){.first{width:100%}}</style>
        \\<body><div class=row><button class=first id=first>Table of contents</button>
        \\<div class=row><button id=second>More info</button><button id=third>Read more stories</button></div></div></body>
    );
    for ([_]f32{ 320, 390, 768 }) |viewport| {
        const page = try fixture.reflow(viewport);
        try std.testing.expectEqual(viewport, page.width);
        var last: f32 = 0;
        var wrapped = false;
        for ([_][]const u8{ "first", "second", "third" }) |name| {
            const id = fixture.doc.find(name).?;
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
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const page = try fixture.render(400,
        \\<body style="margin:0"><div style="display:flex;gap:10px">
        \\<input id=left style="width:50%;min-width:0;flex-grow:1;max-width:120px">
        \\<input id=right style="flex:1;min-width:0"></div>
        \\<div style="display:flex"><div style="min-width:0;flex:1 1 auto">
        \\abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz</div><button id=go style="flex:none">Go</button></div></body>
    );
    try std.testing.expectEqual(@as(f32, 120), page.fieldRect(fixture.doc.find("left").?).?.width);
    try std.testing.expectEqual(@as(f32, 270), page.fieldRect(fixture.doc.find("right").?).?.width);
    try std.testing.expectEqual(@as(f32, 400), page.width);
    const go = page.fieldRect(fixture.doc.find("go").?).?;
    try std.testing.expectApproxEqAbs(@as(f32, 400), go.x + go.width, 0.01);
}

test "overflow clips nested slides, positioned controls and hit regions to the padding box" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const page = try fixture.render(200,
        \\<body style="margin:0"><div style="width:180px;overflow:hidden;position:relative">
        \\<div style="display:flex;overflow-x:clip;width:160px">
        \\<div style="flex:none;width:120px">Visible</div>
        \\<a href=/more id=link style="flex:none;width:120px;background:red">More</a>
        \\<button id=off style="flex:none">Offscreen</button></div>
        \\<div style="position:absolute;top:40px;left:0;width:100px"><button id=outside>Outside</button></div>
        \\</div></body>
    );
    try std.testing.expectEqual(@as(f32, 200), page.width);
    try std.testing.expectEqual(fixture.doc.find("link").?, page.hit(129, 5).?);
    try std.testing.expect(page.hit(165, 5) == null);
    try std.testing.expect(page.fields.len == 0);
    var partial = false;
    for (page.commands) |command| {
        try std.testing.expect(command.visibleRect().x + command.visibleRect().width <= 160);
        if (command.content == .box) {
            try std.testing.expect(command.needsClip());
            try std.testing.expectEqual(@as(f32, 40), command.visibleRect().width);
            partial = true;
        }
    }
    try std.testing.expect(partial);
}

test "clipped control hits and focus share bounds and skip disabled controls" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const page = try fixture.render(300,
        \\<body style="margin:0"><div style="position:relative;height:20px;overflow:hidden;text-align:center">
        \\<input id=first style="position:absolute;top:5px;left:240px;width:90px">
        \\<input id=second style="width:100px"></div><input id=disabled disabled></body>
    );
    try std.testing.expectEqual(2, page.fields.len);
    const first = fixture.doc.find("first").?;
    const second = fixture.doc.find("second").?;
    try std.testing.expectEqual(first, page.fields[0].node);
    try std.testing.expectEqual(second, page.fields[1].node);
    try std.testing.expectEqual(Rect{ .x = 240, .y = 5, .width = 60, .height = 15 }, page.fields[0].rect);
    try std.testing.expectEqual(Rect{ .x = 100, .y = 0, .width = 100, .height = 20 }, page.fields[1].rect);
    for (page.fields) |field| {
        try std.testing.expectEqual(field.node, page.hit(field.rect.x, field.rect.y));
        try std.testing.expect(page.hit(field.rect.x, field.rect.y + field.rect.height) == null);
    }
    try std.testing.expect(page.fieldRect(fixture.doc.find("disabled").?) == null);
}

test "unclipped preformatted lines remain reachable and resize removes horizontal overflow" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const narrow = try fixture.render(200,
        \\<body style="margin:0"><pre><a href=/code id=code>0123456789012345678901234567890123456789</a></pre></body>
    );
    try std.testing.expectEqual(@as(f32, 320), narrow.width);
    const hit = narrow.hits[0];
    try std.testing.expectEqual(fixture.doc.find("code").?, narrow.hit(300, hit.rect.y + 1).?);
    const wide = try fixture.reflow(500);
    try std.testing.expectEqual(@as(f32, 500), wide.width);
}

test "button label lines wrap at spaces and split long tokens at character boundaries" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const page = try fixture.render(200,
        \\<button style="width:64px;padding:0">A short label 🍎🍎🍎</button>
    );
    const label = page.commands[0].content.field.label.?;
    const expected = [_][]const u8{ "A short", "label", "🍎🍎", "🍎" };
    try std.testing.expectEqual(expected.len, label.lines.len);
    for (expected, label.lines) |part, line| {
        try std.testing.expectEqualStrings(part, line.text);
        try std.testing.expectEqual(TestPage.measure(part, .{}), line.width);
    }
}

test "explicit padding replaces default button chrome in a narrow flex header" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const page = try fixture.render(65,
        \\<body style="margin:0"><div style="display:flex;justify-content:flex-end;gap:5px">
        \\<button style="padding:0 5px">Save</button>
        \\<button id=small style="padding:0 5px">X</button></div></body>
    );
    try std.testing.expectEqual(@as(f32, 65), page.width);
    try std.testing.expectEqual(@as(f32, 18), page.fieldRect(fixture.doc.find("small").?).?.width);
}

test "nested clips move with aligned inline boxes and retain the image aspect ratio" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    try fixture.parse(
        \\<body style="margin:0;text-align:right"><div style="display:inline-block;overflow:hidden;width:100px;height:20px">
        \\<a href=/image><img src=/test></a></div></body>
    );
    var handle: u8 = 0;
    fixture.doc.nodes.items[fixture.doc.images.items[0]].image = .{ .handle = &handle, .width = 100, .height = 80 };
    const page = try fixture.reflow(300);
    const image = page.commands[0];
    try std.testing.expect(image.content == .image);
    try std.testing.expectEqual(@as(f32, 80), image.rect.height);
    try std.testing.expectEqual(Rect{ .x = 200, .y = 0, .width = 100, .height = 20 }, image.visibleRect());
    try std.testing.expect(page.hit(230, 10) != null);
    try std.testing.expect(page.hit(230, 40) == null);
}

test "inline tables grow past their declared height and keep caption links above the next thumbnail" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    try fixture.parse(
        \\<style>body{margin:0}table{display:inline-table;width:175px;height:180px}
        \\img{height:140px}td{padding:7px}</style><body>
        \\<table><tr><td><img src=/first></td></tr>
        \\<tr><td><a href=/details id=details>Two animals in a winter garden<div>photos.example</div></a></td></tr></table><table>
        \\<tr><td><img src=/second></td></tr><tr><td>Short</td></tr></table><table>
        \\<tr><td><a id=third href=/third><img src=/third></a></td></tr></table></body>
    );
    var handle: u8 = 0;
    for (fixture.doc.images.items) |id| fixture.doc.nodes.items[id].image = .{ .handle = &handle, .width = 140, .height = 140 };
    for ([_]f32{ 350, 200 }) |width| {
        const page = try fixture.reflow(width);
        var images: [3]Rect = undefined;
        var count: usize = 0;
        for (page.commands) |command| {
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
        try std.testing.expectEqual(fixture.doc.find("details").?, page.hit(source.x + 2, source.y + source.height - 1).?);
        try std.testing.expectEqual(fixture.doc.find("third").?, page.hit(images[2].x + 2, images[2].y + 2).?);
    }
}

test "row and cell heights are lower bounds and a taller table still reserves its height" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const page = try fixture.render(600,
        \\<style>body,td{margin:0;padding:0}</style><body>
        \\<table style="height:200px"><tbody>
        \\<tr style="height:50px"><td>First</td></tr>
        \\<tr><td style="height:10px">Second<br>Wrapped</td><td>Side</td></tr>
        \\<tr><td style="height:60px">Third</td></tr>
        \\<tr><td>Last</td></tr></tbody></table><div>After</div></body>
    );
    const second = TestPage.findRect(&page, "Second").?;
    const wrapped = TestPage.findRect(&page, "Wrapped").?;
    const third = TestPage.findRect(&page, "Third").?;
    try std.testing.expectEqual(@as(f32, 50), second.y);
    try std.testing.expect(third.y >= wrapped.y + wrapped.height);
    try std.testing.expectEqual(third.y + 60, TestPage.findRect(&page, "Last").?.y);
    try std.testing.expectEqual(@as(f32, 200), TestPage.findRect(&page, "After").?.y);
}

test "aligned flex items move clips, anchors, editors and positioned children together" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const page = try fixture.render(500,
        \\<body style="margin:0;--align:center;--ink:rebeccapurple">
        \\<div style="display:flex;height:100px;align-items:var(--align);justify-content:space-evenly">
        \\<a href="/jump" id=link style="width:100px;height:30px;position:relative;overflow:hidden;background:var(--ink)">
        \\<span style="position:absolute;left:4px;top:3px">Jump</span></a>
        \\<input id=q style="width:100px;height:32px;align-self:flex-end">
        \\</div></body>
    );
    const link = fixture.doc.find("link").?;
    const q = fixture.doc.find("q").?;
    const field = page.fieldRect(q).?;
    try std.testing.expectEqual(@as(f32, 300), field.x);
    try std.testing.expectEqual(@as(f32, 100), field.y + field.height);
    try std.testing.expectEqual(field.y, page.anchors.get(q).?);
    try std.testing.expectEqual(q, page.hit(302, 98).?);
    try std.testing.expectEqual(@as(f32, 35), page.anchors.get(link).?);
    try std.testing.expectEqual(@as(u32, 0xff663399), page.commands[0].content.box.background);
    try std.testing.expectEqual(@as(f32, 35), page.commands[0].rect.y);
    const jump = TestPage.findText(&page, "Jump").?;
    try std.testing.expectEqual(@as(f32, 104), jump.rect.x);
    try std.testing.expectEqual(@as(f32, 38), jump.rect.y);
    try std.testing.expectEqual(jump.rect, jump.visibleRect());
    try std.testing.expectEqual(link, page.hit(110, 40).?);
    try std.testing.expect(page.hit(110, 1) == null);
}

test "wrapped flex rows align independently and columns align across the available width" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const page = try fixture.render(220,
        \\<body style="margin:0"><style>main,section{display:flex;align-items:center} main{flex-wrap:wrap;row-gap:10px}
        \\section{flex-direction:column} div{width:100px;height:20px}</style>
        \\<main><div style="height:60px"></div><div>A</div><div>B</div><div style="height:40px"></div></main>
        \\<section><div>C</div><div style="align-self:end">D</div></section></body>
    );
    try std.testing.expectEqual(@as(f32, 20), TestPage.findRect(&page, "A").?.y);
    try std.testing.expectEqual(@as(f32, 80), TestPage.findRect(&page, "B").?.y);
    try std.testing.expectEqual(@as(f32, 60), TestPage.findRect(&page, "C").?.x);
    try std.testing.expectEqual(@as(f32, 120), TestPage.findRect(&page, "D").?.x);
}

test "responsive links can inherit wrapping and color without styling placeholder anchors" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const narrow = try fixture.render(96,
        \\<style>body{margin:0;color:#124} a:any-link {color:blue;white-space:nowrap}
        \\a:link {font-weight:bold;color:inherit}
        \\@media(max-width:100px){a:any-link{white-space:inherit}}</style>
        \\<body><a href=/more>Public resources</a><a>Stub</a></body>
    );
    const first = TestPage.findText(&narrow, "Public").?;
    const second = TestPage.findText(&narrow, "resources").?;
    try std.testing.expectEqual(@as(f32, 96), narrow.width);
    try std.testing.expect(second.rect.y > first.rect.y);
    try std.testing.expect(first.content.text.font.bold);
    try std.testing.expectEqual(@as(u32, 0xff112244), first.content.text.font.color);
    try std.testing.expect(!TestPage.findText(&narrow, "Stub").?.content.text.font.bold);
    const wide = try fixture.reflow(240);
    try std.testing.expect(!TestPage.findText(&wide, "Public").?.content.text.font.wrap_text);
}

test "centered table spans share column edges and preserve intrinsic marker widths" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    try fixture.parse(
        \\<body style="margin:0"><center><table width="80%" bgcolor="#eee" cellpadding="0" cellspacing="0">
        \\<tr><td bgcolor="#f60"><table width="100%" cellpadding="0" cellspacing="0">
        \\<tr><td align="right">1.</td><td style="width:14px"></td><td>First</td></tr>
        \\<tr><td colspan="2"></td><td><a id=more href="/more">Details</a></td></tr>
        \\<tr><td align="right">20.</td><td></td><td>Another very long title with enough text to wrap on small screens</td></tr>
        \\<tr><td colspan="3">Full</td></tr></table></td></tr></table></center></body>
    );
    for ([_]f32{ 360, 1000 }) |width| {
        const page = try fixture.reflow(width);
        const outer = page.commands[0];
        const inner = page.commands[1];
        try std.testing.expectEqual(@as(u32, 0xffeeeeee), outer.content.box.background);
        try std.testing.expectEqual(@as(u32, 0xffff6600), inner.content.box.background);
        try std.testing.expectEqual(width * 0.1, inner.rect.x);
        try std.testing.expectEqual(width * 0.8, inner.rect.width);
        const first = TestPage.findRect(&page, "First").?;
        const details = TestPage.findRect(&page, "Details").?;
        const marker = TestPage.findRect(&page, "1.").?;
        try std.testing.expectEqual(first.x, details.x);
        try std.testing.expectEqual(first.x, TestPage.findRect(&page, "Another").?.x);
        try std.testing.expectEqual(marker.x + marker.width + 14, first.x);
        try std.testing.expect(first.x < outer.rect.x + 50);
        try std.testing.expect(details.y >= first.y + first.height);
        try std.testing.expectEqual(fixture.doc.find("more").?, page.hit(details.x + 1, details.y + 1).?);
        try std.testing.expectEqual(inner.rect.x, TestPage.findRect(&page, "Full").?.x);
    }
}

test "cell spacing and vertical alignment move contents while backgrounds cover the row" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const page = try fixture.render(480,
        \\<body style="margin:0"><table cellspacing=3 cellpadding=2>
        \\<tr height="60"><td valign=top>Top</td><td bgcolor=blue><a id=m href="/m">Middle</a></td>
        \\<td valign=top style="vertical-align:bottom">Bottom</td></tr></table></body>
    );
    const top = TestPage.findRect(&page, "Top").?;
    const middle = TestPage.findRect(&page, "Middle").?;
    const bottom = TestPage.findRect(&page, "Bottom").?;
    try std.testing.expectEqual(@as(f32, 5), top.x);
    try std.testing.expectEqual(@as(f32, 5), top.y);
    try std.testing.expectEqual(@as(f32, 33), middle.y + middle.height / 2);
    try std.testing.expectEqual(@as(f32, 61), bottom.y + bottom.height);
    try std.testing.expectEqual(fixture.doc.find("m").?, page.hit(middle.x + 2, middle.y + 2).?);
    try std.testing.expectEqual(@as(f32, 60), page.commands[1].rect.height);
}

test "a nested table preserves the outer column and the next row starts fresh" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const page = try fixture.render(320,
        \\<body style="margin:0"><table cellpadding=0>
        \\<tr><td><table cellpadding=0><tr><td>A</td><td>B</td></tr><tr><td>C</td></tr></table></td>
        \\<td valign=bottom><a id=link href="/">D</a></td></tr>
        \\<tr><td>E</td><td>F</td></tr></table></body>
    );
    const c = TestPage.findRect(&page, "C").?;
    const d = TestPage.findRect(&page, "D").?;
    const e = TestPage.findRect(&page, "E").?;
    const f = TestPage.findRect(&page, "F").?;
    try std.testing.expectEqual(c.y, d.y);
    try std.testing.expectEqual(d.y + d.height, e.y);
    try std.testing.expectEqual(c.x, e.x);
    try std.testing.expectEqual(d.x, f.x);
    try std.testing.expectEqual(fixture.doc.find("link"), page.hit(d.x + 1, d.y + 1));
}

test "equal grid tracks use row lines, gaps and the nearest container's inline size" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const page = try fixture.render(800,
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
    );
    const left = TestPage.findRect(&page, "A").?;
    const center = TestPage.findRect(&page, "B").?;
    try std.testing.expectEqual(@as(f32, 110), center.x);
    try std.testing.expectEqual(left.y, center.y);
    try std.testing.expect(TestPage.findRect(&page, "C").?.y >= left.y + left.height);
    const top = TestPage.findRect(&page, "D").?;
    const body = TestPage.findRect(&page, "E").?;
    try std.testing.expectEqual(top.x, body.x);
    try std.testing.expectEqual(top.y + 30, body.y);
}

test "wrapped flex navigation measures the entire row and distributes auto margins before justification" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const page = try fixture.render(320,
        \\<body style="margin:0"><div style="display:flex;justify-content:center">
        \\<div><nav style="display:flex;gap:10px;overflow:hidden"><div>One</div><div>Two</div></nav></div>
        \\<div style="margin-inline-start:auto">End</div></div></body>
    );
    try std.testing.expectEqual(@as(f32, 0), TestPage.findRect(&page, "One").?.x);
    const two = TestPage.findText(&page, "Two").?.visibleRect();
    try std.testing.expectEqual(@as(f32, 34), two.x);
    try std.testing.expectEqual(@as(f32, 24), two.width);
    try std.testing.expectEqual(@as(f32, 296), TestPage.findRect(&page, "End").?.x);
}

test "inline SVG paths use the current color, auto aspect ratio and enclosing link" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const page = try fixture.render(320,
        \\<body style="margin:0"><a id="brand" href="/" style="color:#123456">
        \\<svg viewBox="0 0 20 10" fill="none" width="90" style="height:15px;width:auto">
        \\<path fill="currentColor" d="M0 0L20 10L0 10Z"/><path fill="red" opacity="0" d="M0 0L1 1Z"/>
        \\<script>inert</script></svg></a></body>
    );
    var paths: usize = 0;
    for (page.commands) |cmd| if (cmd.content == .path) {
        paths += 1;
        try std.testing.expectEqual(@as(u32, 0xff123456), cmd.content.path.fill);
        try std.testing.expectEqual(@as(f32, 30), cmd.rect.width);
        try std.testing.expectEqual(fixture.doc.find("brand"), page.hit(cmd.rect.x + 1, cmd.rect.y + 1));
    };
    try std.testing.expectEqual(@as(usize, 1), paths);
    try std.testing.expect(TestPage.findText(&page, "inert") == null);
}

test "clipped positioned labels and closed dialogs do not extend the viewport" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const page = try fixture.render(320,
        \\<body style="margin:0"><dialog>Closed</dialog><dialog open>Open</dialog>
        \\<span style="position:absolute;top:0;left:500px;clip-path:inset(50%)">Clipped</span>
        \\<div style="position:fixed;opacity:0;pointer-events:none">Drawer</div></body>
    );
    for ([_][]const u8{ "Closed", "Drawer", "Clipped" }) |label| try std.testing.expect(TestPage.findText(&page, label) == null);
    try std.testing.expect(TestPage.findText(&page, "Open") != null);
    try std.testing.expectEqual(@as(f32, 320), page.width);
}

test "inset clipping includes the background and hit region and restores the parent clip" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const page = try fixture.render(200,
        \\<body style="margin:0"><a id=link href="/" style="display:block;overflow:hidden;clip-path:inset(25% 10px);background:red;height:40px">Text</a>
        \\<div>Outside</div></body>
    );
    try std.testing.expectEqual(Rect{ .x = 10, .y = 10, .width = 180, .height = 20 }, page.commands[0].visibleRect());
    try std.testing.expectEqual(fixture.doc.find("link"), page.hit(15, 15));
    try std.testing.expect(page.hit(15, 5) == null);
    try std.testing.expect(page.hit(2, 15) == null);
    const next = TestPage.findText(&page, "Outside").?;
    try std.testing.expectEqual(next.rect, next.visibleRect());
}

test "fitted labels stop at UTF-8 boundaries for both width and run size" {
    const fit = @import("text.zig").fittingText;
    try std.testing.expectEqualStrings("a猫", fit(TestPage.measure, "a猫🐈", .{}, 32).text);
    try std.testing.expectEqualStrings("", fit(TestPage.measure, "🐈", .{}, 8).text);
    const prefix: [255]u8 = @splat('a');
    try std.testing.expectEqualStrings(&prefix, fit(TestPage.measure, &(prefix ++ "猫".*), .{}, 3000).text);
}

test "a constrained image keeps its reserved space when decoded" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    try fixture.parse(
        \\<body style="margin:0"><img src=/photo style="display:block;margin:auto;width:400px;height:200px;max-width:100px">After</body>
    );
    const node = &fixture.doc.nodes.items[fixture.doc.images.items[0]];
    node.image_pending = true;
    const pending = try fixture.reflow(300);
    var handle: u8 = 0;
    node.image_pending = false;
    node.image = .{ .handle = &handle, .width = 400, .height = 200 };
    const ready = try fixture.reflow(300);
    try std.testing.expectEqual(Rect{ .x = 100, .y = 0, .width = 100, .height = 50 }, ready.commands[0].rect);
    try std.testing.expectEqual(TestPage.findRect(&pending, "After").?, TestPage.findRect(&ready, "After").?);
}

test "fitting, wrapping and clipping reuse measured widths" {
    const Counter = struct {
        var calls: usize = 0;
        fn measure(text: []const u8, font: Font) f32 {
            if (std.mem.eql(u8, text, "second") or std.mem.eql(u8, text, "abc") or std.mem.eql(u8, text, "ghi")) calls += 1;
            return TestPage.measure(text, font);
        }
    };
    var fixture: TestPage = .{ .metrics = Counter.measure };
    defer fixture.deinit();
    try fixture.parse(
        \\<p>first second</p>
        \\<span style="display:inline-block;width:24px">abcdef</span>
        \\<div style="white-space:nowrap;overflow:hidden;width:24px">ghijkl</div>
    );
    Counter.calls = 0;
    const layout = try fixture.reflow(240);
    try std.testing.expectEqual(3, Counter.calls);
    try std.testing.expectEqual(48, TestPage.findRect(&layout, "second").?.width);
    try std.testing.expectEqual(24, TestPage.findRect(&layout, "abc").?.width);
    try std.testing.expectEqual(24, TestPage.findRect(&layout, "ghi").?.width);
    try std.testing.expect(TestPage.findRect(&layout, "def").?.y > TestPage.findRect(&layout, "abc").?.y);
    try std.testing.expect(TestPage.findText(&layout, "jkl") == null);
}

test "grid auto placement wraps a span and skips hidden children" {
    var fixture: TestPage = .{};
    defer fixture.deinit();
    const page = try fixture.render(320,
        \\<body style="margin:0"><div style="display:grid;grid-template-columns:repeat(3,1fr);gap:10px">
        \\<div style="grid-column:span 2">A</div>
        \\<div style="grid-column:span 2">B</div>
        \\<div hidden>Hidden</div><div>C</div><div>D</div></div></body>
    );
    const b = TestPage.findRect(&page, "B").?;
    const c = TestPage.findRect(&page, "C").?;
    try std.testing.expectEqual(0, b.x);
    try std.testing.expectEqual(220, c.x);
    try std.testing.expectEqual(b.y, c.y);
    try std.testing.expectEqual(b.y + b.height + 10, TestPage.findRect(&page, "D").?.y);
}
