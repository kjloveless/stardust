# Working on Stardust

## Where to start

- [browser/api.zig](../src/browser/api.zig) receives native callbacks. [browser.zig](../src/browser.zig) owns navigation, matches replies to active requests, and installs the next page.
- [loader.zig](../src/browser/loader.zig) schedules resources and handles cache validation. [scripts.zig](../src/browser/scripts.zig) coordinates the script worker, timers, and fetches. [input.zig](../src/browser/input.zig) handles links, focus, and forms.
- [page.zig](../src/page.zig) owns a loaded document. Follow it through [HTML](../src/document.zig), [CSS](../src/css.zig), [layout](../src/layout.zig), and [painting](../src/paint.zig).
- [css_sheet.zig](../src/css_sheet.zig) parses and indexes stylesheet rules. [layout_sizing.zig](../src/layout_sizing.zig) measures content before placement. [layout_text.zig](../src/layout_text.zig) handles fonts and text fitting.
- [macos.m](../src/macos.m) and [windows.zig](../src/windows.zig) handle native controls and input. Each platform has separate graphics, network, and script host files.

## Tests

```sh
zig build test
zig build smoke-browser
```

The first command runs the Zig engine tests. The second loads local fixtures with simulated HTTP responses. It checks layout, navigation, and forms without opening a window.

On Windows, run this in PowerShell to check that the actual browser window opens, responds, and closes cleanly.

```powershell
./tools/test-windows-startup.ps1
```

For a rendering bug, reduce the page to a small HTML example. Add a regression test in [layout_tests.zig](../src/layout_tests.zig) or a [fixture](../src/fixtures/) if it needs navigation or network responses.

## JavaScriptCore

Stardust runs JavaScriptCore in a separate sandboxed process for the built-in demo and an opt-in loopback HTTPS origin. Public pages load with scripting disabled.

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
"$app" --replay-images https://archive.example/gallery src/fixtures/image-results.html
```
