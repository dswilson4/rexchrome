import AppKit
import Foundation

final class App: NSObject, NSApplicationDelegate, TrackerHost {
  static let shared = App()

  var panels: [String: BrowserPanel] = [:]
  lazy var tracker = Tracker(host: self)
  let server = Server()
  var isQuitting = false

  private var sigintSource: DispatchSourceSignal?
  private var sigtermSource: DispatchSourceSignal?

  var allSurfaces: [PaneSurface] { Array(panels.values) }

  func applicationDidFinishLaunching(_ notification: Notification) {
    Config.ensurePrivateDir(Config.dir)
    _ = Auth.token
    Rex.checkVersion()
    if let e = config.configError { log(e) }
    buildMenu()

    server.onRequest = { [weak self] path, input, reply in
      self?.handle(path: path, input: input, reply: reply)
    }
    server.start()
    tracker.start()

    NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
      self?.key(e) == true ? nil : e
    }

    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let sInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    sInt.setEventHandler { cef_bridge_request_quit() }
    sInt.resume()
    sigintSource = sInt
    let sTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    sTerm.setEventHandler { cef_bridge_request_quit() }
    sTerm.resume()
    sigtermSource = sTerm

    let cdpMsg = config.cdpPort > 0 ? "127.0.0.1:\(config.cdpPort)" : "in-process"
    log("listening on 127.0.0.1:\(config.port) (default_engine=\(config.defaultEngine), cef=lazy, cdp=\(cdpMsg))")
  }

  func prepareForQuit() {
    isQuitting = true
    server.stop()
    tracker.stop()
    // Close WebKit panels cleanly; Chromium panels are closed by cef_bridge_request_quit().
    for p in Array(panels.values) where p.backend.engine == .webkit {
      panels.removeValue(forKey: p.id)
      p.close()
    }
  }

  func buildMenu() {
    let main = NSMenu()
    let appItem = NSMenuItem(); main.addItem(appItem)
    let appMenu = NSMenu(); appItem.submenu = appMenu
    appMenu.addItem(withTitle: "Quit RexChrome", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    let editItem = NSMenuItem(); main.addItem(editItem)
    let edit = NSMenu(title: "Edit"); editItem.submenu = edit
    edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
    let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
    redo.keyEquivalentModifierMask = [.command, .shift]
    edit.addItem(.separator())
    edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    NSApp.mainMenu = main
  }

  var keyPanel: BrowserPanel? { panels.values.first { $0.window.isKeyWindow } }

  func key(_ e: NSEvent) -> Bool {
    guard let p = keyPanel else { return false }
    let m = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
    let c = e.charactersIgnoringModifiers?.lowercased() ?? ""
    if m == .command {
      switch c {
      case "l": p.focusURL(); return true
      case "f": p.showFindBar(); return true
      case "g": p.findNext(); return true
      case "r": p.backend.reload(ignoreCache: false); return true
      case "[": p.backend.goBack(); return true
      case "]": p.backend.goForward(); return true
      case "=", "+": p.backend.zoomIn(); return true
      case "-": p.backend.zoomOut(); return true
      case "0": p.backend.zoomReset(); return true
      case "w": Rex.async(["block", "close", "-s", p.session, p.id]); return true
      default: break
      }
    }
    if m == [.command, .shift], c == "g" { p.findPrevious(); return true }
    if m.isEmpty, e.keyCode == 53, p.isFindVisible { p.hideFindBar(); return true }
    if m == [.command, .shift], c == "r" { p.backend.reload(ignoreCache: true); return true }
    if m == [.command, .option], c == "i" {
      if p.backend.hasDevTools { p.backend.closeDevTools() } else { p.backend.openDevTools() }
      return true
    }
    if m == [.command, .shift], c == "b" { openPane(beside: p.id, session: p.session, url: "", engine: p.backend.engine, profile: p.backend.profile); return true }
    if m == [.control, .option] || m == [.control, .option, .function] || m == [.control, .option, .numericPad, .function] {
      let dir: String? = [123: "left", 124: "right", 125: "down", 126: "up"][Int(e.keyCode)]
      if let dir { returnToRex(p, focus: dir); return true }
    }
    if m == [.control, .option], c == "`" { returnToRex(p, focus: nil); return true }
    return false
  }

  func returnToRex(_ p: BrowserPanel, focus dir: String?) {
    p.sync.focusedInRex = true
    activateRex()
    if let dir { Rex.async(["focus", "-s", p.session, "-b", p.id, dir]) }
  }

  func activateRex() {
    _ = NSRunningApplication.runningApplications(withBundleIdentifier: "com.superlogical.rex").first?.activate()
      ?? NSWorkspace.shared.runningApplications.first { $0.localizedName?.hasPrefix("Rex") == true && $0.activationPolicy == .regular }?.activate()
  }

  func focusSurface(_ surface: PaneSurface) {
    guard let p = surface as? BrowserPanel else { return }
    focus(p)
  }

  func focus(_ p: BrowserPanel) {
    p.lastActive = Date()
    guard p.sync.visible else { p.sync.pendingFocus = true; return }
    NSApp.activate(ignoringOtherApps: true)
    p.window.makeKey()
    p.focusContent()
    if p.focusURLWhenShown { p.focusURLWhenShown = false; p.focusURL() }
  }

  func closeSurface(id: String) {
    closePanel(id)
  }

  func closePanel(_ id: String) {
    guard let p = panels.removeValue(forKey: id) else { return }
    p.close()
  }

  func openPane(beside id: String, session: String, url: String, engine: BrowserEngine, profile: String = "default") {
    let pane = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/rexchrome-pane").path
    Rex.async(["split", "-s", session, "-b", id, "--split=right", "--shell=none", "--label", engine.rawValue,
               "--", "env", "REXCHROME_FOCUS=true", "REXCHROME_ENGINE=\(engine.rawValue)", "REXCHROME_PROFILE=\(profile)", pane, url])
  }

  func makeBackend(engine: BrowserEngine, profile: String, initialURL: String) -> BrowserBackend? {
    switch engine {
    case .webkit:
      return WebKitBackend(profile: profile)
    case .chromium:
      return ChromiumBackend(initialURL: initialURL, profile: profile)
    }
  }

  func resolve(_ raw: Any?) -> BrowserPanel? {
    let s = (raw as? String) ?? ""
    if s.isEmpty { return panels.values.max { $0.lastActive < $1.lastActive } }
    if let p = panels[s] { return p }
    let m = panels.values.filter { $0.id.hasSuffix(s) || $0.lastLabel.localizedCaseInsensitiveContains(s) }
    return m.count == 1 ? m[0] : nil
  }

  // MARK: HTTP API

  func handle(path: String, input: [String: Any], reply: @escaping (Int, Any) -> Void) {
    let ok = { (v: Any) in reply(200, v) }
    let fail = { (s: String) in reply(400, ["error": s]) }
    let route = path.split(separator: "?").first.map(String.init) ?? path

    switch route {
    case "/health":
      let wins = Tracker.rexWindows().rex
      return ok([
        "ok": true,
        "pid": ProcessInfo.processInfo.processIdentifier,
        "panels": panels.count,
        "default_engine": config.defaultEngine,
        "default_policy": config.defaultPolicy,
        "suspend_after": config.suspendAfterSeconds,
        "engines": ["chromium", "webkit"],
        "cef_initialized": ChromiumRuntime.shared.isInitialized,
        "cef_version": String(cString: cef_bridge_version_string()),
        "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.4.0",
        "port": config.port,
        "cdp_port": config.cdpPort,
        "rex_bin": config.rexBin,
        "rex_version": orNull(Rex.version),
        "rex_windows": wins.count,
        "config_error": orNull(config.configError),
      ])

    case "/list":
      return ok(["panels": panels.values.sorted { $0.lastActive > $1.lastActive }.map { $0.info() }])

    case "/register":
      guard let id = input["id"] as? String, let session = input["session"] as? String else {
        return fail("id and session required")
      }
      if let p = panels[id] { return ok(p.info()) }
      let url = input["url"] as? String ?? ""
      let engine = BrowserEngine.parse(input["engine"] as? String)
      let requestedAutomate = (input["automate"] as? Bool) ?? config.defaultAutomate
      let profile = Config.resolveRegistrationProfile(
        rawProfile: (input["profile"] as? String) ?? "default",
        defaultAutomate: config.defaultAutomate,
        requestedAutomate: requestedAutomate
      )
      let policy = PanePolicy.parse(input["policy"] as? String)
      guard let backend = makeBackend(engine: engine, profile: profile, initialURL: url) else {
        return fail("failed to initialize \(engine.rawValue) backend")
      }
      let p = BrowserPanel(
        id: id,
        session: session,
        backend: backend,
        initialURL: url,
        policy: policy,
        automationAllowed: requestedAutomate
      )
      p.onOpenURLInNewPane = { [weak self, weak p] newURL in
        guard let self, let p else { return }
        self.openPane(beside: p.id, session: p.session, url: newURL, engine: p.backend.engine, profile: p.backend.profile)
      }
      p.onClosed = { [weak self] in
        self?.panels.removeValue(forKey: id)
      }
      panels[id] = p
      tracker.bumpActivity(seconds: 2.0)
      tracker.refresh(session)
      log("pane \(id.suffix(6)) registered (engine=\(engine.rawValue), profile=\(backend.profile), policy=\(policy.rawValue), automatable=\(requestedAutomate), url=\(Config.redactURLForLog(url)))")
      if input["focus"] as? Bool == true {
        p.focusURLWhenShown = url.isEmpty
        self.focus(p)
      }
      return ok(p.info())

    case "/close":
      guard let id = input["id"] as? String else { return fail("id required") }
      closePanel(id)
      return ok(["closed": id])

    default:
      break
    }

    guard let p = resolve(input["id"]) else {
      return fail(panels.isEmpty ? "no browser panes; open one with `rexchrome open URL`" : "no single pane matches \(input["id"] ?? "")")
    }

    if !["/info", "/focus", "/loaded"].contains(route), !p.automationAllowed {
      return reply(403, [
        "error": "pane \(p.id.suffix(6)) is locked against automation; click the lock icon in its toolbar to unlock it, or open a separate pane with `rexchrome open --automate`"
      ])
    }
    if route != "/info" { p.lastActive = Date() }

    if ["/eval", "/snapshot", "/click", "/type", "/press", "/shot", "/pdf", "/find", "/wait"].contains(route) {
      if let saved = p.suspendedURL {
        return fail("pane \(p.id) is suspended (\(saved)); run `rexchrome resume -b \(p.id)` or navigate first")
      }
      if p.isFrozen {
        p.setFrozen(false)
      }
    }

    if ["/click", "/type", "/press"].contains(route), !p.backend.supportsOffscreenInput, !p.sync.visible {
      func retry(_ left: Int) {
        if p.sync.visible { return handle(path: path, input: input, reply: reply) }
        if left == 0 {
          return fail("this WebKit pane isn't on screen; show its Rex window or open with --engine chromium for off-screen CDP input")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { retry(left - 1) }
      }
      return retry(12)
    }

    switch route {
    case "/info":
      ok(p.info())

    case "/loaded":
      var replied = false
      let timeout = (input["timeout"] as? NSNumber)?.doubleValue ?? 30
      DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
        if !replied { replied = true; reply(408, ["error": "page still loading after \(Int(timeout))s", "url": p.backend.currentURL]) }
      }
      p.waitForLoad { err in
        guard !replied else { return }
        replied = true
        err == nil ? ok(p.info()) : reply(502, ["error": err!, "url": p.backend.currentURL])
      }

    case "/nav", "/open":
      guard let url = input["url"] as? String else { return fail("url required") }
      p.load(url) { err in
        err == nil ? ok(p.info()) : reply(502, ["error": err!, "url": url])
      }

    case "/back":
      p.backend.goBack()
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { p.waitForLoad { _ in ok(p.info()) } }

    case "/forward":
      p.backend.goForward()
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { p.waitForLoad { _ in ok(p.info()) } }

    case "/reload":
      p.backend.reload(ignoreCache: input["ignore_cache"] as? Bool ?? false)
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { p.waitForLoad { _ in ok(p.info()) } }

    case "/focus":
      focus(p)
      ok(p.info())

    case "/devtools":
      if input["close"] as? Bool == true {
        p.backend.closeDevTools()
      } else {
        p.backend.openDevTools()
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
        ok(["ok": true, "id": p.id, "engine": p.backend.engine.apiName, "has_devtools": p.backend.hasDevTools])
      }

    case "/policy":
      guard let raw = input["policy"] as? String,
            let parsed = PanePolicy(rawValue: raw.lowercased()) else {
        return fail("policy must be keep-alive, throttle, or suspend")
      }
      p.setPolicy(parsed)
      ok(p.info())

    case "/suspend":
      _ = p.suspendNow()
      ok(p.info())

    case "/resume":
      p.resumeIfSuspended { err in
        err == nil ? ok(p.info()) : reply(502, ["error": err!, "url": p.backend.currentURL])
      }

    case "/mute":
      let muted = (input["muted"] as? Bool) ?? !p.backend.isMuted
      p.backend.setMuted(muted)
      p.updateChrome()
      ok(p.info())

    case "/find":
      let text = input["text"] as? String ?? ""
      let forward = input["forward"] as? Bool ?? true
      let next = input["next"] as? Bool ?? false
      let clear = input["clear"] as? Bool ?? false
      p.findViaAPI(text: text, forward: forward, findNext: next, clear: clear) { res in
        ok(res)
      }

    case "/console":
      guard let tel = p.backend as? TelemetryBackendCapability else {
        return fail("pane \(p.id) uses WebKit; console capture requires --engine chromium")
      }
      let clear = input["clear"] as? Bool ?? false
      let errorsOnly = input["errors_only"] as? Bool ?? false
      let limit = (input["limit"] as? NSNumber)?.intValue ?? 100
      ok(["id": p.id, "entries": tel.consoleEntries(clear: clear, errorsOnly: errorsOnly, limit: limit)])

    case "/network":
      guard let tel = p.backend as? TelemetryBackendCapability else {
        return fail("pane \(p.id) uses WebKit; network capture requires --engine chromium")
      }
      let clear = input["clear"] as? Bool ?? false
      let errorsOnly = input["errors_only"] as? Bool ?? false
      let limit = (input["limit"] as? NSNumber)?.intValue ?? 100
      ok(["id": p.id, "requests": tel.networkRequests(clear: clear, errorsOnly: errorsOnly, limit: limit)])

    case "/cdp":
      guard let cdp = p.backend as? CDPBackendCapability else {
        return fail("pane \(p.id) uses WebKit; CDP requires --engine chromium")
      }
      if let method = input["method"] as? String, !method.isEmpty {
        let params = input["params"] as? [String: Any]
        cdp.sendCDP(method: method, params: params) { success, obj in
          success ? ok(["ok": true, "result": obj]) : fail((obj["message"] as? String) ?? "CDP error")
        }
      } else {
        cdp.resolveTargetID { targetID in
          var out: [String: Any] = [
            "id": p.id,
            "engine": p.backend.engine.apiName,
            "url": p.backend.currentURL,
            "in_process_cdp": true,
            "cdp_port": config.cdpPort,
          ]
          if let targetID {
            out["target_id"] = targetID
          }
          if config.cdpPort > 0 {
            out["http_url"] = "http://127.0.0.1:\(config.cdpPort)"
            if let targetID {
              out["ws_url"] = "ws://127.0.0.1:\(config.cdpPort)/devtools/page/\(targetID)"
            }
          }
          ok(out)
        }
      }

    case "/eval":
      let code = input["js"] as? String ?? ""
      p.backend.evalExpression(BrowserJS.evalExpression(code, asExpression: true)) { v, e in
        guard let e else { return ok(["value": v ?? NSNull()]) }
        if !e.contains("SyntaxError") && !e.contains("Unexpected") { return fail(e) }
        p.backend.evalExpression(BrowserJS.evalExpression(code, asExpression: false)) { v2, e2 in
          e2 == nil ? ok(["value": v2 ?? NSNull()]) : fail(e2!)
        }
      }

    case "/snapshot":
      let args: [String: Any] = ["max": input["max"] ?? 400, "textMax": input["text_max"] ?? 6000]
      p.backend.evalExpression(BrowserJS.call(BrowserJS.snapshot, args: args)) { v, e in
        if let e { return fail(e) }
        guard let d = v as? [String: Any] else { return fail("snapshot returned no object") }
        ok(d)
      }

    case "/click":
      p.backend.evalExpression(BrowserJS.call(BrowserJS.resolve, args: ["target": input["target"] as? String ?? ""])) { v, e in
        guard e == nil, let d = v as? [String: Any] else { return fail(e ?? "resolve failed") }
        if let err = d["error"] as? String { return fail(err) }
        let x = (d["x"] as? NSNumber)?.doubleValue ?? 0
        let y = (d["y"] as? NSNumber)?.doubleValue ?? 0
        p.backend.click(x: x, y: y) { cerr in
          if let cerr { return fail(cerr) }
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { p.waitForLoad { _ in ok(p.info()) } }
        }
      }

    case "/type":
      let target = input["target"] as? String ?? ""
      let text = input["text"] as? String ?? ""
      let clear = input["clear"] as? Bool ?? false
      let submit = input["submit"] as? Bool ?? false
      if p.backend.supportsOffscreenInput {
        p.backend.evalExpression(BrowserJS.call(BrowserJS.focusForType, args: ["target": target, "clear": clear])) { v, e in
          guard e == nil, let d = v as? [String: Any] else { return fail(e ?? "focus failed") }
          if let err = d["error"] as? String { return fail(err) }
          p.backend.insertText(text) { errIns in
            if let errIns { return fail(errIns) }
            if submit {
              p.backend.pressKey("enter") { _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { p.waitForLoad { _ in ok(p.info()) } }
              }
            } else {
              DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { p.waitForLoad { _ in ok(p.info()) } }
            }
          }
        }
      } else {
        p.backend.evalExpression(BrowserJS.call(BrowserJS.fillFallback, args: [
          "target": target, "text": text, "clear": clear, "submit": submit,
        ])) { v, e in
          guard e == nil else { return fail(e!) }
          if let d = v as? [String: Any], let err = d["error"] as? String { return fail(err) }
          if let d = v as? [String: Any], d["native"] as? Bool == true {
            p.backend.insertText(text) { _ in
              if submit { p.backend.pressKey("enter") { _ in ok(p.info()) } } else { ok(p.info()) }
            }
            return
          }
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { p.waitForLoad { _ in ok(p.info()) } }
        }
      }

    case "/press":
      guard let k = input["key"] as? String else { return fail("key required") }
      p.backend.pressKey(k) { err in
        err == nil ? ok(["pressed": k]) : fail(err!)
      }

    case "/shot":
      let path = (input["path"] as? String) ?? NSTemporaryDirectory() + "rexchrome-\(p.id.suffix(6))-\(Int(Date().timeIntervalSince1970)).png"
      let fullPage = input["full_page"] as? Bool ?? false
      guard path.lowercased().hasSuffix(".png") else { return fail("screenshot path must end in .png") }
      p.backend.screenshot(path: path, fullPage: fullPage) { info, err in
        if let info { ok(info) } else { fail(err ?? "screenshot failed") }
      }

    case "/pdf":
      let path = (input["path"] as? String) ?? NSTemporaryDirectory() + "rexchrome-\(p.id.suffix(6))-\(Int(Date().timeIntervalSince1970)).pdf"
      guard path.lowercased().hasSuffix(".pdf") else { return fail("pdf path must end in .pdf") }
      p.backend.printToPDF(path: path) { info, err in
        if let info { ok(info) } else { fail(err ?? "pdf export failed") }
      }

    case "/wait":
      let deadline = Date().addingTimeInterval((input["timeout"] as? NSNumber)?.doubleValue ?? 15)
      let sel = input["selector"] as? String ?? ""
      let text = input["text"] as? String ?? ""
      let idleMs = (input["network_idle_ms"] as? NSNumber)?.doubleValue ?? 0
      let args: [String: Any] = ["selector": sel, "text": text]
      func checkIdle() -> Bool {
        guard idleMs > 0 else { return true }
        guard let tel = p.backend as? TelemetryBackendCapability else { return true }
        if tel.inflightRequestCount > 0 { return false }
        let quietMs = Date().timeIntervalSince(tel.lastNetworkActivity) * 1000.0
        return quietMs >= idleMs
      }
      func poll() {
        if !checkIdle() {
          if Date() > deadline { return reply(408, ["error": "timed out waiting for network idle"]) }
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: poll)
          return
        }
        if sel.isEmpty && text.isEmpty {
          return ok(p.info())
        }
        p.backend.evalExpression(BrowserJS.call(BrowserJS.exists, args: args)) { v, _ in
          if v as? Bool == true { return ok(p.info()) }
          if Date() > deadline { return reply(408, ["error": "timed out"]) }
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: poll)
        }
      }
      p.waitForLoad { err in
        if let err { return reply(502, ["error": err, "url": p.backend.currentURL]) }
        poll()
      }

    default:
      reply(404, ["error": "unknown route \(route)"])
    }
  }
}
