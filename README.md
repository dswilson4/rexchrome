# rexchrome

Native **Chromium (CEF Alloy)** browser panes for [Rex](https://www.superlogical.com/rex) on macOS — zero Electron, zero terminal pixel-transport, standard Chromium sandboxing & site isolation, shared multi-pane runtime, and native CDP automation (in-process + opt-in `127.0.0.1` remote debugging).

Rex pane geometry and layout synchronization are adapted from [acoyfellow/rexweb](https://github.com/acoyfellow/rexweb) (MIT License). `rexchrome` coexists cleanly alongside `rexweb` on port `18803` (`~/.rexchrome`).

## Prerequisites (macOS Apple Silicon)

- macOS 14+ (`arm64`)
- Xcode Command Line Tools (`swiftc`, `clang++`, `codesign`)
- `cmake` (3.21+), `make`, `jq`, `curl`, `tar`
- Rex CLI (`rex version`)

## Build & Run

```sh
# 1. Fetch and SHA-1 verify pinned CEF 158.0.7 arm64 minimal SDK (~134 MB)
make fetch-cef

# 2. Build Phase 1 standalone AppKit + CEF proof of concept (optional)
make build-poc
./build/cmake/CefPoC.app/Contents/MacOS/CefPoC --url=http://localhost:3000/ --auto-exit=5

# 3. Build RexChrome.app (Swift host + Obj-C++ CEF bridge + 5 sandboxed CEF helpers)
make build

# 4. Check health & open a Chromium pane beside your current Rex pane
./bin/rexchrome doctor
./bin/rexchrome open http://localhost:3000/
```

### Opt-in Localhost CDP (Playwright / Chrome DevTools MCP)

In-process CDP (`eval`, `snapshot`, `click`, `type`, `press`, `wait`, `screenshot`) works out of the box over the token-authenticated `127.0.0.1:18803` control API — even when a pane is hidden or on another Space — with no open TCP debugging port.

To also expose Chromium's TCP CDP endpoint (bound strictly to `127.0.0.1`):

```sh
REXCHROME_CDP_PORT=9229 ./bin/rexchrome open http://localhost:3000/
curl -s http://127.0.0.1:9229/json/list | jq .
```

Or persist `"cdp_port": 9229` in `~/.rexchrome/config.json`.

## Keyboard Shortcuts Inside a Pane

- `Cmd-L`: focus address bar
- `Cmd-R` / `Shift-Cmd-R`: reload / hard reload
- `Cmd-[` / `Cmd-]`: back / forward
- `Cmd-+` / `Cmd--` / `Cmd-0`: zoom
- `Opt-Cmd-I`: open native Chrome DevTools
- `Cmd-W`: close Rex pane
- `Shift-Cmd-B`: open sibling Chromium pane
- `Ctrl-Opt-Arrow` / `` Ctrl-Opt-` ``: return focus to Rex

## Docs & Benchmarks

- [docs/baseline-audit.md](docs/baseline-audit.md) — Phase 0 upstream audit & WebKit baseline
- [docs/phase-1-2-poc-report.md](docs/phase-1-2-poc-report.md) — Phase 1–2 PoC verification, benchmarks, and Go/No-Go architecture recommendation
- [Benchmarks/Scripts/measure_tree.py](Benchmarks/Scripts/measure_tree.py) — Reproducible macOS `footprint` + CPU-time delta benchmark tool
