const scripts = @import("../browser/scripts.zig");
const std = @import("std");
const nav = @import("../net/navigation.zig");
const allocator = std.heap.c_allocator;
const app = @import("../browser/api.zig");
const fixture_http = @import("http.zig");
const complete = fixture_http.complete;
const png = fixture_http.png;
const browser = &app.browser;
const Page = @import("../browser/page.zig").Page;
extern fn platform_script_pump() void;

fn waitForScript(page: *const Page) bool {
    for (0..1800) |_| {
        if (page.script.job == null) return true;
        platform_script_pump();
    }
    return false;
}

export fn browser_check_jsc() bool {
    browser.fixture_transport = true;
    defer browser.fixture_transport = false;
    defer app.browser_shutdown();
    checkScripts() catch |err| {
        const diagnostic = if (browser.page) |page| page.script.diagnostic orelse "" else "";
        std.debug.print("JavaScriptCore smoke test: {s} {s}\n", .{ @errorName(err), diagnostic });
        return false;
    };
    return true;
}

fn checkScripts() !void {
    const origin = "https://127.0.0.1:8443";
    if (!app.browser_set_script_origin(origin)) return error.BadFixtureOrigin;
    try checkWorkerRecovery(origin);
    try checkControlledScript(origin);
}

export fn browser_replay_scripts(path: [*:0]const u8, data: [*]const u8, length: usize, csp: [*:0]const u8) bool {
    if (length == 0 or length > nav.max_document) return false;
    browser.fixture_transport = true;
    browser.replaying_scripts = true;
    defer {
        app.browser_shutdown();
        browser.fixture_transport = false;
        browser.replaying_scripts = false;
    }
    const origin = "https://127.0.0.1:8443";
    if (!app.browser_set_script_origin(origin)) return false;
    const url = nav.resolveScriptNavigation(allocator, origin ++ "/", std.mem.span(path)) catch {
        std.debug.print("Invalid path for the loopback fixture origin.\n", .{});
        return false;
    };
    defer allocator.free(url);
    browser.navigate(url, .visit);
    const initial = browser.pending orelse return false;
    fixture_http.document(initial.request.id, data[0..length], csp);
    const page = browser.page orelse return false;
    if (!page.script.active()) {
        std.debug.print("Document policy disabled script execution.\n", .{});
        return false;
    }
    const clock = std.Io.Clock.awake;
    const io = std.Io.Threaded.global_single_threaded.io();
    const deadline = clock.now(io).nanoseconds + 10 * std.time.ns_per_s;
    while (clock.now(io).nanoseconds < deadline) {
        if (page.script.phase == .failed) {
            std.debug.print("Worker failed: {s}\n", .{page.script.diagnostic orelse "unknown error"});
            return false;
        }
        if (browser.pending != null or browser.firstResource() != null or
            (page.script.fetches.items.len > 0 and page.script.fetches.items[0].request != null))
        {
            const target, const kind: []const u8 = if (browser.pending) |pending|
                .{ pending.url, "navigation" }
            else if (browser.firstResource()) |resource|
                .{ resource.url, @tagName(resource.kind) }
            else
                .{ page.script.fetches.items[0].url.?, "fetch" };
            const request_uri = nav.checked(target) catch return false;
            std.debug.print("Offline replay stopped at an outbound {s} request for path {f}.\n", .{
                kind, std.zig.fmtString(request_uri.path.percent_encoded),
            });
            return false;
        }
        if (page.script.ready() and page.script.job == null and page.script.timer == null) {
            std.debug.print("Offline document is idle.\n", .{});
            return page.script.diagnostic == null;
        }
        platform_script_pump();
    }
    std.debug.print("Offline replay reached its time limit.\n", .{});
    return false;
}

fn checkControlledScript(comptime origin: []const u8) !void {
    const document_url = origin ++ "/index.html?q=cats#preview";
    const fixture = @embedFile("fixtures/script-page/index.html");
    const head_start = comptime std.mem.indexOf(u8, fixture, "<head>").? + "<head>".len;
    const head_end = comptime std.mem.indexOf(u8, fixture, "</head>").?;
    const body_end = comptime blk: {
        @setEvalBranchQuota(4096);
        break :blk std.mem.indexOf(u8, fixture, "</body>").?;
    };
    const padding: [96 * 1024]u8 = @splat(' ');
    const source = fixture[0..head_start] ++
        "<script nonce='fixtureNonce'>/*" ++ padding ++ "*/" ++
        "if (document.currentScript !== document.querySelector('script[nonce]')) throw Error('Incorrect inline script');" ++
        "if (document.readyState !== 'loading') throw Error('Wrong initial ready state');" ++
        "if (window !== self || window.location !== document.location || location.href !== '" ++ document_url ++ "' || " ++
        "document.URL !== location.href || location.origin !== '" ++ origin ++ "' || location.host !== '127.0.0.1:8443' || " ++
        "location.hostname !== '127.0.0.1' || location.port !== '8443' || location.protocol !== 'https:' || " ++
        "location.pathname !== '/index.html' || location.search !== '?q=cats' || location.hash !== '#preview') " ++
        "throw Error('Wrong document location');" ++
        "if (document.cookie !== 'visible=old') throw Error('Wrong initial script cookie');" ++
        "document.cookie = 'visible=local; Secure; Path=/';" ++
        "document.cookie = 'sid=overwrite; Secure; Path=/';" ++
        "document.cookie = 'forged=value; HttpOnly; Path=/';" ++
        "if (document.cookie !== 'visible=local') throw Error('Wrong immediate script cookie');" ++
        "globalThis.startup = 'authorized'; globalThis.lifecycle = [];" ++
        "const removed = () => { throw Error('Removed listener ran'); };" ++
        "document.addEventListener('DOMContentLoaded', removed); document.removeEventListener('DOMContentLoaded', removed);" ++
        "document.addEventListener('readystatechange', () => lifecycle.push(document.readyState));" ++
        "document.addEventListener('DOMContentLoaded', (event) => {" ++
        " if (event.type !== 'DOMContentLoaded' || event.target !== document) throw Error('Wrong document event');" ++
        " lifecycle.push(event.type); document.getElementById('status').textContent = startup + ' | ' + lifecycle.join(','); });" ++
        "</script>" ++
        "<script defer src='/deferred.js' type='application/javascript'></script>" ++
        "<script async defer src='/async-unsupported.js'></script>" ++
        fixture[head_start..head_end] ++
        "<link rel=stylesheet href='/compat.css'>" ++
        "<script src='/leave-origin.js'></script><script src='/not-js'></script>" ++
        "<script nonce='invalidNonce'>startup = 'wrong nonce';</script>" ++
        "<script nonce='fixtureNonce' src=''>startup = 'empty src ran inline';</script>" ++
        "<script>startup = 'missing nonce';</script>" ++ fixture[head_end..body_end] ++
        "<p id=timer-result>Waiting for timer.</p>" ++
        "<section><button type=button id=nav-fragment>Fragment</button>" ++
        "<button type=button id=nav-external>External</button>" ++
        "<button type=button id=nav-replace>Replace</button>" ++
        "<p id=compat></p><p id=interval></p><p id=fetch-result></p><p id=fetch-denied></p><p id=fetch-redirect></p></section>" ++ fixture[body_end..];
    app.browser_address(document_url);
    fixture_http.document(browser.pending.?.request.id, source, "script-src 'none'; style-src 'none'");
    if (browser.page.?.script.active() or browser.firstResource() != null) return error.CspAllowedScript;
    app.browser_address(origin ++ "/meta.html");
    const meta = "<meta http-equiv='Content&#45;Security-Policy' content=\"script-src 'none'\">" ++ source ++
        "<noscript><p id=fallback>Fallback</p></noscript>";
    complete(200, "text/html", meta);
    if (browser.page.?.script.active() or browser.firstResource() != null) return error.MetaCspAllowedScript;

    if (browser.page.?.doc.find("fallback") == null or browser.page.?.static()) return error.LostPolicyFallback;
    app.browser_address(document_url);
    app.browser_response_with_headers(browser.pending.?.request.id, 200, null, "text/html", source, source.len, null, "default-src 'none'; script-src 'self' 'nonce-fixtureNonce'; style-src 'self'; img-src 'self'; connect-src 'self'; base-uri 'none'", &.{ "visible=old; Secure; Path=/", "sid=protected; Secure; HttpOnly; Path=/" }, 2);
    const page = browser.page orelse return error.NoControlledPage;
    if (!page.script.active() or page.script.job == null or !waitForScript(page) or page.script.phase == .failed) return error.PageLoadFailed;
    const status = page.doc.find("status") orelse return error.NoStatus;
    if (page.doc.get(status).replacement != null) return error.InlineScriptRan;
    const script = browser.firstResource() orelse return error.NoScriptRequest;
    if (script.kind != .script or !std.mem.eql(u8, script.url, origin ++ "/app.js")) return error.IncorrectScriptRequest;
    fixture_http.redirect(script.request.id, 302, "/scripts/app.js");
    const redirected = browser.firstResource() orelse return error.NoRedirectedScript;
    if (!std.mem.eql(u8, redirected.url, origin ++ "/scripts/app.js")) return error.ScriptRedirectWrong;
    const code = "if (document.currentScript !== document.querySelector('script[src=\"app.js\"]')) throw Error('Incorrect external script');" ++
        "if (globalThis.startup !== 'authorized') throw new Error('Incorrect inline script order');" ++
        "globalThis.startup += ' before external script';" ++ @embedFile("fixtures/script-page/app.js") ++
        @embedFile("fixtures/script-page/compat.js") ++
        "if (document.cookie !== 'visible=local') throw Error('Script cookie was not synchronized');" ++
        "document.addEventListener('DOMContentLoaded', () => {" ++
        "  const result = document.getElementById('fetch-result');" ++
        "  fetch('/api/cats', {method:'GET'}).then(async response => {" ++
        "    if (response.ok || response.status !== 404 || response.bodyUsed || " ++
        "        response.url !== '" ++ origin ++ "/api/result') throw Error('wrong fetch metadata');" ++
        "    const data = await response.json();" ++
        "    let consumed = false; try { await response.text(); } catch (_) { consumed = true; }" ++
        "    if (!response.bodyUsed || !consumed) throw Error('fetch body was reusable');" ++
        "    result.textContent = data.name;" ++
        "  }).catch(error => { result.textContent = String(error); });" ++
        "  fetch('https://example.org/forbidden').then(" ++
        "    () => { document.getElementById('fetch-denied').textContent = 'unexpected response'; }," ++
        "    error => { document.getElementById('fetch-denied').textContent = error.name; });" ++
        "  fetch('/api/redirect').then(" ++
        "    () => { document.getElementById('fetch-redirect').textContent = 'unexpected response'; }," ++
        "    error => { document.getElementById('fetch-redirect').textContent = error.name; });" ++
        "});" ++
        "document.getElementById('nav-fragment').addEventListener('click', () => { window.location = '#timer-result'; });" ++
        "document.getElementById('nav-external').addEventListener('click', () => { location.assign('https://example.org/outside'); });" ++
        "document.getElementById('nav-replace').addEventListener('click', () => {" ++
        "  if (location.hash !== '#timer-result') throw Error('Location fragment was not synchronized');" ++
        "  document.cookie = 'nav=applied; Path=/; Secure';" ++
        "  location.replace('/second?q=next');" ++
        "});" ++
        "if (document.nodeType !== 9 || document.title !== 'Stardust image fixture' || " ++
        "document.documentElement.localName !== 'html' || document.head.tagName !== 'HEAD' || " ++
        "button.parentNode !== document.body || button.ownerDocument !== document || " ++
        "button.getAttribute('TYPE') !== 'button' || button.getAttribute('missing') !== null || !button.hasAttribute('id') || " ++
        "button.nextElementSibling !== document.getElementById('status') || " ++
        "document.getElementById('status').previousElementSibling !== button || " ++
        "button.firstChild.nodeType !== 3 || document.body.children.length !== 7) throw Error('DOM bridge mismatch');" ++
        "const inlineScript = document.head.children[0];" ++
        "if (inlineScript.getAttribute('nonce') !== '') throw Error('Nonce exposed');" ++
        "const cancelled = setTimeout(() => { throw Error('Cancelled timer ran'); }, 0);" ++
        "clearTimeout(cancelled);" ++
        "const timerTrace = [];" ++
        "setTimeout(() => { timerTrace.push('first'); }, 0);" ++
        "setTimeout(function(value) { if (this !== window) throw Error('Wrong timer receiver'); timerTrace.push(value);" ++
        "  setTimeout(() => { document.getElementById('timer-result').textContent = timerTrace.join(','); }, 0);" ++
        "}, 250, 'second');" ++
        "const rejected = document.createElement('img');" ++
        "rejected.src = 'https://example.org/x.png'; preview.appendChild(rejected);";
    fixture_http.respond(redirected.request.id, 200, "text/javascript; charset=UTF-8", code);
    if (page.script.job == null or !waitForScript(page) or page.script.phase == .failed) return error.ScriptExecutionFailed;

    const outbound = browser.firstResource() orelse return error.NoCrossOriginScriptFixture;
    fixture_http.redirect(outbound.request.id, 302, "https://example.org/elsewhere.js");
    const non_script = browser.firstResource() orelse return error.NoMimeFixture;
    if (!std.mem.eql(u8, non_script.url, origin ++ "/not-js")) return error.CrossOriginRedirectFollowed;
    const unexpected = "document.getElementById('status').textContent='Wrong MIME ran';";
    fixture_http.respond(non_script.request.id, 200, "text/plain", unexpected);
    if (!waitForScript(page) or page.script.ready() or page.script.phase == .failed or page.script.diagnostic != null)
        return error.IncorrectDeferredSequence;
    const deferred = browser.firstResource() orelse return error.NoDeferredScript;
    if (deferred.kind != .script or !std.mem.eql(u8, deferred.url, origin ++ "/deferred.js")) return error.WrongDeferredScript;
    const deferred_code =
        "if (document.readyState !== 'interactive' || lifecycle.join(',') !== 'interactive' || " ++
        "document.currentScript !== document.querySelector('script[defer]')) throw Error('Incorrect deferred state');" ++
        "lifecycle.push('deferred');";
    fixture_http.respond(deferred.request.id, 200, "application/javascript", deferred_code);
    if (page.script.job == null or !waitForScript(page) or !page.script.ready() or page.script.phase == .failed or page.script.diagnostic != null)
        return error.ScriptSequenceFailed;
    if (!std.mem.eql(u8, page.doc.get(status).replacement orelse "", "authorized before external script | interactive,deferred,DOMContentLoaded"))
        return error.IncorrectDocumentLifecycle;
    const compat = page.doc.find("compat") orelse return error.MissingCompatibilityFixture;
    const style = browser.firstResource() orelse return error.NoPendingStylesheet;
    if (style.kind != .css or page.script.phase == .loaded or !std.mem.eql(u8, page.doc.get(compat).replacement orelse "", "interactive"))
        return error.LoadBeforeStylesheet;
    const sheet = "section { display: block }";
    fixture_http.respond(style.request.id, 200, "text/css", sheet);
    if (page.script.phase != .loaded or !waitForScript(page) or page.script.phase == .failed or page.script.diagnostic != null or
        !std.mem.eql(u8, page.doc.get(compat).replacement orelse "", "loaded")) return error.IncorrectWindowLoad;

    try checkControlledFetch(page, origin);

    if (page.script.timer) |timer| {
        app.browser_script_timer(browser.page_generation - 1, timer);
        app.browser_script_timer(browser.page_generation, timer + 1);
        if (page.script.timer != timer or page.script.job != null) return error.StaleTimerDispatched;
    }
    const interval_result = page.doc.find("interval") orelse return error.NoIntervalResult;
    const timer_result = page.doc.find("timer-result") orelse return error.NoTimerResult;
    for (0..1800) |_| {
        if (page.script.phase == .failed or page.script.diagnostic != null) return error.TimerFailed;
        if (std.mem.eql(u8, page.doc.get(timer_result).replacement orelse "", "first,second") and
            std.mem.eql(u8, page.doc.get(interval_result).replacement orelse "", "interval complete")) break;
        platform_script_pump();
    } else return error.TimersDidNotRun;
    if (page.script.timer != null or page.script.job != null) return error.TimerQueueNotCleared;

    try clickControlledButton(page, "show-image");
    if (!std.mem.eql(u8, page.doc.get(compat).replacement orelse "", "click bubbled")) return error.ClickDidNotBubble;
    if (!std.mem.eql(u8, page.doc.get(status).replacement orelse "", "Image added.")) return error.NoClickMutation;
    const preview = page.doc.find("preview") orelse return error.NoPreview;
    if (page.doc.images.items.len != 1 or page.doc.get(preview).first != page.doc.images.items[0]) return error.IncorrectImageMutation;
    const image_request = browser.firstResource() orelse return error.NoImageRequest;
    if (image_request.kind != .image or !std.mem.eql(u8, image_request.url, origin ++ "/preview.png")) return error.ImageRequestWrong;
    fixture_http.respond(image_request.request.id, 200, "image/png", png);
    const image = page.doc.get(page.doc.images.items[0]).image orelse return error.NoDecodedImage;
    if (image.width != 160 or image.height != 96) return error.WrongImageSize;
    for (page.layout.commands.items) |command| {
        if (command.content == .image and command.content.image == image.handle) break;
    } else return error.NoImagePaintCommand;

    const cookie = browser.requestCookie(document_url, true) orelse return error.NoHostCookie;
    defer allocator.free(cookie);
    if (!std.mem.eql(u8, cookie, "visible=local; sid=protected")) return error.HostCookieStateWrong;

    try clickControlledButton(page, "nav-external");
    if (browser.pending != null or browser.page != page) return error.ExternalScriptNavigationStarted;

    try clickControlledButton(page, "nav-fragment");
    if (browser.pending != null or browser.page != page or
        !std.mem.eql(u8, browser.history.current().?, origin ++ "/index.html?q=cats#timer-result"))
        return error.FragmentScriptNavigationWrong;

    const history_size = browser.history.entries.items.len;
    const previous = browser.history.step(false) orelse return error.PreviousFixtureEntryMissing;
    try clickControlledButton(page, "nav-replace");
    const attempted = browser.pending orelse return error.NoScriptNavigation;
    if (attempted.action != .replace or attempted.source != .script or
        !std.mem.eql(u8, attempted.url, origin ++ "/second?q=next")) return error.WrongScriptNavigation;
    const outgoing = browser.requestCookie(attempted.url, attempted.first_party) orelse return error.NoNavigationCookie;
    defer allocator.free(outgoing);
    if (!std.mem.eql(u8, outgoing, "visible=local; sid=protected; nav=applied")) return error.CookieWriteAfterNavigation;
    fixture_http.redirect(attempted.request.id, 302, "https://example.org/outside");
    if (browser.pending != null or browser.page != page) return error.ScriptNavigationFollowedExternalRedirect;

    try clickControlledButton(page, "nav-replace");
    const final =
        "<!doctype html><html><head><title>Same-origin destination</title>" ++
        "<script nonce='startup'>" ++
        "if (window.navigator !== navigator || navigator.cookieEnabled !== true) throw Error('Navigator unavailable');" ++
        "const start = performance.now();" ++
        "if (!Number.isFinite(start) || start < 0 || window.btoa('cats') !== 'Y2F0cw==' || " ++
        "    window.btoa('\\xff') !== '/w==' || window.btoa('') !== '') throw Error('Startup API mismatch');" ++
        "let rejected = false; try { window.btoa('\\u0100'); } catch (error) { rejected = error.name === 'InvalidCharacterError'; }" ++
        "if (!rejected) throw Error('btoa accepted a non-Latin-1 value');" ++
        "document.cookie = 'startup=cat; Max-Age=60; Path=/; Secure';" ++
        "if (!document.cookie.includes('startup=cat')) throw Error('Max-Age cookie missing');" ++
        "document.addEventListener('DOMContentLoaded', () => {" ++
        "  if (performance.now() < start || globalThis.unexpected) throw Error('Invalid startup state');" ++
        "  if (!document.cookie.includes('startup=cat')) throw Error('Max-Age cookie projection missing');" ++
        "  setTimeout(() => { if (performance.now() <= start) throw Error('Clock did not advance');" ++
        "    document.getElementById('result').textContent = 'Startup complete'; }, 20); });" ++
        "</script><script>globalThis.unexpected = true;</script><script src='/unexpected.js'></script>" ++
        "</head><body><p id='result'>Waiting for startup.</p></body></html>";
    fixture_http.document(browser.pending.?.request.id, final, "object-src 'none'; base-uri 'self'; script-src 'nonce-startup' 'strict-dynamic' 'report-sample' " ++
        "'unsafe-eval' 'unsafe-inline' https: http:; report-uri https://example.org/report");
    if (browser.pending != null or browser.page == page or browser.history.entries.items.len != history_size or
        browser.history.step(false) != previous or !std.mem.eql(u8, browser.history.current().?, origin ++ "/second?q=next"))
        return error.ScriptReplacementHistoryWrong;

    const startup = browser.page orelse return error.NoStrictDynamicPage;
    if (!startup.script.active() or !waitForScript(startup) or startup.script.phase == .failed or startup.script.diagnostic != null or
        !startup.script.ready() or browser.firstResource() != null)
        return error.StrictDynamicStartupFailed;
    const result = startup.doc.find("result") orelse return error.NoStartupResult;
    for (0..1800) |_| {
        if (startup.script.phase == .failed or startup.script.diagnostic != null) return error.StrictDynamicTimerFailed;
        if (std.mem.eql(u8, startup.doc.get(result).replacement orelse "", "Startup complete")) break;
        platform_script_pump();
    } else return error.NoStartupCompletion;
}

fn checkControlledFetch(page: *const Page, comptime origin: []const u8) !void {
    if (page.script.fetches.items.len == 0) return error.NoBrokeredFetch;
    const first = page.script.fetches.items[0];
    if (first.request == null or !std.mem.eql(u8, first.url orelse "", origin ++ "/api/cats"))
        return error.BrokeredFetchNotStarted;
    fixture_http.redirect(first.request.?.id, 302, "/api/result");
    const redirected = page.script.fetches.items[0];
    if (redirected.request == null or !std.mem.eql(u8, redirected.url orelse "", origin ++ "/api/result"))
        return error.BrokeredFetchRedirectMissing;
    const body = "{\"name\":\"cats\"}";
    fixture_http.respond(redirected.request.?.id, 404, "application/json", body);

    for (0..1800) |_| {
        if (page.script.phase == .failed or page.script.diagnostic != null) return error.BrokeredFetchFailed;
        if (page.script.fetches.items.len > 0) {
            const fetch = page.script.fetches.items[0];
            if (fetch.request) |request| {
                if (!std.mem.eql(u8, fetch.url orelse "", origin ++ "/api/redirect"))
                    return error.BrokeredFetchFetchedForeignOrigin;
                fixture_http.redirect(request.id, 302, "https://example.org/forbidden");
                break;
            }
        }
        platform_script_pump();
    } else return error.BrokeredFetchRedirectNotStarted;
    const result = page.doc.find("fetch-result") orelse return error.NoFetchResultNode;
    const denied = page.doc.find("fetch-denied") orelse return error.NoFetchDeniedNode;
    const redirect = page.doc.find("fetch-redirect") orelse return error.NoFetchRedirectNode;
    for (0..1800) |_| {
        if (page.script.phase == .failed or page.script.diagnostic != null) return error.BrokeredFetchFailed;
        if (page.script.fetches.items.len == 0 and page.script.job == null) break;
        platform_script_pump();
    } else return error.BrokeredFetchDidNotSettle;
    if (!std.mem.eql(u8, page.doc.get(result).replacement orelse "", "cats") or
        !std.mem.eql(u8, page.doc.get(denied).replacement orelse "", "TypeError") or
        !std.mem.eql(u8, page.doc.get(redirect).replacement orelse "", "TypeError"))
        return error.BrokeredFetchPromiseWrong;
}

fn clickControlledButton(page: *const Page, name: []const u8) !void {
    const id = page.doc.find(name) orelse return error.NoFixtureButton;
    const rect = page.layout.fieldRect(id) orelse return error.NoFixtureButtonLayout;
    app.browser_click(rect.x + 1, rect.y + 1);
    if (page.script.job == null or !waitForScript(page) or page.script.phase == .failed or page.script.diagnostic != null)
        return error.FixtureClickFailed;
}

// Exercise exceptions and timeouts through ordinary page events. The worker
// receives exactly the same messages here as it does during navigation.
fn checkWorkerRecovery(comptime origin: []const u8) !void {
    const source =
        \\<button id="run" type="button">Run</button><p id="result"></p>
        \\<script nonce="fixtureNonce">
        \\  let clicks = 0;
        \\  document.getElementById("run").addEventListener("click", () => {
        \\    clicks++;
        \\    if (clicks === 2) throw Error("expected exception");
        \\    if (clicks === 3) while (true) {}
        \\    document.getElementById("result").textContent = String(clicks);
        \\  });
        \\</script>
    ;
    const csp = "default-src 'none'; script-src 'nonce-fixtureNonce'";
    app.browser_address(origin ++ "/worker.html");
    fixture_http.document(browser.pending.?.request.id, source, csp);
    const page = browser.page orelse return error.NoWorkerPage;
    if (!waitForScript(page) or !page.script.ready() or page.script.diagnostic != null) return error.WorkerStartFailed;
    const button = page.doc.find("run") orelse return error.NoFixtureButton;
    try clickControlledButton(page, "run");
    const result = page.doc.find("result") orelse return error.NoResult;
    const text = page.doc.get(result).replacement orelse return error.NoDomUpdate;
    if (!std.mem.eql(u8, text, "1")) return error.IncorrectDomUpdate;

    scripts.dispatch(browser, .click, button);
    if (!waitForScript(page) or !page.script.ready()) return error.ExceptionReplyFailed;
    if (std.mem.indexOf(u8, page.script.diagnostic orelse "", "expected exception") == null) return error.MissingException;
    const old_generation = browser.page_generation;
    scripts.dispatch(browser, .click, button);
    if (!waitForScript(page) or page.script.phase != .failed) return error.HungWorkerNotStopped;

    app.browser_reload();
    fixture_http.document(browser.pending.?.request.id, source, csp);
    const fresh = browser.page orelse return error.NoReloadedPage;
    const new_request = fresh.script.job orelse return error.NoRestartRequest;
    app.browser_script_reply(old_generation, new_request, null, 0, "Reply from the previous document.");
    if (fresh.script.job != new_request or fresh.script.phase == .failed) return error.StaleScriptReplyApplied;
    if (!waitForScript(fresh) or !fresh.script.handlesClick(button)) return error.WorkerDidNotRecover;
}
