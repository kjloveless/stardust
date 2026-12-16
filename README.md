# Stardust

An experimental web browser written in Zig for macOS and Windows.

<p align="center">
  <img src="docs/images/stardust.png" width="640" alt="Stardust’s start page with quick links and the JavaScriptCore demo">
  <br>
  <em>Turns out “show me pictures of cats” is a pretty good browser test.</em>
</p>

Stardust parses HTML, applies CSS, and lays out each page itself. The window and controls use AppKit on macOS and Win32 on Windows.

Try `news.ycombinator.com` in the address bar. Articles, links, and simple forms generally work. Public pages load without JavaScript, so some web apps and verification widgets won’t work.

## Download

- [macOS 14+ · Apple Silicon](https://github.com/kjloveless/stardust/releases/tag/v0.1.0) — The app isn't notarized. macOS may block it.
- [Windows 11 · x64](https://github.com/kjloveless/stardust/releases/tag/v0.1.1) — Extract the whole ZIP and run `Stardust.exe`. This build ships without JavaScriptCore.

## Build from source

Use Zig `0.18.0-dev.954+60635c2bd`. On macOS, install the Xcode Command Line Tools first.

```sh
zig build -Doptimize=ReleaseSafe
```

Open `zig-out/Stardust.app` or run `zig-out/Stardust-windows-x64/Stardust.exe`.

[Development notes](docs/development.md) cover tests, JavaScriptCore, and debugging.
