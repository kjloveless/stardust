# Stardust

Stardust is a native browser for reading simple HTTPS pages. Zig owns the HTML parser, DOM, CSS cascade, layout, page interaction, and navigation. AppKit on macOS and Win32 on Windows provide the window and controls. A separate sandboxed JavaScriptCore worker runs the bundled demo, an optional loopback fixture and the startup step for an explicit Google Images search. Ordinary public browsing keeps scripts disabled.

## macOS

On an Apple Silicon Mac with the Apple command-line tools and Zig `0.18.0-dev.954+60635c2bd`:

```sh
zig build -Doptimize=ReleaseSafe
open zig-out/Stardust.app
zig build test smoke-jsc smoke-browser
```

Enter an HTTPS address or bare domain. Use **⌘L** to select the address, **⌘R** to reload, and **⌘[** or **⌘]** to go back or forward. The start page has quick links and a sandboxed JavaScriptCore demo. **Navigate → JavaScriptCore Demo** reopens it. Hover over a link to preview its destination without loading it.

For a manual HTTPS transport and rendering check outside the window:

```sh
zig-out/Stardust.app/Contents/MacOS/Stardust --probe-https https://example.com/
```

Type `images cats` in the address field, submit a Google Images search form, or click **Images** on a Google search page. All three actions use the same search flow. Back, Forward and Reload also recognize previous image results. Stardust renders the site's HTML, including the original images, captions, links, search form and pagination when present. The same document parser, CSS cascade, layout and navigation code handle ordinary sites and both image search providers.

If Google sends its JavaScript startup page, Stardust allows one startup attempt for that query on `www.google.com`. When the response supplies a Content Security Policy, the worker requires a matching nonce, `strict-dynamic` and `unsafe-eval`. When the response has no policy header, Stardust limits execution to inline classic scripts with a well-formed nonce attribute. The browser allows follow-up navigation for the same search and keeps cookies in memory for that attempt. Pasting a URL or following a link from another site keeps scripting disabled. If a startup notice appears, choose **Search Google Images in Stardust** to retry the same query.

If Google requests verification during an `images` search on macOS, click **Verify with Google** in the bottom right. Complete Google's challenge in the same window. **Cancel verification** closes the check and returns to the page. Windows supports standard verification forms only.

The macOS button opens a temporary WebKit view with its own nonpersistent cookie store, seeded from the active Google search. WebKit handles Google's verification page and embedded frames. Stardust accepts a return to the original Google Images query, reads the returned HTML through a private temporary file and renders it with Zig. On a successful return Stardust imports matching Google cookies and the response's content type and script policy. If the verified response needs another startup, the same single-attempt rule applies. Closing the view removes the temporary file and discards the WebKit store. Some search errors include a **Search Wikimedia Commons in Stardust** link for a separate search on Commons.

The Zig search session accepts Google's HTTP cookies with `Domain` and GMT `Expires` attributes. It sends these cookies only to the matching image search and verification paths on `https://www.google.com`. After in-app verification, search cookies stay in memory for reloads and subsequent explicit image searches. Ordinary navigation or closing the app clears them. Thumbnail hosts receive no search cookies.

On macOS, `zig-out/Stardust.app/Contents/MacOS/Stardust --probe-images 'images cats'` runs the address-field search and reports the number of rendered images.

For interactive testing, launch the macOS executable with `--inspect-images cats`. It reports HTTP status, encoding and rendered thumbnail counts. **Navigate → Save Image Results HTML…** saves the response body locally. The optional `--capture-images cats` mode writes the first results body to a private temporary folder, prints the path and removes the folder when the window closes. Treat these files as private because search details and links can appear in the HTML.

Replay the captured HTML with `Stardust --replay-images 'images cats' saved.html.txt`. Offline replay renders embedded images and reports how many resource requests it skipped. The fixture in `src/fixtures/image-results.html` checks that the browser honors `src` and `srcset` and leaves custom `data-*` attributes to page scripts.

For offline startup debugging on macOS, use `Stardust --replay-scripts '/search?q=cats&udm=2' saved.html "<Content-Security-Policy value>"` with the saved response and its own HTTP policy. Replay uses a loopback fixture origin and stops at the first outbound request. A request path in the output identifies the next navigation or resource the document tried to load.

## Windows 11 x64

Use the same Zig snapshot. The Zig executable can be built without the JavaScriptCore DLL to check the Windows target:

```powershell
zig build check -Dtarget=x86_64-windows-gnu
```

To build JavaScriptCore, use PowerShell 7 in an x64 Visual Studio developer environment with the Windows SDK, Clang, CMake, Ninja, Perl, Python, Ruby, and vcpkg. Pass an exact upstream WebKit commit SHA. The script builds the `JSCOnly` target, stages its DLLs, and records the source commit and the dependency baselines from that checkout. [WebKit Windows toolchain documentation](https://docs.webkit.org/Ports/WindowsPort.html)

```powershell
$revision = '<full WebKit commit SHA>'
./tools/build-windows-jsc.ps1 -Revision $revision
$runtime = Resolve-Path ".zig-cache/windows-jsc/$revision/runtime"
zig build test smoke-jsc smoke-browser "-Djsc-dir=$runtime"
Start-Process ./zig-out/Stardust-windows-x64/Stardust.exe
```

Keep the installed runtime DLLs beside `script-worker/StardustScript.exe` within the portable package. Stardust grants its AppContainer read and execute access to that worker directory when it starts. **Ctrl+L** selects the address, **Ctrl+R** reloads, and **Alt+Left** and **Alt+Right** navigate history. The Windows JavaScriptCore workflow accepts a source revision and produces a package after the runtime and browser fixture checks pass on its Windows runner. A Windows-native JavaScriptCore revision and a clean Windows 11 install still need to be verified.

## Controlled HTTPS JavaScript fixture

Serve the bundled fixture with a certificate and key for `127.0.0.1` that your OS trusts.

```sh
python3 tools/serve-script-fixture.py --cert localhost.pem --key localhost-key.pem
```

Launch Stardust with that origin enabled for the current process.

```sh
zig-out/Stardust.app/Contents/MacOS/Stardust --script-origin https://127.0.0.1:8443
```

On Windows, run `zig-out/Stardust-windows-x64/Stardust.exe --script-origin https://127.0.0.1:8443` with the JavaScriptCore runtime installed. Open `https://127.0.0.1:8443/` and click **Show image**. The page's external `app.js` registers the click handler. The worker sends an image insertion to the browser, which fetches and renders the PNG. Click **Load JSON** to see a message fetched from the fixture server.

The experiment accepts one loopback HTTPS origin and uses normal certificate validation. It runs UTF-8 classic scripts in document order after parsing. External scripts require a same-origin URL and policy permission. Inline scripts require a matching nonce in a supported HTTP Content Security Policy. Script tasks and worker replies retain a 64 KiB message limit. The initial document transfer supports the browser’s 2 MiB HTML limit. The supported CSP subset also accepts nonce-authorized inline startup scripts under `strict-dynamic`. Dynamic script insertion and policy reporting are outside this subset. The host brokers script, stylesheet, and image requests and checks each redirect. The fixture sends a Content Security Policy using `'self'` and `'none'`. Unsupported policies and meta CSP disable scripting on the selected origin. This CSP subset gates script elements and does not enforce runtime restrictions on JavaScript string evaluation.

The worker exposes a subset of browser APIs.

- `querySelector`, `querySelectorAll`, `matches`, and `closest` share Zig's CSS matcher. It handles groups, type, class, ID, attribute tests, child, sibling and descendant selectors. Unsupported selectors raise a syntax error. Collections such as `document.scripts` are snapshots.
- `document.currentScript` identifies the running classic script. After regular scripts, the document becomes `interactive` and runs permitted external `defer` scripts in order. Then `DOMContentLoaded` fires. After stylesheet and image requests finish, the document becomes `complete` and the window receives `load`.
- `EventTarget`, `Event`, and `CustomEvent` support capture, bubbling, cancellation and one-shot listeners. Native clicks enter the worker on elements with registered click listeners.
- The worker supports `setTimeout`, `setInterval`, their cancellation functions, `queueMicrotask`, `performance.now()`, `navigator.cookieEnabled`, `btoa`, `atob`, `URLSearchParams`, and UTF-8 `TextEncoder` and `TextDecoder`.

The `location` object reflects the committed URL on each script task. `location.assign`, `location.replace`, and assignment to `location.href` or `window.location` request same-origin HTTPS navigation. Fragment changes update the current URL without reloading the document. The browser checks the initial destination and every redirect. Inline styles, async scripts and modules are outside this experiment.

Stardust keeps session cookies in memory for the selected origin. It matches cookie paths and drops cookie access from a navigation chain after a redirect leaves that origin. Controlled scripts can read and write session cookies with `document.cookie`. Writes to matching HttpOnly cookies are rejected, and HttpOnly values stay in the browser process. Positive `Max-Age` sets an expiry for a cookie in memory, and `Max-Age=0` deletes it. The browser and worker use the original write time when applying expiry. Cookies are cleared on exit. The `Expires` attribute, domain cookies, and ambiguous combined fields are outside this slice.

Controlled scripts can use `fetch` for same-origin HTTPS GET requests. The browser applies `connect-src` and checks every redirect before sending the request. The worker exposes HTTP status, the final URL, and a UTF-8 response body through `text()` or `json()`. The body limit is 24 KiB.

## Document navigation and web compatibility

Click the page's own links or submit its forms to change pages. If a site also declares [HTML sequential links](https://html.spec.whatwg.org/multipage/links.html#sequential-link-types) on `a`, `area` or `link`, Stardust offers native navigation to those destinations. It recognizes `rel="next"`, `rel="prev"` and the historical `previous` keyword. The site supplies the URL, including any opaque cursor. Stardust never derives a new URL from an image count.

| Action | macOS | Windows |
| --- | --- | --- |
| Follow a declared previous or next page | Navigate → Previous Page or Next Page, ⌘⌥[ or ⌘⌥] | Alt+Shift+Left or Right |
| Go back or forward in browser history | ⌘[ or ⌘] | Alt+Left or Right |

For static HTTPS documents, the first [`base` element with an `href`](https://html.spec.whatwg.org/multipage/urls-and-fetching.html#document-base-urls) controls relative links, image and stylesheet URLs, and explicit form actions. Missing or empty form actions use the document URL. The browser falls back to the response URL for unsupported bases, unsupported `base-uri` policies and documents with a meta CSP. Script-enabled documents keep their existing URL handling. The layout engine supports [`display: inline-table`](https://www.w3.org/TR/css-display-3/#valdef-display-inline-table) on HTML tables. It treats a [declared table height](https://www.w3.org/TR/CSS22/tables.html#height-layout) as a minimum so a wrapped caption can expand its row.

The [table layout](https://www.w3.org/TR/CSS22/tables.html#auto-table-layout) uses measured text, control sizes, declared widths and `colspan` to size columns. Cells can align their contents to the top, middle or bottom of the row. Author styles override [HTML presentation hints](https://html.spec.whatwg.org/multipage/rendering.html#tables-2) such as `width`, `bgcolor`, `align` and `valign`. Explicit `cellpadding` and `cellspacing` also affect the grid. Row spans and full baseline alignment remain unsupported. The CSS parser recognizes point units and screen media queries that combine width conditions with `and`.

The shared layout engine measures nested flex rows, applies minimum and maximum widths, and wraps button labels when their style permits it. CSS [overflow clipping](https://www.w3.org/TR/css-overflow-3/#overflow-properties) with `hidden` or `clip` applies to descendants, hit testing, and form focus. Content that extends beyond the page, such as a long preformatted line, can scroll horizontally in the native window. Independent scrollbars inside individual CSS boxes remain unsupported.

Keep site-specific shortcuts and permissions separate from the renderer. For compatibility fixes, reproduce the behavior in an ordinary HTML fixture and exercise the shared engine. In `smoke-browser`, `src/fixtures/paged-images.html` runs on an unrelated test origin and through a simulated verified image search. Both must render 20 linked images at desktop and narrow widths, follow a supplied cursor, navigate history and submit the page's form.

Public pages that need scripts to populate their images or generate more results can still be incomplete. On script-disabled public pages, Stardust also loads stylesheets and images from other HTTPS hosts on the same registrable domain. These requests use the standard HTTPS port, omit cookies in both directions and recheck each redirect. A relevant HTTP Content Security Policy directive or a meta policy disables this extension. This conservative check covers ASCII DNS names recognized by the embedded [Public Suffix List](https://publicsuffix.org/list/), including its private rules. Refresh the list with `python3 tools/update-public-suffixes.py`. The two search providers retain their narrow image-host exceptions. The explicit search startup, cookie permissions and verification flow remain provider-specific.

## Loading and performance

On anonymous static pages, Stardust starts up to eight subresource requests together. Screen stylesheets get priority and keep their document order in the cascade. The first layout waits for matching stylesheets to finish or fail. The browser can start images while those requests finish, reserves space when an image declares its dimensions and batches updates as images arrive. Scripted and credential-bearing requests remain sequential.

The cache handles anonymous static CSS and images. Each key includes the page origin, resource type and URL. Duplicate requests in flight share a response. The in-memory cache holds up to 512 entries and 64 MiB, including parsed stylesheets. Active pages retain the resources they use. On disk, 256 replaceable slots each hold up to 1 MiB of response data plus metadata. Only explicitly public responses qualify for disk storage. To clear the cache, quit Stardust and remove the `Stardust/http-v1` folder from `~/Library/Caches` on macOS or `%LOCALAPPDATA%` on Windows.

Stardust implements a subset of [HTTP caching](https://www.rfc-editor.org/rfc/rfc9111.html). It checks explicit freshness using `max-age`, `Expires`, `Date` and `Age`. Reload and stale entries use conditional requests when an ETag or Last-Modified value is available. Responses marked `private` or `no-store` bypass storage. A response with `Set-Cookie` needs explicit `public` permission, and the cache never stores the cookie. Varying on anything beyond Accept-Encoding bypasses storage. Documents and scripts always use the existing navigation and script paths.

### Measure a page on macOS

```sh
zig build -Doptimize=ReleaseSafe
zig-out/Stardust.app/Contents/MacOS/Stardust --benchmark https://openai.com/index/meet-skydive/
```

This command loads the URL twice in one process with the disk cache disabled. It starts with an empty memory cache and keeps the connection pool for the second load. Both visits fetch the HTML. For a build comparison, rerun the same command after building with `-Doptimize=Debug` or `-Doptimize=ReleaseFast`.

The two timing lines report elapsed milliseconds from navigation start to document parsing, styled layout and the first offscreen paint at 960 × 720. The elapsed total includes remaining resource downloads. Layout time accumulates over all layout passes. Request counters include the main document and redirects. Peak concurrency counts subresources. Received bytes count delivered response bodies after transport decoding. Live timings depend on network conditions and response headers.

## Page appearance

The renderer supports constrained blocks with `width`, `max-width`, `box-sizing` and automatic horizontal margins. It paints the HTML or body background across the viewport and uses page-specified table row colors. Text alignment applies to wrapped lines, links and inline controls. Native text measurement and painting share the same font selection for generic sans-serif, serif and monospace families, bold and italic. The renderer handles numeric and length-based line heights, preformatted text, single-value corner radii and [CSS colors](https://www.w3.org/TR/css-color-4/) including named colors, hex, RGB, HSL, OKLab and OKLCH. Paint uses sRGB with channel clipping.

Supported properties can use [custom properties](https://www.w3.org/TR/css-variables-1/) with inherited values and nested `var()` fallbacks. A shorthand such as `padding: var(--space)` participates in the cascade for each side. Single length properties and line heights support nested `calc()`, `min()`, `max()` and `clamp()` expressions with numbers, `px`, `rem` and `vw`. Simple products and quotients also work with percentages and `em` units. Variable expansion is bounded to protect the renderer from recursive and excessively large values.

[Logical margins and padding](https://www.w3.org/TR/css-logical-1/) follow the current horizontal, left-to-right writing mode. Flex rows support `align-items` and `align-self` for start, center and end alignment, including wrapped rows. Flex columns support horizontal alignment. Rows distribute free space to automatic horizontal margins before applying `justify-content`, including `space-around` and `space-evenly`. Link styles can use `:link` and `:any-link`. All links are treated as unvisited.

The [grid layout](https://www.w3.org/TR/css-grid-1/) subset handles equal `1fr` columns, `repeat()` with `minmax(0, 1fr)`, gaps, column spans and positive row starts. Items can share a row explicitly. Unequal tracks, row spans and dense placement remain unsupported. Unnamed [container queries](https://www.w3.org/TR/css-contain-3/#container-queries) can test the nearest size container’s content width. Block boxes support rectangular `clip-path: inset()` with nonnegative lengths and percentages.

These are subsets of [CSS sizing](https://www.w3.org/TR/css-sizing-3/), [CSS text](https://www.w3.org/TR/css-text-3/) and [CSS backgrounds and borders](https://www.w3.org/TR/css-backgrounds-3/). The renderer still fits oversized blocks to the viewport, uses left-to-right alignment and substitutes installed fonts. Downloadable fonts remain unsupported.

## Supported pages and checks

The browser decodes UTF-8, UTF-16, Windows-1252 and ISO-8859-1 HTML before parsing. It handles a byte-order mark, HTTP charset and early meta declarations. The renderer supports common text and list elements, links, basic CSS, PNG, JPEG and WebP images, and stylesheets up to 1 MiB each. Static pages have a separate allowance of 256 linked stylesheet requests and 16 MiB of external CSS in total. The CSS subset includes flex ordering, sibling combinators, selector lists in `:not()`, `:is()` and `:where()`, escaped punctuation in selectors, top-level cascade layers, and nested rules with a single parent selector. WebP decoding depends on the installed system codecs. It supports one tab and in-memory back and forward navigation. Downloads and persistent history are outside this milestone.

Stardust draws [HTML buttons](https://html.spec.whatwg.org/multipage/form-elements.html#the-button-element) from their content. Inline SVGs and icon-only buttons can display filled [SVG paths](https://www.w3.org/TR/SVG2/paths.html) with a viewBox. This subset handles direct path children and the default centered aspect ratio. Standalone SVG images in `img` can also use this path subset. Static pages can display a single literal `.svg` background URL on blocks with a definite height, with a single length or percentage for `background-size`. Relative URLs resolve against the stylesheet's final URL. This subset does not support tiling, strokes, transforms, nested resources or scripting inside SVG images. The layout engine supports top-anchored [absolute positioning](https://www.w3.org/TR/css-position-3/#abspos-layout) with a left or right offset relative to the nearest positioned block.

Forms support native text and password editing, text areas, checkboxes, radio buttons, single-choice selects, hidden fields, and submit and reset buttons. Use **Tab** to move between controls or **Return** from a single-line field to submit. Stardust sends HTTPS GET and URL-encoded POST submissions. File uploads and multipart forms are outside this milestone.

`zig build test` runs the platform-independent engine tests. `smoke-jsc` checks the sandboxed bundled script, DOM updates, exception handling, and recovery after a deliberately hung worker. It also feeds the controlled page, external script and PNG to the browser through deterministic HTTPS responses. With the real worker it verifies nonce matching, script order including deferred scripts, load events, selector queries, event propagation, URL and encoding APIs, location, timer ordering and interval cancellation, script cookie writes and HttpOnly isolation, same-origin script navigation, fetch response handling and redirect policy, the rendered image, and a separate nonce-authorized `strict-dynamic` startup with timing, base64, and a short-lived cookie. On macOS, run this check from a user session that can launch the app’s embedded XPC service. `smoke-browser` feeds deterministic HTTP responses into the browser and checks stale responses, redirect limits, failed and oversized loads, navigation, resizing, CSS, form submissions and redirects, session cookie scoping, and the public-page scripting policy.
