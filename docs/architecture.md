# Architecture

`rexchrome` separates Rex pane synchronization from browser rendering so WebKit and Chromium (CEF) share one native macOS overlay host while keeping engine-specific capabilities explicit.

## Module Layout

```text
Sources/
  Core/
    Config.swift         # ~/.rexchrome/config.json, token auth (mode 600), logging
    Rex.swift            # com.superlogical.rex preferences + Rex CLI client
    Geometry.swift       # Pure deterministic layout math (unit-tested in Tests/Geometry)
    OverlayWindow.swift  # Borderless AppKit NSWindow (canBecomeKey / canBecomeMain)
    PaneSurface.swift    # Narrow PaneSurface + TrackerHost protocols (zero engine imports)
    Tracker.swift        # Adaptive Rex pane sync (60 Hz burst on activity -> 2 Hz idle)
  Browser/
    BrowserBackend.swift # BrowserEngine, BrowserBackend protocol, CDPBackendCapability
    BrowserJS.swift      # Shared DOM snapshot / resolve / wait / eval snippets
    BrowserPanel.swift   # Shared AppKit toolbar + OverlayWindow hosting any BrowserBackend
  WebKit/
    WebKitBackend.swift  # WKWebView backend + popup window support (isolated data store)
  Chromium/
    CEFBridge.h          # Pure C bridge header imported by Swift & standalone CefPoC
    CEFBridge.mm         # Lazy CEF Alloy runtime, external pump, JS/file/download/crash handlers
    ChromiumBackend.swift# CEF BrowserBackend + CDPBackendCapability implementation
    CEFHelper/           # Sandboxed macOS helper app executable + Info.plist template
    PoC/                 # Phase 1 standalone AppKit + CEF proof-of-concept target
  API/
    Server.swift         # 127.0.0.1 HTTP server (rejects Origin/Sec-Fetch-*, checks Host & token)
    App.swift            # Pane coordinator, per-pane engine factory, shortcuts, API routing
  main.swift             # Prepares CefAppProtocol NSApplication, runs AppKit loop, shuts down CEF
```

## Key Design Decisions

1. **Lazy CEF initialization via AppKit external message pump:** `main.swift` calls `cef_bridge_prepare_application()` before touching `NSApplication.shared`, ensuring `NSApp` conforms to `CefAppProtocol` without loading `Chromium Embedded Framework.framework`. If a session only opens `--engine webkit` panes, `dlopen` is never called on CEF and zero Chromium helper processes start. Opening the first `--engine chromium` pane lazily initializes CEF (`external_message_pump = true`, `no_sandbox = 0`) and pumps `CefDoMessageLoopWork()` via coalesced main-queue `OnScheduleMessagePumpWork` timers.
2. **Engine-agnostic `Tracker` with adaptive polling:** `Tracker` depends only on `PaneSurface` and `TrackerHost`. It polls at 60 Hz during Rex layout events, window movement, app/Space switches, and layout settling, then drops to 2 Hz when steady — cutting idle host CPU dramatically compared to continuous 60 Hz `CGWindowListCopyWindowInfo` polling.
3. **In-process CDP + opt-in `127.0.0.1` TCP CDP:** Chromium automation (`eval`, `snapshot`, `click`, `type`, `press`, `screenshot`, `wait`) runs through `CefBrowserHost::ExecuteDevToolsMethod` over the token-authenticated `127.0.0.1:18803` API — working even when a pane is hidden or on another macOS Space, with no open TCP debugging port required. Enabling `cdp_port` (or `REXCHROME_CDP_PORT`) additionally binds Chromium's TCP CDP strictly to `127.0.0.1` (`--remote-debugging-address=127.0.0.1`) for Playwright (`connectOverCDP`) and `chrome-devtools` MCP.
4. **Deterministic pane-to-CDP target mapping:** `/cdp` resolves each Chromium pane's exact target ID via in-process `Page.getFrameTree` (`frameTree.frame.id == /json/list target.id`), eliminating URL ambiguity when multiple panes load the same URL.
5. **macOS Alloy `DoClose` handling:** Borderless `OverlayWindow`s lack `NSWindowStyleMaskClosable`, so `-[NSWindow performClose:]` no-ops. `PaneClient::DoClose` detaches the CEF child `NSView` via `removeFromSuperview` and returns `true`, ensuring deterministic `OnBeforeClose` teardown and zero orphan helper processes on pane close or `SIGTERM`.
