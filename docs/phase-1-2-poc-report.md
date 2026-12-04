# Phase 1–2 Native CEF Proof-of-Concept Report & Go/No-Go Recommendation

## Executive Decision: **GO**

A native, GPU-accelerated **Chromium Embedded Framework (CEF 158.0.7 / Chromium 158.0.8127.108)** Alloy child `NSView` **can** be hosted directly inside a borderless AppKit `OverlayWindow` and synchronized with Rex panes on Apple Silicon macOS — with **zero Electron**, **zero offscreen pixel transport**, **standard Chromium sandboxing & site isolation intact**, **shared single-runtime multi-pane hosting**, and **both in-process and opt-in localhost CDP**.

Proceeding to **Phases 3–4 (interchangeable `PaneSurface` + `BrowserBackend` architecture supporting both WebKit and Chromium)** is strongly recommended.

---

## Verified Environment & Build Inputs

- **Hardware:** Apple M3 Pro (`arm64`), 18 GB RAM
- **OS:** macOS 27.2 (`26B123`, Darwin 27.2.0)
- **Toolchains:** Apple Swift 6.2.4, AppleClang 17.0, CMake 4.4.3, GNU Make
- **Rex:** CLI `1.0.1` (API rev 31), Server `0.1.0-preview.21` (API rev 18)
- **Pinned CEF SDK:** `cef_binary_158.0.7+g8900448+chromium-158.0.8127.108_macosarm64_minimal.tar.bz2`
  - **SHA-1 verified:** `065a3f6ef3b792f634a000043e66904435a40b9f` (134 MB compressed)
  - **Sandbox:** `CEF_USE_SANDBOX=ON`, `settings.no_sandbox = 0`, `CefScopedSandboxContext` + `CefScopedLibraryLoader` (runtime framework loading, not direct linking)
- **Reference RexWeb commit audited:** `1869542602877d4553a31c5bd1956929fb512c97` (MIT license attributed in `LICENSE`)

---

## Status Classification

### 1. Verified & Tested Functionality
- **Phase 1 standalone PoC (`build/cmake/CefPoC.app`):**
  - Native AppKit `NSWindow` + `RexChromeApplication : NSApplication <CefAppProtocol>` (`isHandlingSendEvent`, `setHandlingSendEvent:`, `CefScopedSendingEvent`).
  - Sandboxed CEF Alloy child `NSView` (`SetAsChild` + `CEF_RUNTIME_STYLE_ALLOY`) rendered a local interactive web app on `http://127.0.0.1:4310/` (HTTP 200, `Chrome/158.0.0.0`).
  - In-process CDP (`CefBrowserHost::ExecuteDevToolsMethod` + `CefDevToolsMessageObserver`) answered `Runtime.evaluate`.
  - Clean `DoClose` → `OnBeforeClose` → `CefQuitMessageLoop` → `CefShutdown` exited with status `0` and **zero orphan helper processes**.
- **Phase 2 Rex overlay integration (`build/RexChrome.app`, port `18803`, `~/.rexchrome`):**
  - Coexisted cleanly alongside unmodified `~/Applications/RexWeb.app` (`127.0.0.1:18802`) without modifying `RexWeb.app`, `~/.local/bin/rexweb`, or `agent-config`.
  - Opened a live Chromium pane beside the active Rex terminal block (`visible: true`, `1708×1320`).
  - Verified native AppKit toolbar (`Back`, `Forward`, `Reload`, `DevTools`, URL bar) + Chromium child `NSView` resizing smoothly with Rex split geometry.
  - Verified in-process CDP automation:
    - `rexchrome snapshot` numbered interactive controls (`[e1]`–`[e11]`) and extracted page text.
    - `rexchrome click e6` switched tabs live inside the web app and back via `Input.dispatchMouseEvent`.
    - `rexchrome screenshot` saved a crisp 1708×1320 PNG via `Page.captureScreenshot` (visually verified).
  - Verified **shared multi-pane runtime**: opened a 2nd Chromium pane (`--split=below`), confirmed `/json/list` listed 2 page targets inside the single CEF runtime, closed the 2nd pane, and confirmed immediate renderer termination & memory recovery.
  - Verified **opt-in external CDP** (`REXCHROME_CDP_PORT=9229`, strictly bound to `127.0.0.1` via `--remote-debugging-address=127.0.0.1`): `/json/version` (`Chrome/158.0.8127.108`, Protocol `1.3`), `/json/list`, and a live Node.js `WebSocket` JSON-RPC `Runtime.evaluate` round-trip all succeeded.

### 2. Implemented (Not Yet Exhaustively Interactive-Stress-Tested)
- Floating/zoomed/multi-monitor Rex layout geometry (ported directly from `Tracker` in `RexWeb.swift`, ready for interactive verification).
- Keyboard shortcuts inside overlay windows (`Cmd-L`, `Cmd-R`, `Shift-Cmd-R`, `Cmd-[`/`]`, `Cmd-+`/`-`/`0`, `Opt-Cmd-I` Chrome DevTools, `Cmd-W`, `Ctrl-Opt-Arrow` return to Rex).
- `/cdp` info endpoint update (reads `/json/list` instead of calling browser-domain `Target.getTargetInfo` on the page agent; takes effect on next `make build`).

### 3. Not Yet Implemented (Planned Phases 3–8)
- `PaneSurface` + `BrowserBackend` protocol extraction (`WebKitBackend` + `ChromiumBackend` selectable per-pane via `--engine webkit|chromium` with lazy CEF initialization so WebKit-only users pay zero Chromium cost).
- Full Playwright `connectOverCDP` multi-page test suite, OAuth popup polish, downloads, permission prompts, and Phase 7 event-driven `Tracker` CPU optimization.

---

## Initial Process-Tree Resource Benchmarks

Measured on Apple M3 Pro / macOS 27.2 using `/usr/bin/footprint --noCategories -f bytes` (deduplicated physical footprint across host + subprocesses/XPC) and `ps` CPU-time deltas via `Benchmarks/Scripts/measure_tree.py`. Workload: identical local interactive web app on `http://127.0.0.1:4310/`.

| Configuration | Processes | Summary Footprint | Incremental vs. 1 Pane | Total CPU (3s window) | Notes |
| --- | ---: | ---: | ---: | ---: | --- |
| **WebKit (`RexWeb` v0.2.0, 1 idle hidden pane)** | 5 | **125.6 MB** | baseline | **8.2%** (7.2% host, 1.0% `rex`, 0.0% WebKit) | Host 29.3 MB, WebContent 43.8 MB, GPU 18.8 MB, Net 7.9 MB, `rex` 25.9 MB |
| **CEF (`RexChrome` PoC, 1 visible pane, immediate post-warmup)** | 7 | **475.8 MB** | — | **12.5%** (10.2% host, 2.2% `rex`, 0.0% CEF helpers) | GPU helper transiently peaked at 267 MB during shader/tile warmup |
| **CEF (`RexChrome` PoC, 2 visible panes, shared runtime)** | 8 | **348.0 MB** | **+33.5 MB** vs. settled 1-pane | **18.4%** (15.2% host, 2.3% `rex`, 1.0% helpers) | Single host/GPU/Network/Storage shared; 2nd renderer = 56.5 MB, GPU settled to 77.5 MB |
| **CEF (`RexChrome` PoC, 1 visible pane after closing 2nd)** | 7 | **314.5 MB** | **-33.5 MB recovered** | **16.7%** (13.9% host, 1.9% `rex`, 1.0% helpers) | Host 89.3 MB, GPU 72.7 MB, Renderer 61.4 MB, spare Renderer 25.6 MB, Net 22.9 MB, Storage 19.7 MB, `rex` 22.9 MB |

### Key Performance Findings
1. **Steady-state memory delta:** Native CEF adds **~189 MB** over WebKit for the 1st pane (`314.5 MB` vs. `125.6 MB`), and only **~33–56 MB per additional pane** because the browser host, GPU, NetworkService, and StorageService processes are shared.
2. **Idle CPU hotspot is `Tracker`, NOT Chromium:** All Chromium Renderer, GPU, Network, and Storage helper processes idled at **0.0–0.5% CPU**. Virtually all idle CPU (`7–15%`) in **both** `RexWeb` and `RexChrome` comes from `Tracker`'s 60 Hz `CGWindowListCopyWindowInfo` polling loop — making Phase 7 event-driven / adaptive-rate window tracking a high-leverage optimization for both engines.
3. **macOS `DoClose` detail discovered & solved:** For Alloy child `NSView`s hosted in borderless `OverlayWindow`s (no `NSWindowStyleMaskClosable`), returning `false` from `CefLifeSpanHandler::DoClose` triggers `-[NSWindow performClose:]` which silently no-ops. Detaching the child view (`removeFromSuperview`) in `DoClose` and returning `true` yields clean `OnBeforeClose` destruction and zero orphan helper processes.
4. **In-process CDP eliminates off-screen automation blockers:** `CefBrowserHost::ExecuteDevToolsMethod` works without opening a TCP debugging port AND works even when the overlay window is hidden or on another macOS Space.

---

## Recommendation: Next Steps

Proceed with **Phase 3 (`PaneSurface` extraction)** and **Phase 4 (`BrowserBackend` abstraction for WebKit + Chromium)**, followed by **Phase 5 (Playwright `connectOverCDP` validation)** and **Phase 7 (adaptive/event-driven `Tracker` CPU reduction)**.
