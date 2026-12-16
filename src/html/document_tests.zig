const std = @import("std");
const doc_types = @import("document.zig");
const parser = @import("parser.zig");
const NodeId = doc_types.NodeId;
const StyleCache = doc_types.StyleCache;
const css = @import("../css/style.zig");

test "HTML links, entities, malformed shorthand, ordered resources and raw script" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parser.parse(arena.allocator(), "<title>Fish &amp; chips</title><style>.item{color:red}</style><link rel=stylesheet href=/a.css>" ++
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
    const doc = try parser.parse(arena.allocator(), "<div id='' data-test='first &amp; second' DATA-TEST=duplicate></div>" ++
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
    const doc = try parser.parse(arena.allocator(), "<script nonce=Cat NoNcE=Cat>duplicate()</script>" ++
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
    var doc = try parser.parse(arena.allocator(), "<style>p{color:red} .x{color:green} #top{background:#abc}</style>" ++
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
    const doc = try parser.parse(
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
    const doc = try parser.parse(alloc,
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
    var doc = try parser.parse(arena.allocator(),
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
        var doc = try parser.parse(arena.allocator(), markup, false);
        try doc.freezeBase(url, case[1]);
        try std.testing.expectEqualStrings(case[2], doc.base_url orelse url);
    }
}

test "unmarked page links do not imply sequential navigation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parser.parse(arena.allocator(), "<a href='?start=20'>Next</a><a rel=previously href='?start=0'>Previous</a>", false);
    for ([_]bool{ true, false }) |forward|
        try std.testing.expect((try doc.sequenceTarget(std.testing.allocator, "https://books.example/", forward)) == null);
}

test "escaped selectors and layered declarations use document order, including late external styles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = try parser.parse(a,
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

test "style cache follows appended nodes and invalidates provisional container widths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var doc = try parser.parse(arena.allocator(),
        \\<style>div { width:10px } @container (min-width:200px) { div { width:50px } }</style>
        \\<section id=parent><div id=first></div></section>
    , false);
    var cache: StyleCache = .{};
    doc.style_cache = &cache;
    const parent = doc.find("parent").?;
    const first = doc.find("first").?;
    try std.testing.expectEqual(10, doc.cascade(first, 400).width.?.value);
    try doc.setChildContainer(parent, 240);
    try std.testing.expectEqual(50, doc.cascade(first, 400).width.?.value);

    const added = try doc.append(parent, .{ .tag = .div, .name = "div" });
    try doc.setChildContainer(parent, 120);
    for ([_]NodeId{ first, added }) |id| try std.testing.expectEqual(10, doc.cascade(id, 400).width.?.value);
    try doc.setChildContainer(parent, 240);
    try std.testing.expectEqual(50, doc.cascade(added, 400).width.?.value);
    try std.testing.expectEqual(10, doc.cascade(added, 800).width.?.value);
    try std.testing.expect(doc.containerWidth(first) == null);
}

test "dimension variables use the nearest declaration with matching case and viewport" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var doc = try parser.parse(arena.allocator(),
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
    const doc = try parser.parse(arena.allocator(),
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
    const doc = try parser.parse(arena.allocator(),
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
    const doc = try parser.parse(arena.allocator(),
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
    var doc = try parser.parse(arena.allocator(),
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
    const doc = try parser.parse(arena.allocator(),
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

test "escaped braces preserve following responsive rules, compound alternatives and sibling selectors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cache: StyleCache = .{};
    var doc = try parser.parse(a,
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

test "form attributes share decoded text and keep literal method tokens" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parser.parse(arena.allocator(),
        \\<form id="f" action="/save?a=1&amp;b=2" method="post">
        \\  <label id="l" for="a&amp;b">Name</label>
        \\  <input id="a&amp;b" name="a&amp;b" value="A &amp;amp; B" placeholder="x &lt; y">
        \\  <button id="s" formaction="/send?a&amp;b" formmethod="p&#111;st">Save</button>
        \\  <select><option id="o" label="A &amp; B" value="a&amp;b" selected></option></select>
        \\</form>
    , false);
    const form = doc.get(doc.find("f").?).form.?;
    try std.testing.expectEqualStrings("/save?a=1&b=2", form.action);
    try std.testing.expect(form.method == .post);
    const input = doc.get(doc.find("a&b").?);
    try std.testing.expectEqualStrings(input.id, doc.get(doc.find("l").?).label_for.?);
    try std.testing.expectEqualStrings("a&b", input.control.?.name);
    try std.testing.expectEqualStrings("A &amp; B", input.control.?.value());
    try std.testing.expectEqualStrings("x < y", input.control.?.placeholder);
    const button = doc.get(doc.find("s").?).control.?;
    try std.testing.expectEqualStrings("/send?a&b", button.action.?);
    try std.testing.expect(button.method == .get);
    const option = doc.get(doc.find("o").?).option.?;
    try std.testing.expectEqualStrings("A & B", option.label.?);
    try std.testing.expectEqualStrings("a&b", option.value.?);
    try std.testing.expect(option.selected);
}

test "first layer overrides hints and ranks variables like ordinary declarations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parser.parse(arena.allocator(),
        \\<style>
        \\@layer base { * { width:32px; --size:18px!important; height:18px!important } }
        \\@layer theme { #icon { --size:24px!important; height:24px!important } }
        \\</style><img id=icon width=80 style="font-size:var(--size)">
    , false);
    const style = doc.cascade(doc.find("icon").?, 320);
    try std.testing.expectEqual(32, style.width.?.value);
    try std.testing.expectEqual(18, style.height.?.value);
    try std.testing.expectEqual(style.height, style.size);
}

test "HTML parser keeps normalized names and text after its input changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var source = "<DIV id=box><TEXTAREA>\r\nCats &amp; dogs</TEXTAREA><text>x</text></DIV>".*;
    const doc = try parser.parse(arena.allocator(), &source, false);
    @memset(&source, '!');
    const box = doc.get(doc.find("box").?);
    const field = doc.get(box.first.?);
    try std.testing.expectEqualStrings("div", box.name);
    try std.testing.expectEqualStrings("Cats & dogs", field.control.?.value());
    try std.testing.expectEqual(doc_types.Tag.unknown, doc.get(field.next.?).tag);
}
