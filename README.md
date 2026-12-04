# rexchrome

Native Chromium panes for [Rex](https://www.superlogical.com/rex) on macOS.

Each pane hosts a GPU-accelerated [CEF](https://github.com/chromiumembedded/cef) (Alloy) child `NSView` inside a borderless AppKit overlay window synced to Rex's pane layout. There is no Electron runtime and no terminal pixel-transport layer. Multiple panes share one Chromium browser runtime with standard sandboxing and site isolation left on.

## Why Chromium alongside `rexweb`

[acoyfellow/rexweb](https://github.com/acoyfellow/rexweb) already puts WebKit panes inside Rex and is hard to beat for size and simplicity. `rexchrome` exists for the three cases where WebKit gets in the way of local web development and agent workflows:

1. **Chrome DevTools Protocol (CDP).** With WebKit, automation is limited to whatever custom endpoints the wrapper exposes. Chromium speaks standard CDP, so Playwright (`connectOverCDP`), Puppeteer, and `chrome-devtools` MCP can attach directly to the same pane you are looking at — including console output, network traffic, DOM inspection, and traces. By default `rexchrome` uses CEF's in-process DevTools agent with no open TCP port; localhost TCP CDP (`127.0.0.1`) is opt-in.
2. **Background and multi-Space automation.** `rexweb` drives `click`, `type`, and `press` by sending macOS `NSEvent`s to an on-screen window, so those commands fail whenever you switch Rex tabs, move to another Space, or cover Rex with another app. `rexchrome` sends `Input.dispatchMouseEvent`, `Input.insertText`, `Input.dispatchKeyEvent`, and `Page.captureScreenshot` through CDP, so scripts and coding agents can keep interacting with a pane in the background without stealing focus.
3. **Blink/V8 parity and Chrome DevTools.** Local apps render with the same engine as Chrome and Playwright CI instead of diverging on WKWebView layout or API quirks, and `Opt-Cmd-I` opens regular Chrome DevTools rather than Safari Web Inspector.

### The tradeoff

Chromium is heavier than system WebKit. On an Apple M3 Pro (macOS 27.2, measured with `/usr/bin/footprint` across each full process tree on the same local web app):

| Setup | Processes | Physical footprint |
| --- | ---: | ---: |
| `rexweb` (WebKit, 1 pane) | 5 | 125.6 MB |
| `rexchrome` (CEF 158, 1 pane, settled) | 7 | 314.5 MB |
| `rexchrome` (CEF 158, 2 panes, shared runtime) | 8 | 348.0 MB (+33.5 MB) |

`RexWeb.app` is also ~500 KB on disk versus ~280 MB for the bundled CEF framework. `rexchrome` uses port `18803` and `~/.rexchrome`, so it coexists with `rexweb` (`18802`, `~/.rexweb`) without touching your existing setup.

## Requirements

- macOS 14+ on Apple Silicon (`arm64`)
- Xcode Command Line Tools (`swiftc`, `clang++`, `codesign`)
- `cmake` 3.21+, `make`, `jq`, `curl`, `tar`
- Working `rex` CLI (`rex version`)

## Build

```sh
# Download and SHA-1 verify the pinned CEF 158.0.7 arm64 minimal SDK (~134 MB)
make fetch-cef

# Build RexChrome.app (Swift host + Obj-C++ CEF bridge + 5 sandboxed helper bundles)
make build

# Optional: build the standalone AppKit + CEF window PoC (no Rex dependency)
make build-poc
```

## Use it

```sh
./bin/rexchrome doctor
id=$(./bin/rexchrome open http://localhost:3000/)
```

Drive a pane from a shell or agent (works on-screen and off-screen):

```sh
./bin/rexchrome snapshot -b "$id"
./bin/rexchrome click -b "$id" e3
./bin/rexchrome type -b "$id" --clear --submit e1 "hello"
./bin/rexchrome press -b "$id" escape
./bin/rexchrome eval -b "$id" "document.title"
./bin/rexchrome screenshot -b "$id" /tmp/pane.png
./bin/rexchrome close -b "$id"
```

### Opt-in localhost TCP CDP

To attach Playwright, Puppeteer, or `chrome-devtools` MCP to live panes, start `RexChrome` with a localhost debugging port (bound strictly to `127.0.0.1`):

```sh
REXCHROME_CDP_PORT=9229 ./bin/rexchrome open http://localhost:3000/
curl -s http://127.0.0.1:9229/json/list | jq .
```

Or add `"cdp_port": 9229` to `~/.rexchrome/config.json`.

### Shortcuts inside a pane

| Key | Action |
| --- | --- |
| `Cmd-L` | Focus address bar |
| `Cmd-R` / `Shift-Cmd-R` | Reload / hard reload |
| `Cmd-[` / `Cmd-]` | Back / forward |
| `Cmd-+` / `Cmd--` / `Cmd-0` | Zoom |
| `Opt-Cmd-I` | Open Chrome DevTools |
| `Cmd-W` | Close the Rex pane |
| `Shift-Cmd-B` | Open another Chromium pane beside this one |
| `Ctrl-Opt-Arrow` | Move focus to the adjacent Rex pane |
| `` Ctrl-Opt-` `` | Return focus to Rex |

## How it works

A shell script (`bin/rexchrome-pane`) holds a `com.superlogical.terminal.shell` block open in Rex and registers its block ID with `RexChrome.app` over `127.0.0.1:18803` (authenticated with a mode-600 token in `~/.rexchrome/token`, rejecting browser `Origin` and `Sec-Fetch-*` headers). `RexChrome.app` reads Rex layout events and window positions, sizes a borderless `NSWindow` over the pane body, keeps it ordered directly above its Rex window, and embeds a native CEF `NSView` below the toolbar.

## Docs and benchmarks

- [docs/baseline-audit.md](docs/baseline-audit.md) — upstream `rexweb` audit and WebKit baseline
- [docs/phase-1-2-poc-report.md](docs/phase-1-2-poc-report.md) — Phase 1–2 PoC verification, measurements, and architecture notes
- [Benchmarks/Scripts/measure_tree.py](Benchmarks/Scripts/measure_tree.py) — macOS `footprint` and CPU-time delta measurement script

## License

MIT. Rex pane geometry and synchronization logic are adapted from [acoyfellow/rexweb](https://github.com/acoyfellow/rexweb) (MIT).
