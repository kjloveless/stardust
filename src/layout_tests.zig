const std = @import("std");
const rendering = @import("layout.zig");
const html = @import("document.zig");
const Layout = rendering.Layout;
const Font = rendering.Font;
const Command = rendering.Command;
const Rect = rendering.Rect;
const ButtonLines = rendering.ButtonLines;

test "shared layout wraps, records hit targets and resolves element anchors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const doc = try html.Document.parse(allocator, "<p id=top><a href=/next>hello lovely world</a></p>", false);
    // At 115px the first two words fit inside the default 8px margins.
    const wider = try Layout.make(allocator, &doc, 115, TestPage.measure);
    try std.testing.expectEqual(wider.commands.items[0].rect.y, wider.commands.items[1].rect.y);
    const layout = try Layout.make(allocator, &doc, 105, TestPage.measure);
    try std.testing.expectEqual(@as(usize, 3), layout.commands.items.len);
    try std.testing.expect(layout.commands.items[1].rect.y > layout.commands.items[0].rect.y);
    const hit = layout.hits.items[0];
    try std.testing.expectEqualStrings("/next", doc.get(layout.hit(hit.rect.x + 1, hit.rect.y + 1).?).href);
    try std.testing.expect(layout.anchors.contains(doc.find("top").?));
}

test "documents can exceed the former node and nesting limits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var source: std.ArrayList(u8) = .empty;
    const depth = 50_000;
    for (0..depth) |_| try source.appendSlice(allocator, "<DiV>");
    try source.appendSlice(allocator, "<span id=deep>Inside</span>");
    for (0..depth) |_| try source.appendSlice(allocator, "</dIv>");
    try source.appendSlice(allocator, "<p id=after>After</p>");

    const doc = try html.Document.parse(allocator, source.items, false);
    try std.testing.expect(doc.nodes.items.len > depth);
    try std.testing.expectEqualStrings("InsideAfter", try doc.textContent(allocator, 0));
    const first = doc.get(0).first.?;
    try std.testing.expectEqual(doc.find("after"), doc.get(first).next);

    const layout = try Layout.make(allocator, &doc, 800, TestPage.measure);
    try std.testing.expectEqual(@as(usize, 2), layout.commands.items.len);
    try std.testing.expectEqualStrings("Inside", layout.commands.items[0].content.text.value);
    try std.testing.expectEqualStrings("After", layout.commands.items[1].content.text.value);
    try std.testing.expect(layout.anchors.contains(doc.find("deep").?));
    try std.testing.expect(layout.commands.items[0].rect.y < layout.commands.items[1].rect.y);
}

test "registry tables keep column positions and wrapped rows across window widths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source =
        "<noscript><p>JavaScript is disabled.</p></noscript>" ++
        "<table><thead><tr><th>TLD<th>Status<th>Type<th>Manager<th>Script<th>System<th>Sort" ++
        "<tbody><tr><td><a href='/domains/root/db/example'>.example</a><td>Active<td>Generic" ++
        "<td>The registry operator has a deliberately long name in this fixture that wraps on narrow windows" ++
        "<td>Latn<td>Latin<td>en_example" ++
        "<tr><td>.next<td>Retired<td>Generic<td><td>Latn<td>Latin<td>en_next</table><p>Footer";
    const doc = try html.Document.parse(allocator, source, false);
    const lookup = struct {
        fn run(layout: *const Layout, word: []const u8) ?Command {
            // Verify the entire label even when it spans multiple lines.
            for (layout.commands.items, 0..) |first, i| {
                var remaining = word;
                for (layout.commands.items[i..]) |command| {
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
        const layout = try Layout.make(allocator, &doc, window_width, TestPage.narrowMeasure);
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
        const link = layout.hits.items[0];
        try std.testing.expectEqualStrings("/domains/root/db/example", doc.get(layout.hit(link.rect.x + 1, link.rect.y + 1).?).href);
    }
}

test "flex rows align cards, respond to width rules and omit hidden overlays" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const doc = try html.Document.parse(
        allocator,
        "<style> .cards { display:flex; flex-wrap:wrap; gap:12px 1rem } " ++
            ".cards > .card { flex:1 1 200px; margin-left:1rem; padding:0 8px } " ++
            ".card .tooltip { position:absolute; visibility:hidden } " ++
            "@media (max-width:500px) { .cards > .card { flex:0 0 100%; margin-left:0 } }" ++
            "</style><div class=cards><div class=card>First<span class=tooltip>Tooltip</span></div>" ++
            "<div class=card>Second</div></div><p>Footer</p>",
        false,
    );
    const wide = try Layout.make(allocator, &doc, 900, TestPage.narrowMeasure);
    const first_wide = TestPage.findRect(&wide, "First").?;
    const second_wide = TestPage.findRect(&wide, "Second").?;
    try std.testing.expectEqual(first_wide.y, second_wide.y);
    try std.testing.expect(second_wide.x > first_wide.x + 200);
    try std.testing.expect(TestPage.findRect(&wide, "Tooltip") == null);

    const narrow = try Layout.make(allocator, &doc, 480, TestPage.narrowMeasure);
    const first_narrow = TestPage.findRect(&narrow, "First").?;
    const second_narrow = TestPage.findRect(&narrow, "Second").?;
    const footer = TestPage.findRect(&narrow, "Footer").?;
    try std.testing.expectEqual(first_narrow.x, second_narrow.x);
    try std.testing.expect(second_narrow.y >= first_narrow.y + first_narrow.height + 12);
    try std.testing.expect(footer.y > second_narrow.y);
}

test "flex headings and picture fallback stay readable and inline link spacing is applied" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const doc = try html.Document.parse(
        allocator,
        "<style>.heading, .title, .detail, .icon { display:flex } " ++
            ".heading { justify-content:space-between; flex-wrap:wrap } " ++
            ".title h1 {font-size:2rem; margin:0} " ++
            ".icon, .icon img { width:24px; flex-shrink:0 } .icon {margin-right:14px} " ++
            "nav a { margin-left:4px; padding:4px 6px; text-decoration:none }" ++
            "</style><nav><a href=/domains>Domains</a><a href=/protocols>Protocols</a></nav>" ++
            "<div class=heading><div class=title><h1>.courses</h1></div><span>Active</span></div>" ++
            "<div class=detail><div class=icon><img alt=Address src=address.svg></div><div>Street</div></div>",
        false,
    );
    for ([_]f32{ 1000, 430 }) |width| {
        const layout = try Layout.make(allocator, &doc, width, TestPage.scaledMeasure);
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
        try std.testing.expectEqualStrings("/protocols", doc.get(layout.hit(protocols.rect.x + 1, protocols.rect.y + 1).?).href);
    }
}

test "padded inline blocks in a nowrap flex header fit without splitting links" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const doc = try html.Document.parse(
        allocator,
        "<style>.bar {display:flex; justify-content:flex-end; white-space:nowrap}" ++
            ".group {flex-basis:15px; padding-right:15px} .group.links {flex:0 0 auto}" ++
            ".item {display:inline-block; padding-left:15px} .item a {display:inline-block}" ++
            "</style><div class=bar><div class='group links'>" ++
            "<div class=item><a href=/mail>Gmail</a></div>" ++
            "<div class=item><a href=/images>Images</a></div></div></div>",
        false,
    );

    for ([_]f32{ 1000, 430 }) |width| {
        const result = try Layout.make(allocator, &doc, width, TestPage.scaledMeasure);
        const mail = TestPage.findRect(&result, "Gmail") orelse return error.SplitOrMissingLink;
        const images = TestPage.findRect(&result, "Images") orelse return error.SplitOrMissingLink;
        try std.testing.expectEqual(mail.y, images.y);
        try std.testing.expect(images.x >= mail.x + mail.width + 15);
        try std.testing.expect(images.x + images.width < width);
        try std.testing.expectEqualStrings("/images", doc.get(result.hit(images.x + 1, images.y + 1).?).href);
    }
}

test "nowrap table cells with hidden overflow do not paint across neighboring cells" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const doc = try html.Document.parse(
        allocator,
        "<style>.manager {white-space:nowrap; overflow:hidden; text-overflow:ellipsis}</style>" ++
            "<table><tr><th>Manager</th><th>Script</th></tr>" ++
            "<tr><td class=manager>LongAuthorityNameWithManyCharactersWithoutSpaces</td><td>Latn</td></tr></table>",
        false,
    );
    const measure = struct {
        fn run(value: []const u8, _: Font) f32 {
            return @as(f32, @floatFromInt(std.unicode.utf8CountCodepoints(value) catch value.len)) * 8;
        }
    };
    const page = try Layout.make(allocator, &doc, 280, measure.run);
    var ellipsis: ?Rect = null;
    var next_cell: ?Rect = null;
    for (page.commands.items) |command| {
        if (command.content != .text) continue;
        const value = command.content.text.value;
        if (std.mem.eql(u8, value, "…")) ellipsis = command.rect;
        if (std.mem.eql(u8, value, "Latn")) next_cell = command.rect;
    }
    const clipped = ellipsis orelse return error.NoEllipsis;
    const script = next_cell orelse return error.NoSecondCell;
    try std.testing.expectApproxEqAbs(clipped.y, script.y, 1);
    try std.testing.expect(clipped.x + clipped.width < script.x);
}

const TestPage = struct {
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
        for (layout.commands.items) |command|
            if (command.content == .text and std.mem.eql(u8, command.content.text.value, value)) return command;
        return null;
    }
};

test "auto margins, box sizing and canvas colors follow the containing block" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<html><body style="margin:0;background:rgb(12 34 56)">
        \\<main style="width:100%;max-width:400px;box-sizing:border-box;margin:20px auto;padding:16px;
        \\  border:2px solid #123;border-radius:12px;background:white">
        \\<p style="margin:0">Article</p></main>
        \\<div style="width:120px;margin-left:auto;background:#abcd">End</div></body></html>
    , false);
    for ([_]f32{ 800, 320 }) |viewport| {
        const layout = try Layout.make(a, &doc, viewport, TestPage.measure);
        try std.testing.expectEqual(@as(u32, 0xff0c2238), layout.canvas);
        const box = layout.commands.items[0];
        try std.testing.expectEqual(@min(viewport, 400), box.rect.width);
        try std.testing.expectEqual((viewport - box.rect.width) / 2, box.rect.x);
        try std.testing.expectEqual(@as(f32, 12), box.content.box.radius);
        try std.testing.expectEqual(box.rect.x + 18, TestPage.findText(&layout, "Article").?.rect.x);
        try std.testing.expectEqual(viewport - 120, TestPage.findText(&layout, "End").?.rect.x);
        try std.testing.expectEqual(@as(u32, 0xddaabbcc), layout.commands.items[2].content.box.background);
    }
}

test "text alignment moves paint, links and control hit areas together on every line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0;text-align:center;line-height:1.5">
        \\<a href="/chapters">hello<br>go</a>
        \\<div style="text-align:right"><input id="q" style="width:120px"></div>
        \\<a href="/read" style="display:block;padding:10px">Book</a>
        \\<div style="font-size:20px">Larger</div></body>
    , false);
    const layout = try Layout.make(a, &doc, 400, TestPage.measure);
    const hello = TestPage.findText(&layout, "hello").?.rect;
    const go = TestPage.findText(&layout, "go").?.rect;
    try std.testing.expectEqual(@as(f32, 180), hello.x);
    try std.testing.expectEqual(@as(f32, 192), go.x);
    try std.testing.expectEqual(@as(f32, 24), go.y - hello.y);
    try std.testing.expectEqualStrings("/chapters", doc.get(layout.hit(go.x + 1, go.y + 1).?).href);
    try std.testing.expect(layout.hit(2, go.y + 1) == null);
    const field = layout.fieldRect(doc.find("q").?).?;
    try std.testing.expectEqual(@as(f32, 280), field.x);
    try std.testing.expectEqual(doc.find("q"), layout.hit(281, field.y + 1));
    const book = TestPage.findText(&layout, "Book").?.rect;
    try std.testing.expectEqualStrings("/read", doc.get(layout.hit(1, book.y - 5).?).href);
    try std.testing.expectEqual(@as(f32, 30), TestPage.findText(&layout, "Larger").?.rect.height);
}

test "row color comes from the page and HTML background takes precedence over body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<html style="background:#eee"><body style="background:white"><table>
        \\<tr><td>Plain</td></tr><tr style="background:rgba(20,40,60,0.5)"><td>Color</td></tr>
        \\</table></body></html>
    , false);
    const layout = try Layout.make(a, &doc, 500, TestPage.measure);
    try std.testing.expectEqual(@as(u32, 0xffeeeeee), layout.canvas);
    try std.testing.expectEqual(@as(usize, 4), layout.commands.items.len);
    try std.testing.expectEqual(@as(u32, 0xffffffff), layout.commands.items[0].content.box.background);
    try std.testing.expectEqual(@as(u32, 0x8014283c), layout.commands.items[2].content.box.background);
}

test "inherit font choices and preserve preformatted lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a, "<body style='font-family:Missing, serif'><em>Emphasis</em><pre>\n  code\n    more</pre>" ++
        "<p style='font-family:system-ui;font-style:italic'>Label</p>", false);
    const layout = try Layout.make(a, &doc, 400, TestPage.measure);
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

test "emergency wrapping fits as much text as possible without splitting UTF-8" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a, "<body style='margin:0'>abcdeféghi</body>", false);
    const layout = try Layout.make(a, &doc, 56, TestPage.measure);
    try std.testing.expectEqual(@as(usize, 2), layout.commands.items.len);
    try std.testing.expectEqualStrings("abcdef", layout.commands.items[0].content.text.value);
    try std.testing.expectEqualStrings("éghi", layout.commands.items[1].content.text.value);
}

test "absolute children resolve against the nearest positioned padding box and leave flow intact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0">
        \\<div style="position:relative;margin:10px;padding:5px;border:2px solid">
        \\<div style="display:flex"><button id="action" style="width:10%;position:absolute;top:2px;right:4px">Go</button>
        \\<input id="entry" style="height:32px"></div></div>
        \\<div>Following</div>
    , false);
    const layout = try Layout.make(a, &doc, 424, TestPage.measure);
    const action = doc.find("action").?;
    const button = layout.fieldRect(action).?;
    try std.testing.expectEqual(@as(f32, 40), button.width);
    try std.testing.expectEqual(@as(f32, 368), button.x);
    try std.testing.expectEqual(@as(f32, 14), button.y);
    try std.testing.expectEqual(@as(f32, 17), layout.fieldRect(doc.find("entry").?).?.x);
    try std.testing.expectEqual(@as(f32, 66), TestPage.findText(&layout, "Following").?.rect.y);
    try std.testing.expectEqual(action, layout.fields.items[0].node);
}

test "nested media rules hide collapsed drawers and ordered flex columns keep their reading width" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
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
    , false);
    for ([_]f32{ 390, 800, 1200 }) |width| {
        const page = try Layout.make(a, &doc, width, TestPage.measure);
        const story = TestPage.findText(&page, "Story").?.rect;
        const ad = TestPage.findText(&page, "Ads").?.rect;
        try std.testing.expectEqual(width >= 800, TestPage.findText(&page, "Index") != null);
        try std.testing.expect(TestPage.findText(&page, "Open") != null);
        try std.testing.expect(TestPage.findText(&page, "•") == null);
        try std.testing.expectApproxEqAbs(@as(f32, if (width >= 800) 200 else 1), story.x, 1);
        try std.testing.expectApproxEqAbs(width - 80, ad.x, 1);
    }
}

test "intrinsic widths include content following many hidden siblings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var markup: std.ArrayList(u8) = .empty;
    try markup.appendSlice(a, "<div style='display:flex'><div>");
    for (0..50) |_| try markup.appendSlice(a, "<span hidden>skip</span>");
    try markup.appendSlice(a, "LongerContent</div><div>Next</div></div>");
    const doc = try html.Document.parse(a, markup.items, false);
    const page = try Layout.make(a, &doc, 390, TestPage.measure);
    const text = TestPage.findText(&page, "LongerContent").?.rect;
    try std.testing.expect(TestPage.findText(&page, "Next").?.rect.x >= text.x + text.width);
}

test "off-canvas panels with negative viewport margins leave room for the main column" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<style>.grid,.tray{display:flex}.tray{margin-right:-100vw}
        \\.panel{width:100vw} main{flex:1 0 0%}</style>
        \\<div class=grid><div><div class=tray><div class=panel></div></div></div><main>Story</main></div>
    , false);
    for ([_]f32{ 390, 1000 }) |width| {
        const page = try Layout.make(a, &doc, width, TestPage.measure);
        try std.testing.expect(TestPage.findText(&page, "Story").?.rect.x < 24);
    }
}

test "nested flex toolbars shrink and wrap labels without losing button targets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<style>body{margin:0}.row{display:flex;gap:8px;justify-content:space-between}
        \\@media screen and (max-width:480px){.first{width:100%}}</style>
        \\<body><div class=row><button class=first id=first>Table of contents</button>
        \\<div class=row><button id=second>More info</button><button id=third>Read more stories</button></div></div></body>
    , false);
    for ([_]f32{ 320, 390, 768 }) |viewport| {
        const page = try Layout.make(a, &doc, viewport, TestPage.measure);
        try std.testing.expectEqual(viewport, page.width);
        var last: f32 = 0;
        var wrapped = false;
        for ([_][]const u8{ "first", "second", "third" }) |name| {
            const id = doc.find(name).?;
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
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><div style="display:flex;gap:10px">
        \\<input id=left style="width:50%;min-width:0;flex-grow:1;max-width:120px">
        \\<input id=right style="flex:1;min-width:0"></div>
        \\<div style="display:flex"><div style="min-width:0;flex:1 1 auto">
        \\abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz</div><button id=go style="flex:none">Go</button></div></body>
    , false);
    const page = try Layout.make(a, &doc, 400, TestPage.measure);
    try std.testing.expectEqual(@as(f32, 120), page.fieldRect(doc.find("left").?).?.width);
    try std.testing.expectEqual(@as(f32, 270), page.fieldRect(doc.find("right").?).?.width);
    try std.testing.expectEqual(@as(f32, 400), page.width);
    const go = page.fieldRect(doc.find("go").?).?;
    try std.testing.expectApproxEqAbs(@as(f32, 400), go.x + go.width, 0.01);
}

test "overflow clips nested slides, positioned controls and hit regions to the padding box" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><div style="width:180px;overflow:hidden;position:relative">
        \\<div style="display:flex;overflow-x:clip;width:160px">
        \\<div style="flex:none;width:120px">Visible</div>
        \\<a href=/more id=link style="flex:none;width:120px;background:red">More</a>
        \\<button id=off style="flex:none">Offscreen</button></div>
        \\<div style="position:absolute;top:40px;left:0;width:100px"><button id=outside>Outside</button></div>
        \\</div></body>
    , false);
    const page = try Layout.make(a, &doc, 200, TestPage.measure);
    try std.testing.expectEqual(@as(f32, 200), page.width);
    try std.testing.expectEqual(doc.find("link").?, page.hit(129, 5).?);
    try std.testing.expect(page.hit(165, 5) == null);
    try std.testing.expect(page.fields.items.len == 0);
    var partial = false;
    for (page.commands.items) |command| {
        try std.testing.expect(command.visibleRect().x + command.visibleRect().width <= 160);
        if (command.content == .box) {
            try std.testing.expect(command.needsClip());
            try std.testing.expectEqual(@as(f32, 40), command.visibleRect().width);
            partial = true;
        }
    }
    try std.testing.expect(partial);
}

test "unclipped preformatted lines remain reachable and resize removes horizontal overflow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><pre><a href=/code id=code>0123456789012345678901234567890123456789</a></pre></body>
    , false);
    const narrow = try Layout.make(a, &doc, 200, TestPage.measure);
    try std.testing.expectEqual(@as(f32, 320), narrow.width);
    const hit = narrow.hits.items[0];
    try std.testing.expectEqual(doc.find("code").?, narrow.hit(300, hit.rect.y + 1).?);
    const wide = try Layout.make(a, &doc, 500, TestPage.measure);
    try std.testing.expectEqual(@as(f32, 500), wide.width);
}

test "button label lines wrap at spaces and split long tokens at character boundaries" {
    var lines = ButtonLines{ .remaining = "A short label 🍎🍎🍎" };
    for ([_][]const u8{ "A short", "label", "🍎🍎", "🍎" }) |part|
        try std.testing.expectEqualStrings(part, lines.next(TestPage.measure, .{}, 64).?);
    try std.testing.expect(lines.next(TestPage.measure, .{}, 64) == null);
}

test "explicit padding replaces default button chrome in a narrow flex header" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><div style="display:flex;justify-content:flex-end;gap:5px">
        \\<button style="padding:0 5px">Save</button>
        \\<button id=small style="padding:0 5px">X</button></div></body>
    , false);
    const page = try Layout.make(a, &doc, 65, TestPage.measure);
    try std.testing.expectEqual(@as(f32, 65), page.width);
    try std.testing.expectEqual(@as(f32, 18), page.fieldRect(doc.find("small").?).?.width);
}

test "nested clips move with aligned inline boxes and retain the image aspect ratio" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = try html.Document.parse(a,
        \\<body style="margin:0;text-align:right"><div style="display:inline-block;overflow:hidden;width:100px;height:20px">
        \\<a href=/image><img src=/test></a></div></body>
    , false);
    var handle: u8 = 0;
    doc.nodes.items[doc.images.items[0]].image = .{ .handle = &handle, .width = 100, .height = 80 };
    const page = try Layout.make(a, &doc, 300, TestPage.measure);
    const image = page.commands.items[0];
    try std.testing.expect(image.content == .image);
    try std.testing.expectEqual(@as(f32, 80), image.rect.height);
    try std.testing.expectEqual(Rect{ .x = 200, .y = 0, .width = 100, .height = 20 }, image.visibleRect());
    try std.testing.expect(page.hit(230, 10) != null);
    try std.testing.expect(page.hit(230, 40) == null);
}

test "inline tables grow past their declared height and keep caption links above the next thumbnail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = try html.Document.parse(a,
        \\<style>body{margin:0}table{display:inline-table;width:175px;height:180px}
        \\img{height:140px}td{padding:7px}</style><body>
        \\<table><tr><td><img src=/first></td></tr>
        \\<tr><td><a href=/details id=details>Two animals in a winter garden<div>photos.example</div></a></td></tr></table><table>
        \\<tr><td><img src=/second></td></tr><tr><td>Short</td></tr></table><table>
        \\<tr><td><a id=third href=/third><img src=/third></a></td></tr></table></body>
    , false);
    var handle: u8 = 0;
    for (doc.images.items) |id| doc.nodes.items[id].image = .{ .handle = &handle, .width = 140, .height = 140 };
    for ([_]f32{ 350, 200 }) |width| {
        const page = try Layout.make(a, &doc, width, TestPage.measure);
        var images: [3]Rect = undefined;
        var count: usize = 0;
        for (page.commands.items) |command| {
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
        try std.testing.expectEqual(doc.find("details").?, page.hit(source.x + 2, source.y + source.height - 1).?);
        try std.testing.expectEqual(doc.find("third").?, page.hit(images[2].x + 2, images[2].y + 2).?);
    }
}

test "row and cell heights are lower bounds and a taller table still reserves its height" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<style>body,td{margin:0;padding:0}</style><body>
        \\<table style="height:200px"><tbody>
        \\<tr style="height:50px"><td>First</td></tr>
        \\<tr><td style="height:10px">Second<br>Wrapped</td><td>Side</td></tr>
        \\<tr><td style="height:60px">Third</td></tr>
        \\<tr><td>Last</td></tr></tbody></table><div>After</div></body>
    , false);
    const page = try Layout.make(a, &doc, 600, TestPage.measure);
    const second = TestPage.findText(&page, "Second").?.rect;
    const wrapped = TestPage.findText(&page, "Wrapped").?.rect;
    const third = TestPage.findText(&page, "Third").?.rect;
    try std.testing.expectEqual(@as(f32, 50), second.y);
    try std.testing.expect(third.y >= wrapped.y + wrapped.height);
    try std.testing.expectEqual(third.y + 60, TestPage.findText(&page, "Last").?.rect.y);
    try std.testing.expectEqual(@as(f32, 200), TestPage.findText(&page, "After").?.rect.y);
}

test "aligned flex items move clips, anchors, editors and positioned children together" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0;--align:center;--ink:rebeccapurple">
        \\<div style="display:flex;height:100px;align-items:var(--align);justify-content:space-evenly">
        \\<a href="/jump" id=link style="width:100px;height:30px;position:relative;overflow:hidden;background:var(--ink)">
        \\<span style="position:absolute;left:4px;top:3px">Jump</span></a>
        \\<input id=q style="width:100px;height:32px;align-self:flex-end">
        \\</div></body>
    , false);
    const page = try Layout.make(a, &doc, 500, TestPage.measure);
    const link = doc.find("link").?;
    const q = doc.find("q").?;
    const field = page.fieldRect(q).?;
    try std.testing.expectEqual(@as(f32, 300), field.x);
    try std.testing.expectEqual(@as(f32, 100), field.y + field.height);
    try std.testing.expectEqual(field.y, page.anchors.get(q).?);
    try std.testing.expectEqual(q, page.hit(302, 98).?);
    try std.testing.expectEqual(@as(f32, 35), page.anchors.get(link).?);
    try std.testing.expectEqual(@as(u32, 0xff663399), page.commands.items[0].content.box.background);
    try std.testing.expectEqual(@as(f32, 35), page.commands.items[0].rect.y);
    const jump = TestPage.findText(&page, "Jump").?;
    try std.testing.expectEqual(@as(f32, 104), jump.rect.x);
    try std.testing.expectEqual(@as(f32, 38), jump.rect.y);
    try std.testing.expectEqual(jump.rect, jump.visibleRect());
    try std.testing.expectEqual(link, page.hit(110, 40).?);
    try std.testing.expect(page.hit(110, 1) == null);
}

test "wrapped flex rows align independently and columns align across the available width" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><style>main,section{display:flex;align-items:center} main{flex-wrap:wrap;row-gap:10px}
        \\section{flex-direction:column} div{width:100px;height:20px}</style>
        \\<main><div style="height:60px"></div><div>A</div><div>B</div><div style="height:40px"></div></main>
        \\<section><div>C</div><div style="align-self:end">D</div></section></body>
    , false);
    const page = try Layout.make(a, &doc, 220, TestPage.measure);
    try std.testing.expectEqual(@as(f32, 20), TestPage.findText(&page, "A").?.rect.y);
    try std.testing.expectEqual(@as(f32, 80), TestPage.findText(&page, "B").?.rect.y);
    try std.testing.expectEqual(@as(f32, 60), TestPage.findText(&page, "C").?.rect.x);
    try std.testing.expectEqual(@as(f32, 120), TestPage.findText(&page, "D").?.rect.x);
}

test "responsive links can inherit wrapping and color without styling placeholder anchors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<style>body{margin:0;color:#124} a:any-link {color:blue;white-space:nowrap}
        \\a:link {font-weight:bold;color:inherit}
        \\@media(max-width:100px){a:any-link{white-space:inherit}}</style>
        \\<body><a href=/more>Public resources</a><a>Stub</a></body>
    , false);
    const narrow = try Layout.make(a, &doc, 96, TestPage.measure);
    const first = TestPage.findText(&narrow, "Public").?;
    const second = TestPage.findText(&narrow, "resources").?;
    try std.testing.expectEqual(@as(f32, 96), narrow.width);
    try std.testing.expect(second.rect.y > first.rect.y);
    try std.testing.expect(first.content.text.font.bold);
    try std.testing.expectEqual(@as(u32, 0xff112244), first.content.text.font.color);
    try std.testing.expect(!TestPage.findText(&narrow, "Stub").?.content.text.font.bold);
    const wide = try Layout.make(a, &doc, 240, TestPage.measure);
    try std.testing.expect(!TestPage.findText(&wide, "Public").?.content.text.font.wrap_text);
}

test "centered table spans share column edges and preserve intrinsic marker widths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><center><table width="80%" bgcolor="#eee" cellpadding="0" cellspacing="0">
        \\<tr><td bgcolor="#f60"><table width="100%" cellpadding="0" cellspacing="0">
        \\<tr><td align="right">1.</td><td style="width:14px"></td><td>First</td></tr>
        \\<tr><td colspan="2"></td><td><a id=more href="/more">Details</a></td></tr>
        \\<tr><td align="right">20.</td><td></td><td>Another very long title with enough text to wrap on small screens</td></tr>
        \\<tr><td colspan="3">Full</td></tr></table></td></tr></table></center></body>
    , false);
    for ([_]f32{ 360, 1000 }) |width| {
        const page = try Layout.make(a, &doc, width, TestPage.measure);
        const outer = page.commands.items[0];
        const inner = page.commands.items[1];
        try std.testing.expectEqual(@as(u32, 0xffeeeeee), outer.content.box.background);
        try std.testing.expectEqual(@as(u32, 0xffff6600), inner.content.box.background);
        try std.testing.expectEqual(width * 0.1, inner.rect.x);
        try std.testing.expectEqual(width * 0.8, inner.rect.width);
        const first = TestPage.findText(&page, "First").?.rect;
        const details = TestPage.findText(&page, "Details").?.rect;
        const marker = TestPage.findText(&page, "1.").?.rect;
        try std.testing.expectEqual(first.x, details.x);
        try std.testing.expectEqual(first.x, TestPage.findText(&page, "Another").?.rect.x);
        try std.testing.expectEqual(marker.x + marker.width + 14, first.x);
        try std.testing.expect(first.x < outer.rect.x + 50);
        try std.testing.expect(details.y >= first.y + first.height);
        try std.testing.expectEqual(doc.find("more").?, page.hit(details.x + 1, details.y + 1).?);
        try std.testing.expectEqual(inner.rect.x, TestPage.findText(&page, "Full").?.rect.x);
    }
}

test "cell spacing and vertical alignment move contents while backgrounds cover the row" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><table cellspacing=3 cellpadding=2>
        \\<tr height="60"><td valign=top>Top</td><td bgcolor=blue><a id=m href="/m">Middle</a></td>
        \\<td valign=top style="vertical-align:bottom">Bottom</td></tr></table></body>
    , false);
    const page = try Layout.make(a, &doc, 480, TestPage.measure);
    const top = TestPage.findText(&page, "Top").?.rect;
    const middle = TestPage.findText(&page, "Middle").?.rect;
    const bottom = TestPage.findText(&page, "Bottom").?.rect;
    try std.testing.expectEqual(@as(f32, 5), top.x);
    try std.testing.expectEqual(@as(f32, 5), top.y);
    try std.testing.expectEqual(@as(f32, 33), middle.y + middle.height / 2);
    try std.testing.expectEqual(@as(f32, 61), bottom.y + bottom.height);
    try std.testing.expectEqual(doc.find("m").?, page.hit(middle.x + 2, middle.y + 2).?);
    try std.testing.expectEqual(@as(f32, 60), page.commands.items[1].rect.height);
}

test "equal grid tracks use row lines, gaps and the nearest container's inline size" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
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
    , false);
    const page = try Layout.make(a, &doc, 800, TestPage.measure);
    const left = TestPage.findText(&page, "A").?.rect;
    const center = TestPage.findText(&page, "B").?.rect;
    try std.testing.expectEqual(@as(f32, 110), center.x);
    try std.testing.expectEqual(left.y, center.y);
    try std.testing.expect(TestPage.findText(&page, "C").?.rect.y >= left.y + left.height);
    const top = TestPage.findText(&page, "D").?.rect;
    const body = TestPage.findText(&page, "E").?.rect;
    try std.testing.expectEqual(top.x, body.x);
    try std.testing.expectEqual(top.y + 30, body.y);
}

test "wrapped flex navigation measures the entire row and distributes auto margins before justification" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><div style="display:flex;justify-content:center">
        \\<div><nav style="display:flex;gap:10px;overflow:hidden"><div>One</div><div>Two</div></nav></div>
        \\<div style="margin-inline-start:auto">End</div></div></body>
    , false);
    const page = try Layout.make(a, &doc, 320, TestPage.measure);
    try std.testing.expectEqual(@as(f32, 0), TestPage.findText(&page, "One").?.rect.x);
    const two = TestPage.findText(&page, "Two").?.visibleRect();
    try std.testing.expectEqual(@as(f32, 34), two.x);
    try std.testing.expectEqual(@as(f32, 24), two.width);
    try std.testing.expectEqual(@as(f32, 296), TestPage.findText(&page, "End").?.rect.x);
}

test "inline SVG paths use the current color, auto aspect ratio and enclosing link" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><a id="brand" href="/" style="color:#123456">
        \\<svg viewBox="0 0 20 10" fill="none" width="90" style="height:15px;width:auto">
        \\<path fill="currentColor" d="M0 0L20 10L0 10Z"/><path fill="red" opacity="0" d="M0 0L1 1Z"/>
        \\<script>inert</script></svg></a></body>
    , false);
    const page = try Layout.make(a, &doc, 320, TestPage.measure);
    var paths: usize = 0;
    for (page.commands.items) |cmd| if (cmd.content == .path) {
        paths += 1;
        try std.testing.expectEqual(@as(u32, 0xff123456), cmd.content.path.fill);
        try std.testing.expectEqual(@as(f32, 30), cmd.rect.width);
        try std.testing.expectEqual(doc.find("brand"), page.hit(cmd.rect.x + 1, cmd.rect.y + 1));
    };
    try std.testing.expectEqual(@as(usize, 1), paths);
    try std.testing.expect(TestPage.findText(&page, "inert") == null);
}

test "clipped positioned labels and closed dialogs do not extend the viewport" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><dialog>Closed</dialog><dialog open>Open</dialog>
        \\<span style="position:absolute;top:0;left:500px;clip-path:inset(50%)">Clipped</span>
        \\<div style="position:fixed;opacity:0;pointer-events:none">Drawer</div></body>
    , false);
    const page = try Layout.make(a, &doc, 320, TestPage.measure);
    for ([_][]const u8{ "Closed", "Drawer", "Clipped" }) |label| try std.testing.expect(TestPage.findText(&page, label) == null);
    try std.testing.expect(TestPage.findText(&page, "Open") != null);
    try std.testing.expectEqual(@as(f32, 320), page.width);
}

test "inset clipping includes the background and hit region and restores the parent clip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><a id=link href="/" style="display:block;overflow:hidden;clip-path:inset(25% 10px);background:red;height:40px">Text</a>
        \\<div>Outside</div></body>
    , false);
    const page = try Layout.make(a, &doc, 200, TestPage.measure);
    try std.testing.expectEqual(Rect{ .x = 10, .y = 10, .width = 180, .height = 20 }, page.commands.items[0].visibleRect());
    try std.testing.expectEqual(doc.find("link"), page.hit(15, 15));
    try std.testing.expect(page.hit(15, 5) == null);
    try std.testing.expect(page.hit(2, 15) == null);
    const next = TestPage.findText(&page, "Outside").?;
    try std.testing.expectEqual(next.rect, next.visibleRect());
}

test "fitted labels stop at UTF-8 boundaries for both width and run size" {
    const fit = rendering.fittingText;
    try std.testing.expectEqualStrings("a猫", fit(TestPage.measure, "a猫🐈", .{}, 32));
    try std.testing.expectEqualStrings("", fit(TestPage.measure, "🐈", .{}, 8));
    const prefix: [255]u8 = @splat('a');
    try std.testing.expectEqualStrings(&prefix, fit(TestPage.measure, &(prefix ++ "猫".*), .{}, 3000));
}

test "a constrained image keeps its reserved space when decoded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><img src=/photo style="display:block;margin:auto;width:400px;height:200px;max-width:100px">After</body>
    , false);
    const node = &doc.nodes.items[doc.images.items[0]];
    node.image_pending = true;
    const pending = try Layout.make(a, &doc, 300, TestPage.measure);
    var handle: u8 = 0;
    node.image_pending = false;
    node.image = .{ .handle = &handle, .width = 400, .height = 200 };
    const ready = try Layout.make(a, &doc, 300, TestPage.measure);
    try std.testing.expectEqual(Rect{ .x = 100, .y = 0, .width = 100, .height = 50 }, ready.commands.items[0].rect);
    try std.testing.expectEqual(TestPage.findText(&pending, "After").?.rect, TestPage.findText(&ready, "After").?.rect);
}

test "a fitting word reuses its measured width when drawn" {
    const Counter = struct {
        var calls: usize = 0;
        fn measure(text: []const u8, font: Font) f32 {
            if (std.mem.eql(u8, text, "second")) calls += 1;
            return TestPage.measure(text, font);
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a, "<p>first second</p>", false);
    Counter.calls = 0;
    const layout = try Layout.make(a, &doc, 240, Counter.measure);
    try std.testing.expectEqual(1, Counter.calls);
    try std.testing.expectEqual(48, TestPage.findText(&layout, "second").?.rect.width);
}

test "grid auto placement wraps a span and skips hidden children" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a,
        \\<body style="margin:0"><div style="display:grid;grid-template-columns:repeat(3,1fr);gap:10px">
        \\<div style="grid-column:span 2">A</div>
        \\<div style="grid-column:span 2">B</div>
        \\<div hidden>Hidden</div><div>C</div><div>D</div></div></body>
    , false);
    const page = try Layout.make(a, &doc, 320, TestPage.measure);
    const b = TestPage.findText(&page, "B").?.rect;
    const c = TestPage.findText(&page, "C").?.rect;
    try std.testing.expectEqual(0, b.x);
    try std.testing.expectEqual(220, c.x);
    try std.testing.expectEqual(b.y, c.y);
    try std.testing.expectEqual(b.y + b.height + 10, TestPage.findText(&page, "D").?.rect.y);
}
