# Working on Stardust

## Run one test

From the repo root, use the [Zig version in the README](../README.md#build-from-source).

```sh
zig test src/tests.zig --test-filter "grid auto placement"
```

Open [the layout tests](../src/layout/layout_tests.zig) and find that phrase. The test lays out a short HTML string and checks where the children land. Change a span and run it again. This works without a window, network, or JavaScriptCore.

## Follow a page load

1. [main.zig](../src/main.zig) starts the native event loop. Pressing Enter in the address bar calls [`browser_address`](../src/browser/api.zig).
2. [Browser.beginNavigation](../src/browser/browser.zig) starts the request. `receive` matches the reply to its request ID, then `acceptDocument` checks the response and decodes the body.
3. `commit` builds a [Page](../src/browser/page.zig). The [HTML parser](../src/html/parser.zig) turns tokens into a [Document](../src/html/document.zig). The [loader](../src/browser/loader.zig) schedules stylesheets and images.
4. `Page.reflow` calls [Layout.make](../src/layout/layout.zig) to place text, boxes, and hit targets. [Paint](../src/layout/paint.zig) draws the visible part of the page through the native graphics backend.

`Browser` keeps history, cookies, and cache across navigations. A `Page` owns its document until the next page replaces it. Each successful reflow replaces the layout arena, so keep node IDs instead of pointers into the old layout. Native response bytes are borrowed only for the callback.

## Where to make a change

| Working on | Start here |
| --- | --- |
| Clicks, focus, form submission | [browser/input.zig](../src/browser/input.zig) handles input. [html/forms.zig](../src/html/forms.zig) builds form data. |
| HTML | [html/tokens.zig](../src/html/tokens.zig) reads markup. [html/parser.zig](../src/html/parser.zig) builds the tree. |
| CSS | [css/style.zig](../src/css/style.zig) defines values. [declarations.zig](../src/css/declarations.zig) parses properties. [sheet.zig](../src/css/sheet.zig) matches rules. [cascade.zig](../src/css/cascade.zig) picks winners. |
| Layout | [layout.zig](../src/layout/layout.zig) walks the document. [box.zig](../src/layout/box.zig) sets margins, padding, and borders. [flow.zig](../src/layout/flow.zig) moves and clips content and click targets together. |
| Text and sizing | [sizing.zig](../src/layout/sizing.zig) measures content before placement. [text.zig](../src/layout/text.zig) fits text and button labels. |
| Rows and columns | [rows.zig](../src/layout/rows.zig) places flex and grid items. [table.zig](../src/layout/table.zig) measures columns and aligns table cells. |
| Images and controls | [replaced.zig](../src/layout/replaced.zig) positions images, SVGs, and form controls. [paint.zig](../src/layout/paint.zig) draws the result and positions the native editor. |
| Missing images | [images/source.zig](../src/images/source.zig) picks a source. [browser/resource.zig](../src/browser/resource.zig) checks permissions and handles the response. |
| URLs, cookies, caching | [net/navigation.zig](../src/net/navigation.zig), [net/cookies.zig](../src/net/cookies.zig), [browser/cache.zig](../src/browser/cache.zig) |
| Window, drawing, HTTPS | [macOS](../src/platform/macos/) and [Windows](../src/platform/windows/) each have an app, graphics, and transport implementation. [platform.h](../src/platform/platform.h) defines the shared interface. |
| Scripts | [script/session.zig](../src/script/session.zig) orders events. [browser/scripts.zig](../src/browser/scripts.zig) talks to the [worker](../src/script/worker.zig) through [script/wire.zig](../src/script/wire.zig). |

## Check a change

```sh
zig fmt --check build.zig build src
zig build test
zig build check
zig build smoke-browser
```

Keep focused tests beside the code or in the [document](../src/html/document_tests.zig) and [layout](../src/layout/layout_tests.zig) suites. Register new test roots in [tests.zig](../src/tests.zig). `check` compiles the app and worker. `smoke-browser` exercises navigation, forms, and rendering with [local fixtures](../src/smoke/fixtures/) and simulated responses.

On Windows, run `./tools/test-windows-startup.ps1` in PowerShell to check that the window opens, responds, and closes cleanly.

## JavaScriptCore

Public pages load with scripting disabled. Only an explicitly configured loopback HTTPS origin can start the sandboxed [JavaScriptCore worker](../src/script/worker.zig). The smoke tests simulate responses from that origin.

On macOS, run `zig build smoke-jsc` from a logged-in desktop session so the app can launch its XPC service.

### Windows runtime

The default Windows build omits the runtime. To build it, open PowerShell 7 in an x64 Visual Studio developer environment. You'll need the Windows SDK, Clang, CMake, Ninja, Perl, Python, Ruby, and vcpkg.

Replace the placeholder with a full [WebKit commit SHA](https://github.com/WebKit/WebKit/commits/main/).

```powershell
$revision = '<40-character commit SHA>'
./tools/build-windows-jsc.ps1 -Revision $revision
$runtime = Resolve-Path ".zig-cache/windows-jsc/$revision/runtime"
zig build test smoke-jsc smoke-browser "-Djsc-dir=$runtime"
```

Keep the DLLs beside `script-worker/StardustScript.exe`. The [Windows workflow](../.github/workflows/windows.yml) runs the same checks on GitHub Actions. The Windows preview was tested without these DLLs.

### Local script fixture

Use a certificate trusted by your OS for `127.0.0.1`. Start the server in one terminal.

```sh
python3 tools/serve-script-fixture.py --cert localhost.pem --key localhost-key.pem
```

In another terminal, launch the browser with scripting enabled for that origin. On Windows, substitute the path to `Stardust.exe` from a build with JavaScriptCore.

```sh
zig-out/Stardust.app/Contents/MacOS/Stardust --script-origin https://127.0.0.1:8443
```

Visit `https://127.0.0.1:8443/`. **Show image** should insert a PNG. **Load JSON** should display a message from the server.

## Debugging on macOS

```sh
app=zig-out/Stardust.app/Contents/MacOS/Stardust
"$app" --probe-https https://example.com/
"$app" --benchmark https://news.ycombinator.com/
```

The benchmark loads the URL twice with disk caching disabled. Compare the first paint times to see how much the warm memory cache and reused connections help.

To clear the disk cache, quit Stardust and remove `~/Library/Caches/Stardust/http-v1` on macOS or `%LOCALAPPDATA%\Stardust\http-v1` on Windows.

### Image diagnostics

Use an HTTPS URL to count rendered images. Offline replay uses the URL as the document base and skips network requests.

```sh
"$app" --probe-images https://example.com/
"$app" --replay-images https://archive.example/gallery src/smoke/fixtures/image-results.html
```
