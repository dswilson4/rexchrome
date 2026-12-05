# rexchrome

Native Chromium and WebKit panes for [Rex](https://www.superlogical.com/rex) on macOS.

Each pane sits inside a borderless AppKit overlay window synced to Rex's pane layout. Chromium panes host a GPU-accelerated [CEF](https://github.com/chromiumembedded/cef) (Alloy) child `NSView` with standard sandboxing and site isolation left on — no Electron runtime and no terminal pixel-transport layer. WebKit panes use system `WKWebView` and never load CEF until you open a Chromium pane.

## Why Chromium alongside WebKit

[acoyfellow/rexweb](https://github.com/acoyfellow/rexweb) puts WebKit panes inside Rex and is hard to beat for size and simplicity. `rexchrome` adds native Chromium (with WebKit still available per pane via `--engine webkit`) for three cases where WebKit gets in the way of local web development and agent workflows:

1. **Chrome DevTools Protocol (CDP).** With WebKit, automation is limited to whatever custom endpoints the wrapper exposes. Chromium speaks standard CDP (`1.3`), so Playwright (`connectOverCDP`), Puppeteer, and `chrome-devtools` MCP can attach directly to the live pane you are looking at — including console output, network traffic, DOM inspection, and traces. By default `rexchrome` uses CEF's in-process DevTools agent with no open TCP port; localhost TCP CDP (`127.0.0.1`) is opt-in.
2. **Background and multi-Space automation.** WebKit automation synthesizes macOS `NSEvent`s into an on-screen window, so `click`, `type`, and `press` fail whenever you switch Rex tabs, move to another Space, or cover Rex with another app. Chromium panes send `Input.dispatchMouseEvent`, `Input.insertText`, `Input.dispatchKeyEvent`, and `Page.captureScreenshot` over CDP, so scripts and coding agents keep working in the background without stealing focus.
3. **Blink/V8 parity and Chrome DevTools.** Local apps render with the same engine as Chrome and Playwright CI instead of diverging on WKWebView layout or API quirks, and `Opt-Cmd-I` opens regular Chrome DevTools rather than Safari Web Inspector.

### Measured tradeoffs

Measured on an Apple M3 Pro (macOS 27.2) using `/usr/bin/footprint` across each full process tree (see [docs/benchmarks.md](docs/benchmarks.md) for the full 1/5/10/20-pane static, mixed-workload, and Chrome comparison):

| Setup | Processes | Physical footprint | Steady CPU |
| --- | ---: | ---: | ---: |
| `rexweb` (WebKit, 1 visible pane) | 5 | 131.6 MB | 6.5% (host 5.3%) |
| `rexchrome --engine webkit` (1 / 10 static panes, CEF unloaded) | 5 / 14 | 76.1 MB / 241.2 MB | 3.2% / 3.8% |
| `rexchrome --engine chromium` (1 visible pane, steady idle) | 7 | 230.0 MB | **2.7%** (host 1.6%, helpers 0.2%) |
| `rexchrome --engine chromium` (10 mixed active panes, `keep-alive` → `--policy throttle`) | 17 | 889.1 MB → **618.5 MB** | 30.8% → **4.6%** |
| Google Chrome (`--headless=new`, 10 mixed active tabs) | 19 | 560.3 MB | 5.9% |

`RexWeb.app` is ~500 KB on disk versus ~280 MB for the bundled CEF framework. When you only open `--engine webkit` panes in `rexchrome`, `Chromium Embedded Framework.framework` is not `dlopen`'d and zero Chromium helper processes launch. `rexchrome` listens on port `18803` (`~/.rexchrome`) so it coexists cleanly with `rexweb` (`18802`, `~/.rexweb`).

## Requirements

- macOS 14+ on Apple Silicon (`arm64`)
- Xcode Command Line Tools (`swiftc`, `clang++`, `codesign`)
- `cmake` 3.21+, `make`, `jq`, `curl`, `tar`
- Working `rex` CLI (`rex version`)

## Build, test, install

```sh
# One-command idempotent build, unit tests, and install into ~/Applications & ~/.local/bin
./install.sh
```

Or run steps individually:

```sh
make fetch-cef   # Download and SHA-1 verify the pinned CEF 158.0.7 arm64 minimal SDK (~134 MB)
make test        # Run deterministic Rex layout geometry unit tests (30 checks)
make build       # Build RexChrome.app (Swift host + Obj-C++ CEF bridge + 5 sandboxed helper bundles)
make install     # Install ~/Applications/RexChrome.app, ~/.local/bin/rexchrome, ~/.config/rex/rexchrome/init.lua
```

To run the full isolated end-to-end integration test suite (does not disturb an active `RexChrome.app` session):

```sh
./Tests/Integration/run_e2e.sh
```

Release & maintenance helpers:
- `./scripts/update-cef.sh` (`--apply` to bump the pinned CEF version & SHA-1 from Spotify's CEF CDN)
- `./scripts/package-release.sh` (builds `dist/rexchrome-<version>-macos-arm64.tar.gz` + `.sha256`; supports optional `CODESIGN_IDENTITY` and `NOTARY_PROFILE` env vars for Developer ID signing & notarization)

An optional Rex Lua plugin is provided at [lua/init.lua](lua/init.lua) (`ctrl+shift+cmd+b` by default so it does not collide with `rexweb`'s `shift+cmd+b`); `make install` does not edit `~/.config/rex/init.lua`.

## Use it

```sh
./bin/rexchrome doctor

# Open a Chromium pane (default), WebKit pane, isolated profile, or throttled background pane
id=$(rexchrome open http://localhost:3000/)
wk=$(rexchrome open --engine webkit --split=below http://localhost:3000/)
p2=$(rexchrome open --profile tenant-b http://localhost:3000/)
bg=$(rexchrome open --tab --focus=false --policy throttle http://localhost:3000/)
```

Drive a pane from a shell or agent (Chromium panes support all commands on-screen and off-screen):

```sh
rexchrome snapshot -b "$id"
rexchrome click -b "$id" e3
rexchrome type -b "$id" --clear --submit e1 "hello"
rexchrome press -b "$id" escape
rexchrome eval -b "$id" "document.title"
rexchrome screenshot -b "$id" --full-page /tmp/pane.png
rexchrome pdf -b "$id" /tmp/pane.pdf
rexchrome wait -b "$id" --network-idle 500
rexchrome find -b "$id" "needle"
rexchrome mute -b "$id"
rexchrome console -b "$id" --errors
rexchrome network -b "$id" --errors
rexchrome devtools -b "$id"            # or --close
rexchrome policy -b "$id" throttle     # keep-alive | throttle | suspend
rexchrome suspend -b "$id"             # unload to about:blank, preserving URL
rexchrome resume -b "$id"              # reload saved URL
rexchrome cdp -b "$id"
rexchrome skill
rexchrome close -b "$id"
```

### Attaching Playwright or `chrome-devtools` MCP

Start `RexChrome` with a localhost debugging port (bound strictly to `127.0.0.1`) via `REXCHROME_CDP_PORT=9229` or `"cdp_port": 9229` in `~/.rexchrome/config.json`:

```sh
REXCHROME_CDP_PORT=9229 ./bin/rexchrome open http://localhost:3000/
./bin/rexchrome cdp -b "$id"   # returns deterministic target_id and ws_url
```

```js
const { chromium } = require('playwright-core');
const browser = await chromium.connectOverCDP('http://127.0.0.1:9229');
const page = browser.contexts()[0].pages()[0];
await page.getByRole('button', { name: 'Refresh' }).click();
await browser.close(); // detaches without closing the Rex pane
```

### Shortcuts inside a pane

| Key | Action |
| --- | --- |
| `Cmd-L` | Focus address bar |
| `Cmd-F` / `Cmd-G` / `Shift-Cmd-G` | Find in page / next / previous (`Esc` closes) |
| `Cmd-R` / `Shift-Cmd-R` | Reload / hard reload |
| `Cmd-[` / `Cmd-]` | Back / forward |
| `Cmd-+` / `Cmd--` / `Cmd-0` | Zoom |
| `Opt-Cmd-I` | Open Chrome DevTools (Chromium panes) |
| `Cmd-W` | Close the Rex pane |
| `Shift-Cmd-B` | Open a sibling pane with the same engine |
| `Ctrl-Opt-Arrow` | Move focus to the adjacent Rex pane |
| `` Ctrl-Opt-` `` | Return focus to Rex |

## Docs and benchmarks

- [AGENTS.md](AGENTS.md) — coding-agent CLI guide (also printed by `rexchrome skill`)
- [docs/benchmarks.md](docs/benchmarks.md) — multi-pane scaling (`1/5/10/20`), mixed workloads, lifecycle policy savings, and Chrome comparison
- [docs/architecture.md](docs/architecture.md) — module boundaries (`PaneSurface`, `BrowserBackend`, lazy CEF pump, deterministic target mapping)
- [docs/baseline-audit.md](docs/baseline-audit.md) — upstream `rexweb` audit and WebKit baseline
- [docs/phase-1-2-poc-report.md](docs/phase-1-2-poc-report.md) — Phase 1–2 PoC verification and initial benchmarks
- [Benchmarks/Scripts/run_suite.py](Benchmarks/Scripts/run_suite.py) and [Benchmarks/Scripts/measure_tree.py](Benchmarks/Scripts/measure_tree.py) — reproducible benchmark harness
- [Tests/Integration/run_e2e.sh](Tests/Integration/run_e2e.sh) — repeatable isolated end-to-end verification suite

## License

MIT. See [LICENSE](LICENSE) and [THIRD_PARTY_LICENSES.txt](THIRD_PARTY_LICENSES.txt) for `acoyfellow/rexweb` (MIT) and CEF/Chromium (BSD-3) notices.
