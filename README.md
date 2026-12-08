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
git clone https://github.com/dswilson4/rexchrome.git
cd rexchrome
./install.sh
```

`./install.sh` checks prerequisites (`cmake`, `jq`, `swiftc`, `rex`), downloads & SHA-1 verifies the pinned CEF 158 arm64 SDK (~134 MB), runs the geometry and config unit tests, builds `RexChrome.app`, and installs:
- `~/Applications/RexChrome.app`
- `~/.local/bin/rexchrome` (make sure `~/.local/bin` is on your `PATH`)
- `~/.config/rex/rexchrome/init.lua`

To enable Rex keybindings (`Ctrl-Shift-Cmd-B`) and command palette actions, add this `pcall`-guarded snippet to `~/.config/rex/init.lua` and reload Rex:

```lua
local ok, rexchrome = pcall(require, "rexchrome")
if ok then rexchrome.setup{} end
```

```sh
rex config check && rex config reload
```

Or run individual `Makefile` targets:

```sh
make fetch-cef   # Download and SHA-1 verify the pinned CEF 158.0.7 arm64 minimal SDK (~134 MB)
make test        # Run deterministic Rex layout geometry & config unit tests
make build       # Build RexChrome.app (Swift host + Obj-C++ CEF bridge + 5 sandboxed helper bundles)
make install     # Install ~/Applications/RexChrome.app, ~/.local/bin/rexchrome, ~/.config/rex/rexchrome/init.lua
```

To run the full 20-check isolated end-to-end integration test suite (does not disturb an active `RexChrome.app` session):

```sh
./Tests/Integration/run_e2e.sh
```

Release & maintenance helpers:
- `./scripts/update-cef.sh` (`--apply` to bump the pinned CEF version & SHA-1 from Spotify's CEF CDN)
- `./scripts/package-release.sh` (builds `dist/rexchrome-<version>-macos-arm64.tar.gz` + `.sha256`; supports optional `CODESIGN_IDENTITY` and `NOTARY_PROFILE` env vars for Developer ID signing & notarization)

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

### Using with any coding agent

`rexchrome` is harness-agnostic — it works from any shell-capable agent (Claude Code, Codex, Antigravity, Gemini CLI, OpenCode, Pi, Cursor, or plain scripts) with zero custom plugins:

- **Agent skill (recommended):** install [skills/rexchrome/SKILL.md](skills/rexchrome/SKILL.md) via `npx skills add dswilson4/rexchrome` (or copy `skills/rexchrome/` into your agent's skills directory). It covers both web-app testing and rendering custom interactive HTML/JS UIs inside Rex panes.
- **CLI mode (zero setup):** tell your agent to run `rexchrome skill` (prints [AGENTS.md](AGENTS.md)) or reference `rexchrome` in your global/project instructions. All CLI commands work off-screen via in-process CDP without opening a TCP port.
- **Playwright or `chrome-devtools` MCP mode (opt-in localhost TCP CDP):** set `"cdp_port": 9229` in `~/.rexchrome/config.json` (or launch with `REXCHROME_CDP_PORT=9229`). Chromium binds strictly to `127.0.0.1:9229`.

```sh
REXCHROME_CDP_PORT=9229 rexchrome open http://localhost:3000/
rexchrome cdp -b "$id"   # returns deterministic target_id, http_url, and ws_url
```

```js
const { chromium } = require('playwright-core');
const browser = await chromium.connectOverCDP('http://127.0.0.1:9229');
const page = browser.contexts()[0].pages()[0];
await page.getByRole('button', { name: 'Refresh' }).click();
await browser.close(); // detaches without closing the Rex pane
```

For `chrome-devtools-mcp`, point it at `--browserUrl http://127.0.0.1:9229`.

### Configuration (`~/.rexchrome/config.json`)

All fields are optional:

```json
{
  "port": 18803,
  "cdp_port": 9229,
  "default_engine": "chromium",
  "default_policy": "keep-alive",
  "default_automate": true,
  "prompt_downloads": false,
  "persist_session_cookies": true,
  "use_keychain": false,
  "suspend_after": 60,
  "search_url": "https://www.google.com/search?q=%s"
}
```

Override state location for isolated tests/sessions via `REXCHROME_DIR=/path/to/dir` and `REXCHROME_PORT=<port>`. `use_keychain`, `persist_session_cookies`, and `prompt_downloads` apply to Chromium panes (local ad-hoc builds default to `--use-mock-keychain` to avoid Login Keychain prompts on rebuilds; set `"use_keychain": true` or `REXCHROME_USE_KEYCHAIN=1` on stably signed builds). Set `"default_automate": false` to lock new panes against CLI/agent automation until you click the lock icon in a pane's toolbar (or open an isolated pane with `rexchrome open --automate`, which maps `default` to `agent` and prefixes any other profile as `agent-<name>` so CLI calls cannot attach to logged-in human profiles). Keep `cdp_port` unset when relying on per-pane lock, since localhost TCP CDP exposes all Chromium targets.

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

- [skills/rexchrome/SKILL.md](skills/rexchrome/SKILL.md) — Agent Skill for Claude Code, Codex, Antigravity, and other harnesses (`npx skills add dswilson4/rexchrome`)
- [AGENTS.md](AGENTS.md) — coding-agent CLI guide (also printed by `rexchrome skill`)
- [docs/benchmarks.md](docs/benchmarks.md) — multi-pane scaling (`1/5/10/20`), mixed workloads, lifecycle policy savings, and Chrome comparison
- [docs/architecture.md](docs/architecture.md) — module boundaries (`PaneSurface`, `BrowserBackend`, lazy CEF pump, deterministic target mapping)
- [docs/baseline-audit.md](docs/baseline-audit.md) — upstream `rexweb` audit and WebKit baseline
- [docs/phase-1-2-poc-report.md](docs/phase-1-2-poc-report.md) — Phase 1–2 PoC verification and initial benchmarks
- [Benchmarks/Scripts/run_suite.py](Benchmarks/Scripts/run_suite.py) and [Benchmarks/Scripts/measure_tree.py](Benchmarks/Scripts/measure_tree.py) — reproducible benchmark harness
- [Tests/Integration/run_e2e.sh](Tests/Integration/run_e2e.sh) — repeatable isolated end-to-end verification suite

## License

MIT. See [LICENSE](LICENSE) and [THIRD_PARTY_LICENSES.txt](THIRD_PARTY_LICENSES.txt) for `acoyfellow/rexweb` (MIT) and CEF/Chromium (BSD-3) notices.
