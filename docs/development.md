# Working on Stardust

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

For a rendering bug, reduce the page to a small HTML example. Add a regression test in [layout.zig](../src/layout.zig) or a [fixture](../src/fixtures/) if it needs navigation or network responses.

## JavaScriptCore

Stardust runs JavaScriptCore in a separate sandboxed process. It handles the built-in demo, an opt-in local test site, and a limited startup step for explicit Google Images searches. Ordinary pages have scripting disabled.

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

### Image searches

Type `images cats` in the address bar. If Google requests verification, **Verify with Google** opens a temporary WebKit view on macOS. Stardust resumes rendering when the search returns. Windows only supports standard verification forms.

```sh
"$app" --probe-images 'images cats'
"$app" --inspect-images cats
"$app" --replay-images 'images cats' saved.html.txt
```

The probe counts rendered images. In inspection mode, use **Navigate → Save Image Results HTML** to capture a response for offline replay. Keep captures out of Git. They can contain private queries and links.
