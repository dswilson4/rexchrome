# Phase 0: Baseline Audit & Environment Note

## Verified Environment

- **Date:** 2026-12-04
- **Hardware:** Apple M3 Pro (`arm64`), 18 GB RAM
- **OS:** macOS 27.2 (Build `26B123`, Darwin 27.2.0)
- **Toolchains:** Apple Swift 6.2.4 (`clang-1700.6.4.2`), CMake 4.4.3, GNU Make, `codesign`, `jq`, `python3`
- **Rex CLI:** `rex 1.0.1` (`commit fd6318a2a8b1aeb29f554dc25d55aaaa8febbdb0`, API rev 31)
- **Rex Server:** `0.1.0-preview.21` (API rev 18)
- **Upstream `acoyfellow/rexweb` commit:** `1869542602877d4553a31c5bd1956929fb512c97` (verified equal to `origin/HEAD` on 2026-12-04; MIT license preserved)

## Verified Baseline Build

- `make build` on unmodified upstream commit `1869542602877d4553a31c5bd1956929fb512c97` succeeds cleanly in ~2s, producing a 504 KB universal-ready arm64 binary (`build/RexWeb.app/Contents/MacOS/RexWeb`).
- The pre-existing `~/Applications/RexWeb.app` (v0.2.0) and `~/.local/bin/rexweb` remain untouched; all `rexchrome` prototyping coexists separately (port `18803`, `~/.rexchrome`).

## Source Audit of `Sources/RexWeb.swift` (1,447 LOC)

| Component | Lines | Engine Coupling | Notes |
| --- | --- | --- | --- |
| `Config` & `Auth` | 9–87 | None | Reads `~/.rexweb/config.json`, manages 600-mode token. |
| `Insets` & `RexChrome` | 89–133 | None | Reads `com.superlogical.rex` `Workspace.*` via `CFPreferencesCopyAppValue`. |
| `Rex` | 141–203 | None | Spawns `rex` CLI (`session.view`, `block call size`, `block rename`, `focus`, `version`). |
| `OverlayWindow` | 205–208 | None | Borderless `NSWindow` overriding `canBecomeKey`/`canBecomeMain = true`. |
| `Panel` & `Popup` | 210–490 | High (`WKWebView`) | Mixes `OverlayWindow` hosting, AppKit toolbar (`bar`, `urlField`, nav buttons), `WKWebView` lifecycle/delegates, and `Tracker` mutable state (`visible`, `lastFrame`, `layoutKey`, `settleUntil`, `focusedInRex`, `pendingFocus`). |
| `ChromeCookies` | 492–605 | WebKit (`HTTPCookie`) | Decrypts Chrome SQLite cookies via Keychain `Chrome Safe Storage`. |
| `Tracker` | 607–868 | Indirect (`App.shared`, `Panel`) | **Zero WebKit calls.** 60 Hz `tick()` queries `CGWindowListCopyWindowInfo`, computes pane rect via `body()`, calls `window.setFrame` + `window.order(.above, relativeTo: rw.number)`. Subscribes to `rex events --all --json`, refreshes `session.view` & `block call size`, reconciles closed blocks. |
| `Server` | 870–937 | None | `NWListener` bound strictly to `127.0.0.1:<port>`; rejects browser `Origin`/`Sec-Fetch-*` headers, requires `Host: 127.0.0.1:<port>` or `localhost:<port>`, requires `POST`, requires constant-time `x-rexweb-token` (except `/health`). |
| `JS` | 939–1014 | Low | Engine-neutral page JS snippets (`snapshot`, `resolve`, `fill`, `evaluate`, `exists`). |
| `Links` & `App` | 1016–1447 | Mixed | Direct calls to `p.web.reload()`, `goBack()`, `goForward()`, `pageZoom`, `insertText()`, `takeSnapshot()`, `callAsyncJavaScript()`. Automation `/click`, `/type`, `/press` require `p.visible == true` because they synthesize AppKit `NSEvent`s into `p.window`. |

## Key Technical Risks Verified Early for Native CEF on macOS

1. **`NSApplication` protocol (`CefAppProtocol` / `CrAppControlProtocol`):** On macOS, Chromium/CEF asserts that `NSApp` implements `isHandlingSendEvent` / `setHandlingSendEvent:`. Standard `NSApplication.shared` will fail assertion unless subclassed before `NSApplication.shared` is instantiated.
2. **Event loop integration:** `CefRunMessageLoop()` runs AppKit's `NSApp run` loop internally (or `settings.external_message_pump = true` integrates with an existing AppKit run loop via `CefBrowserProcessHandler::OnScheduleMessagePumpWork`). For a native Swift/AppKit host (`RexWeb`), verifying clean AppKit + CEF message-loop coexistence is a primary Phase 1 objective.
3. **macOS `.app` bundle & helper processes:** CEF requires `Contents/Frameworks/Chromium Embedded Framework.framework` plus 5 helper `.app` bundles (`Helper`, `Helper (GPU)`, `Helper (Renderer)`, `Helper (Plugin)`, `Helper (Alerts)`) with matching Info.plist identifiers, `LSUIElement=1`, and ad-hoc code signing — without disabling Chromium's sandbox or site isolation.
4. **Native Alloy child `NSView` embedding:** CEF 128+ defaults to Chrome runtime style unless `CefWindowInfo::runtime_style = CEF_RUNTIME_STYLE_ALLOY` is set when calling `window_info.SetAsChild(parentNSView, bounds)`.
5. **macOS focus, Retina scaling, and z-ordering:** Borderless `OverlayWindow` hosting a Chromium `NSView` must properly receive key events, resize smoothly on `NSWindow.didResizeNotification`, render sharply at 2× backing scale, and stack cleanly via `window.order(.above, relativeTo: rexWindowNumber)`.

## Initial Observed Baseline (Existing Live `RexWeb` v0.2.0, 1 Idle Off-Space Pane)

Measured on 2026-12-04 via `/usr/bin/footprint --noCategories` + `lsof` XPC attribution (local web app on `http://127.0.0.1:4310/`):

- `RexWeb` (PID 98699): **29 MB** footprint (peak 84 MB), **3.5–4.7% CPU** continuously (60 Hz `CGWindowListCopyWindowInfo` timer)
- `com.apple.WebKit.WebContent` (PID 98885): **44 MB** footprint (peak 243 MB), 0.0% CPU
- `com.apple.WebKit.GPU` (PID 98882): **19 MB** footprint (peak 153 MB), 0.0% CPU
- `com.apple.WebKit.Networking` (PID 98888): **8 MB** footprint (peak 12 MB), 0.0% CPU
- **Deduplicated Summary Footprint:** **99 MB**

*(Controlled, fresh 1-pane and multi-pane head-to-head benchmarks against CEF will be captured in Phase 2 using `Benchmarks/Scripts/measure_tree.py`.)*
