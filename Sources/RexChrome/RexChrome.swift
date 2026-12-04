// RexChrome — Native Chromium (CEF Alloy) browser panes for Rex.
// Rex layout geometry and pane synchronization adapted from acoyfellow/rexweb
// (commit 1869542602877d4553a31c5bd1956929fb512c97, MIT License).

import AppKit
import CoreGraphics
import Foundation
import Network
import Security

// ---------------------------------------------------------------------------
// Configuration & Localhost Token Auth
// ---------------------------------------------------------------------------

struct Config {
  var top: Double?, left: Double?, right: Double?, bottom: Double?
  var gap: Double?, header: Double?, radius: Double?
  var port = 18803
  var cdpPort = 0  // Opt-in only; bound strictly to 127.0.0.1 when > 0
  var searchURL = "https://www.google.com/search?q=%s"
  var rexBin = ""
  var configError: String?

  static let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".rexchrome")
  static let profileDir = dir.appendingPathComponent("profile")

  static func findRex() -> String {
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser.path
    var candidates: [String] = []
    for root in ["/Applications", "\(home)/Applications"] {
      for app in ["Rex", "Rex Beta"] {
        candidates.append("\(root)/\(app).app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex")
      }
    }
    candidates += ["\(home)/.local/bin/rex", "/opt/homebrew/bin/rex", "/usr/local/bin/rex"]
    return candidates.first { fm.isExecutableFile(atPath: $0) } ?? "rex"
  }

  static func load() -> Config {
    var c = Config()
    let env = ProcessInfo.processInfo.environment
    let url = dir.appendingPathComponent("config.json")
    if let data = try? Data(contentsOf: url) {
      if let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        func n(_ k: String) -> Double? { (o[k] as? NSNumber)?.doubleValue }
        c.top = n("top"); c.left = n("left"); c.right = n("right"); c.bottom = n("bottom")
        c.gap = n("gap"); c.header = n("header"); c.radius = n("radius")
        if let p = o["port"] as? NSNumber { c.port = p.intValue }
        if let p = o["cdp_port"] as? NSNumber, p.intValue >= 1024, p.intValue <= 65535 { c.cdpPort = p.intValue }
        if let b = o["rex_bin"] as? String { c.rexBin = b }
        if let u = o["search_url"] as? String {
          if u.contains("%s") { c.searchURL = u } else { c.configError = "search_url needs %s where the query goes" }
        }
      } else {
        c.configError = "~/.rexchrome/config.json isn't a valid JSON object"
      }
    }
    if let bin = env["REX_BIN"], !bin.isEmpty { c.rexBin = bin }
    if c.rexBin.isEmpty { c.rexBin = findRex() }
    if let pStr = env["REXCHROME_PORT"], let p = Int(pStr), p > 0 { c.port = p }
    if let cdpStr = env["REXCHROME_CDP_PORT"], let p = Int(cdpStr), p >= 1024, p <= 65535 {
      c.cdpPort = p
    }
    return c
  }
}

var config = Config.load()

enum Auth {
  static let file = Config.dir.appendingPathComponent("token")

  static let token: String = {
    let fm = FileManager.default
    try? fm.createDirectory(at: Config.dir, withIntermediateDirectories: true)
    if let t = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), t.count >= 32 {
      try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
      return t
    }
    var bytes = [UInt8](repeating: 0, count: 32)
    _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    let t = bytes.map { String(format: "%02x", $0) }.joined()
    fm.createFile(atPath: file.path, contents: Data(t.utf8), attributes: [.posixPermissions: 0o600])
    return t
  }()

  static func matches(_ given: String?) -> Bool {
    guard let given else { return false }
    let a = Array(given.utf8), b = Array(token.utf8)
    guard a.count == b.count else { return false }
    return zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
  }
}

func orNull(_ v: Any?) -> Any { v ?? NSNull() }

let logFileURL = Config.dir.appendingPathComponent("rexchrome.log")

func log(_ s: String) {
  let line = "[rexchrome] \(s)\n"
  let data = Data(line.utf8)
  FileHandle.standardError.write(data)
  try? FileManager.default.createDirectory(at: Config.dir, withIntermediateDirectories: true)
  if !FileManager.default.fileExists(atPath: logFileURL.path) {
    FileManager.default.createFile(atPath: logFileURL.path, contents: nil)
  }
  if let fh = try? FileHandle(forWritingTo: logFileURL) {
    fh.seekToEndOfFile()
    fh.write(data)
    try? fh.close()
  }
}

// ---------------------------------------------------------------------------
// Rex Preferences & CLI Client (Zero Engine Coupling)
// ---------------------------------------------------------------------------

struct Insets: Equatable {
  var top, left, right, bottom, gap, header, radius: Double
  var floatHeader = 36.0
  var floatTop = 38.0, floatLeft = 0.0, floatRight = 0.0
}

enum RexPrefs {
  static let domain = "com.superlogical.rex" as CFString

  static func value(_ key: String) -> Any? {
    CFPreferencesCopyAppValue("Workspace.\(key)" as CFString, domain)
  }

  static func read() -> Insets {
    CFPreferencesAppSynchronize(domain)
    let compact = value("paneDensity") as? String == "compact"
    let e = compact ? 0.0 : 8.0
    var i = compact
      ? Insets(top: 41, left: e, right: e, bottom: e, gap: 2, header: 35, radius: 0)
      : Insets(top: 46, left: e, right: e, bottom: e, gap: 8, header: 36, radius: 10)
    let headers = value("paneHeaderVisibility") as? String
      ?? (((value("showsPaneHeaders") as? NSNumber)?.boolValue ?? true) ? "always" : "never")
    if headers != "always" { i.header = 0; i.floatHeader = 0 }
    let toolbar = value("toolbarBehavior") as? String ?? "alwaysShow"
    i.floatTop = i.top - e
    if value("tabStyle") as? String != "vertical", toolbar != "alwaysShow" { i.top = e; i.floatTop = 0 }
    if value("tabStyle") as? String == "vertical" {
      i.top = e
      i.floatTop = 38
      let collapsed = (value("sidebarCollapsed") as? NSNumber)?.boolValue ?? false
      if !collapsed {
        let w = (value("sidebarWidth") as? NSNumber)?.doubleValue ?? 0
        if value("sidebarPosition") as? String == "right" { i.right = w; i.floatRight = w } else { i.left = w; i.floatLeft = w; i.floatTop = 0 }
      }
    }
    if let t = config.top { i.top = t }
    if let l = config.left { i.left = l }
    if let r = config.right { i.right = r }
    if let b = config.bottom { i.bottom = b }
    if let g = config.gap { i.gap = g }
    if let h = config.header { i.header = h }
    if let r = config.radius { i.radius = r }
    return i
  }
}

enum Rex {
  static let queue = DispatchQueue(label: "rexchrome.rex", attributes: .concurrent)

  @discardableResult
  static func run(_ args: [String]) -> Data? {
    let p = Process()
    if config.rexBin.contains("/") {
      p.executableURL = URL(fileURLWithPath: config.rexBin)
      p.arguments = args
    } else {
      p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
      p.arguments = [config.rexBin] + args
    }
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { log("rex failed: \(error)"); return nil }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return p.terminationStatus == 0 ? data : nil
  }

  static func view(_ session: String) -> [String: Any]? {
    let args = String(data: try! JSONSerialization.data(withJSONObject: ["session_id": session]), encoding: .utf8)!
    guard let data = run(["api", "call", "session.view", args]) else { return nil }
    return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
  }

  static func async(_ args: [String]) { queue.async { run(args) } }

  static var version: String?
  static func checkVersion() {
    queue.async {
      let v = run(["version"]).map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
      DispatchQueue.main.async { version = v }
      if v == nil { log("can't run rex at \(config.rexBin); set rex_bin in ~/.rexchrome/config.json") }
    }
  }

  struct Grid { let columns, rows, cellWidth, cellHeight: Double }

  static func size(block: String, session: String) -> (displayed: Bool, grid: Grid?)? {
    guard let data = run(["block", "call", "-s", session, "-b", block, "size"]),
          let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    let shown = !((o["desired"] as? [Any]) ?? []).isEmpty
    func n(_ k: String) -> Double? { (o[k] as? NSNumber)?.doubleValue }
    guard let c = n("columns"), let r = n("rows"), let w = n("cell_width_px"), let h = n("cell_height_px") else { return (shown, nil) }
    return (shown, Grid(columns: c, rows: r, cellWidth: w, cellHeight: h))
  }

  static let labelQueue = DispatchQueue(label: "rexchrome.label")
  static var pendingLabels: [String: (String, String)] = [:]
  static let labelLock = NSLock()

  static func setLabel(block: String, session: String, _ label: String) {
    labelLock.lock(); pendingLabels[block] = (session, label); labelLock.unlock()
    labelQueue.async {
      labelLock.lock(); let next = pendingLabels.removeValue(forKey: block); labelLock.unlock()
      guard let (session, label) = next else { return }
      run(["block", "rename", "-s", session, block, label])
    }
  }
}

// ---------------------------------------------------------------------------
// Native AppKit OverlayWindow + CEF Alloy Panel
// ---------------------------------------------------------------------------

final class OverlayWindow: NSWindow {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }
}

final class Panel: NSObject, NSTextFieldDelegate {
  let id: String
  let session: String
  let window: OverlayWindow
  let bar = NSView()
  let browserContainer = NSView()
  let urlField = NSTextField()
  let backButton = NSButton()
  let forwardButton = NSButton()
  let reloadButton = NSButton()
  let devtoolsButton = NSButton()

  var cefHandle: Int64 = 0
  var currentURL: String = ""
  var currentTitle: String = ""
  var isLoading = false
  var canGoBack = false
  var canGoForward = false
  var loadWaiters: [(String?) -> Void] = []
  var lastError: String?
  var lastLabel = ""
  var visible = false
  var lastFrame = NSRect.zero
  var layoutKey = ""
  var settleUntil = Date.distantPast
  var lastActive = Date()
  var focusedInRex = false
  var pendingFocus = false
  var focusURLWhenShown = false
  var closed = false

  static let barHeight: CGFloat = 30

  init(id: String, session: String, initialURL: String) {
    self.id = id
    self.session = session
    window = OverlayWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                           styleMask: [.borderless], backing: .buffered, defer: false)
    super.init()

    window.isReleasedWhenClosed = false
    window.hasShadow = false
    window.backgroundColor = .clear
    window.isOpaque = false
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

    let root = NSView(frame: window.contentView?.bounds ?? NSRect(x: 0, y: 0, width: 640, height: 480))
    root.wantsLayer = true
    root.layer?.cornerRadius = 10
    root.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
    root.layer?.masksToBounds = true
    root.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    window.contentView = root

    for (b, sym, tip, sel) in [
      (backButton, "chevron.left", "Back", #selector(goBack)),
      (forwardButton, "chevron.right", "Forward", #selector(goForward)),
      (reloadButton, "arrow.clockwise", "Reload", #selector(reload)),
      (devtoolsButton, "wrench.and.screwdriver", "Chrome DevTools (Opt-Cmd-I)", #selector(openDevTools)),
    ] {
      b.image = NSImage(systemSymbolName: sym, accessibilityDescription: tip)
      b.bezelStyle = .accessoryBarAction
      b.isBordered = false
      b.toolTip = tip
      b.target = self
      b.action = sel
      bar.addSubview(b)
    }

    urlField.placeholderString = "Search or enter address (Chromium)"
    urlField.font = .systemFont(ofSize: 12)
    urlField.bezelStyle = .roundedBezel
    urlField.focusRingType = .none
    urlField.lineBreakMode = .byTruncatingTail
    urlField.usesSingleLineMode = true
    urlField.delegate = self
    urlField.target = self
    urlField.action = #selector(submitURL)
    bar.addSubview(urlField)

    root.addSubview(bar)
    root.addSubview(browserContainer)
    layout()

    NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self] _ in
      self?.layout()
    }
    NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
      guard let self else { return }
      self.lastActive = Date()
      Rex.async(["focus", "-s", self.session, self.id])
    }

    let normalized = Panel.normalize(initialURL)?.absoluteString ?? "about:blank"
    if !initialURL.isEmpty {
      self.currentURL = normalized
      self.isLoading = true
    }

    let cbs = App.makeCEFCallbacks()
    let b = browserContainer.bounds
    cefHandle = cef_bridge_create_browser(
      Unmanaged.passUnretained(browserContainer).toOpaque(),
      Int32(max(100, Int(b.width))),
      Int32(max(100, Int(b.height))),
      normalized,
      cbs,
      nil
    )
    App.shared.panelsByHandle[cefHandle] = self
    updateChrome()
  }

  func layout() {
    guard let root = window.contentView else { return }
    let b = root.bounds
    let h = Panel.barHeight
    bar.frame = NSRect(x: 0, y: b.height - h, width: b.width, height: h)
    backButton.frame = NSRect(x: 6, y: 4, width: 24, height: 22)
    forwardButton.frame = NSRect(x: 30, y: 4, width: 24, height: 22)
    reloadButton.frame = NSRect(x: 54, y: 4, width: 24, height: 22)
    devtoolsButton.frame = NSRect(x: max(90, b.width - 30), y: 4, width: 24, height: 22)
    urlField.frame = NSRect(x: 84, y: 4, width: max(40, b.width - 120), height: 22)
    browserContainer.frame = NSRect(x: 0, y: 0, width: b.width, height: max(0, b.height - h))
    if cefHandle > 0 {
      cef_bridge_resize_browser(cefHandle, Int32(browserContainer.bounds.width), Int32(browserContainer.bounds.height))
    }
  }

  func updateChrome() {
    backButton.isEnabled = canGoBack
    forwardButton.isEnabled = canGoForward
    if window.firstResponder != urlField.currentEditor() {
      urlField.stringValue = currentURL
    }
    let fallbackHost = URL(string: currentURL)?.host ?? ""
    let title = !currentTitle.isEmpty ? currentTitle : fallbackHost
    guard !title.isEmpty else { return }
    let label = String(title.prefix(80))
    if label != lastLabel {
      lastLabel = label
      Rex.setLabel(block: id, session: session, label)
    }
  }

  func info() -> [String: Any] {
    [
      "id": id,
      "session": session,
      "engine": "chromium-cef",
      "url": currentURL,
      "title": currentTitle,
      "loading": isLoading,
      "visible": visible,
      "error": orNull(lastError),
    ]
  }

  static func normalize(_ raw: String) -> URL? {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.isEmpty { return nil }
    if s.contains("://") || s.hasPrefix("about:") || s.hasPrefix("data:") { return URL(string: s) }
    if s.hasPrefix("localhost") || s.hasPrefix("127.") || s.hasPrefix("[::1]") || s.range(of: #"^\d+$"#, options: .regularExpression) != nil {
      let hostPort = s.range(of: #"^\d+$"#, options: .regularExpression) != nil ? "localhost:\(s)" : s
      return URL(string: "http://" + hostPort)
    }
    if !s.contains(" ") && s.contains(".") { return URL(string: "https://" + s) }
    let q = s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&+=?#"))) ?? s
    return URL(string: config.searchURL.replacingOccurrences(of: "%s", with: q))
  }

  func load(_ raw: String, done: ((String?) -> Void)? = nil) {
    guard let url = Panel.normalize(raw) else { done?("bad url"); return }
    lastError = nil
    isLoading = true
    if let done { loadWaiters.append(done) }
    cef_bridge_load_url(cefHandle, url.absoluteString)
  }

  func waitForLoad(_ done: @escaping (String?) -> Void) {
    if !isLoading { done(lastError); return }
    loadWaiters.append(done)
  }

  func finishWaiters(_ err: String?) {
    let w = loadWaiters
    loadWaiters = []
    w.forEach { $0(err) }
  }

  @objc func goBack() { cef_bridge_go_back(cefHandle) }
  @objc func goForward() { cef_bridge_go_forward(cefHandle) }
  @objc func reload() { cef_bridge_reload(cefHandle, false) }
  @objc func openDevTools() { cef_bridge_show_devtools(cefHandle) }
  @objc func submitURL() {
    load(urlField.stringValue)
    cef_bridge_set_focus(cefHandle, true)
  }

  func focusURL() {
    window.makeFirstResponder(urlField)
    urlField.currentEditor()?.selectAll(nil)
  }

  func focusContent() {
    cef_bridge_set_focus(cefHandle, true)
  }

  func close() {
    if closed { return }
    closed = true
    finishWaiters("closed")
    window.orderOut(nil)
    if cefHandle > 0 {
      cef_bridge_close_browser(cefHandle)
    } else {
      window.close()
    }
  }
}

// ---------------------------------------------------------------------------
// Rex Pane Synchronization Tracker (Engine-Agnostic)
// ---------------------------------------------------------------------------

struct RexWindow { let number: Int; let name: String; let bounds: CGRect }

final class Tracker {
  var views: [String: [String: Any]] = [:]
  var displayed: [String: Bool] = [:]
  var grids: [String: Rex.Grid] = [:]
  var windowSession: [Int: String] = [:]
  var pendingPair: (Int, String)?
  var focusedSession: String?
  var refreshing = Set<String>()
  var dirty = Set<String>()
  var eventsProcess: Process?
  var rexWasActive = false
  var insets = RexPrefs.read()

  func start() {
    Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in self?.tick() }
    Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
      self?.insets = RexPrefs.read()
      self?.learnWindows()
    }
    Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.refreshAll() }
    startEvents()
  }

  func stop() {
    if let p = eventsProcess, p.isRunning { p.terminate() }
    eventsProcess = nil
  }

  func startEvents() {
    guard !config.rexBin.isEmpty else { log("rex_bin empty; skipping rex events"); return }
    let p = Process()
    if config.rexBin.contains("/") {
      p.executableURL = URL(fileURLWithPath: config.rexBin)
      p.arguments = ["events", "--all", "--json"]
    } else {
      p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
      p.arguments = [config.rexBin, "events", "--all", "--json"]
    }
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    out.fileHandleForReading.readabilityHandler = { [weak self] h in
      let d = h.availableData
      if d.isEmpty {
        h.readabilityHandler = nil
        return
      }
      DispatchQueue.main.async { self?.refreshAll() }
    }
    p.terminationHandler = { [weak self] _ in
      out.fileHandleForReading.readabilityHandler = nil
      if App.shared.quitting { return }
      DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.startEvents() }
    }
    do { try p.run(); eventsProcess = p } catch {
      out.fileHandleForReading.readabilityHandler = nil
      log("events failed: \(error)")
    }
  }

  func refreshAll() {
    for s in Set(App.shared.panels.values.map(\.session)) { refresh(s) }
  }

  func refresh(_ session: String) {
    if refreshing.contains(session) { dirty.insert(session); return }
    refreshing.insert(session)
    let ids = App.shared.panels.values.filter { $0.session == session }.map(\.id)
    Rex.queue.async {
      let v = Rex.view(session)
      var shown: [String: Bool] = [:]
      var grids: [String: Rex.Grid] = [:]
      for id in ids {
        guard let sz = Rex.size(block: id, session: session) else { continue }
        shown[id] = sz.displayed
        if let g = sz.grid { grids[id] = g }
      }
      DispatchQueue.main.async {
        self.refreshing.remove(session)
        for (id, d) in shown { self.displayed[id] = d }
        for (id, g) in grids { self.grids[id] = g }
        if let v { self.views[session] = v; self.reconcile(session) }
        if self.dirty.remove(session) != nil { self.refresh(session) }
      }
    }
  }

  func reconcile(_ session: String) {
    guard let v = views[session] else { return }
    let ids = Set(Tracker.allBlockIDs(v))
    for p in App.shared.panels.values where p.session == session && !ids.contains(p.id) {
      App.shared.closePanel(p.id)
    }
  }

  static func allBlockIDs(_ v: [String: Any]) -> [String] {
    var out: [String] = []
    for w in v["windows"] as? [[String: Any]] ?? [] {
      for l in w["layers"] as? [[String: Any]] ?? [] {
        for b in l["blocks"] as? [[String: Any]] ?? [] { if let id = b["block_id"] as? String { out.append(id) } }
      }
    }
    return out
  }

  static func rexWindows() -> (rex: [RexWindow], order: [Int]) {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    var rex: [RexWindow] = []
    var order: [Int] = []
    for w in list {
      guard let n = w[kCGWindowNumber as String] as? Int else { continue }
      order.append(n)
      let owner = w[kCGWindowOwnerName as String] as? String ?? ""
      let layer = w[kCGWindowLayer as String] as? Int ?? 0
      guard layer == 0, owner == "Rex" || owner.hasPrefix("Rex ") else { continue }
      guard let bd = w[kCGWindowBounds as String] as? NSDictionary,
            let r = CGRect(dictionaryRepresentation: bd), r.width > 200, r.height > 200 else { continue }
      rex.append(RexWindow(number: n, name: w[kCGWindowName as String] as? String ?? "", bounds: r))
    }
    return (rex, order)
  }

  static func placement(of id: String, in view: [String: Any]) -> (rect: CGRect, floating: Bool)? {
    guard let active = view["active_window_id"] as? String,
          let windows = view["windows"] as? [[String: Any]],
          let win = windows.first(where: { w in
            (w["layers"] as? [[String: Any]] ?? []).contains { l in
              (l["blocks"] as? [[String: Any]] ?? []).contains { $0["block_id"] as? String == id }
            }
          }),
          win["window_id"] as? String == active else { return nil }
    if let z = win["zoomed_block_id"] as? String, !z.isEmpty {
      return z == id ? (CGRect(x: 0, y: 0, width: 1, height: 1), false) : nil
    }
    for l in win["layers"] as? [[String: Any]] ?? [] {
      if let r = find(id, in: l["layout"]) {
        if l["kind"] as? String == "tiled" { return (r, false) }
        if (l["state"] as? String) == "minimized" { return nil }
        return (r, true)
      }
    }
    return nil
  }

  static func rect(_ any: Any?) -> CGRect? {
    guard let a = any as? [NSNumber], a.count == 4 else { return nil }
    return CGRect(x: a[0].doubleValue, y: a[1].doubleValue, width: a[2].doubleValue, height: a[3].doubleValue)
  }

  static func find(_ id: String, in node: Any?) -> CGRect? {
    if let d = node as? [String: Any] {
      if d["block_id"] as? String == id { return rect(d["rect"]) }
      for (_, v) in d { if let r = find(id, in: v) { return r } }
    } else if let a = node as? [Any] {
      for v in a { if let r = find(id, in: v) { return r } }
    }
    return nil
  }

  static func focused(in view: [String: Any]) -> String? {
    guard let active = view["active_window_id"] as? String,
          let w = (view["windows"] as? [[String: Any]])?.first(where: { $0["window_id"] as? String == active }) else { return nil }
    return w["focused_block_id"] as? String
  }

  func tick() {
    let panels = App.shared.panels.values
    if panels.isEmpty { return }
    let (rexWins, order) = Tracker.rexWindows()
    let rexActive = NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.hasPrefix("com.superlogical.rex") == true
    let primaryHeight = NSScreen.screens.first?.frame.height ?? 0

    for p in panels {
      guard displayed[p.id] == true, let v = views[p.session], let place = Tracker.placement(of: p.id, in: v) else { hide(p); continue }
      let ins = insets
      let frac = place.rect
      guard let rw = window(for: p, place, v, rexWins, primaryHeight) else { hide(p); continue }

      let key = "\(frac) \(place.floating) \(ins) \(rw.number)"
      if key != p.layoutKey {
        p.layoutKey = key
        p.settleUntil = Date().addingTimeInterval(0.35)
        if p.window.isKeyWindow { p.pendingFocus = true }
      }
      if Date() < p.settleUntil { hide(p); continue }
      let (body, radius) = Tracker.body(frac, floating: place.floating, in: rw.bounds, ins)
      if let l = p.window.contentView?.layer, l.cornerRadius != CGFloat(radius) { l.cornerRadius = CGFloat(radius) }
      guard body.width > 20, body.height > 20 else { hide(p); continue }
      let x0 = (body.minX).rounded(.up), x1 = (body.maxX).rounded(.down)
      let y0 = (body.minY).rounded(.up), y1 = (body.maxY).rounded(.down)
      let ns = NSRect(x: x0, y: primaryHeight - y1, width: x1 - x0, height: y1 - y0)
      if ns != p.lastFrame { p.window.setFrame(ns, display: true); p.lastFrame = ns; p.layout() }

      let mine = p.window.windowNumber
      let iMine = order.firstIndex(of: mine), iRex = order.firstIndex(of: rw.number)
      let ours = Set(App.shared.panels.values.map { $0.window.windowNumber })
      var stacked = false
      if let iMine, let iRex, iMine < iRex {
        stacked = order[(iMine + 1)..<iRex].allSatisfy { ours.contains($0) }
      }
      if !p.visible || !stacked { p.window.order(.above, relativeTo: rw.number) }
      p.visible = true
      if p.pendingFocus {
        p.pendingFocus = false
        App.shared.focus(p)
      }

      let isFocused = Tracker.focused(in: v) == p.id
      if isFocused && !p.focusedInRex && rexActive {
        App.shared.focus(p)
      }
      p.focusedInRex = isFocused
    }
    rexWasActive = rexActive
  }

  func learnWindows() {
    let wins = Tracker.rexWindows().rex
    let live = Set(wins.map(\.number))
    windowSession = windowSession.filter { live.contains($0.key) }
    focusedSession = (RexPrefs.value("lastFocusedSession") as? Data)
      .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["sessionID"] as? String
    let rexActive = NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.hasPrefix("com.superlogical.rex") == true
    guard rexActive, let front = wins.first, let session = focusedSession else { pendingPair = nil; return }
    if let p = pendingPair, p.0 == front.number, p.1 == session {
      windowSession = windowSession.filter { $0.value != session }
      windowSession[front.number] = session
    }
    pendingPair = (front.number, session)
  }

  func window(for p: Panel, _ place: (rect: CGRect, floating: Bool), _ v: [String: Any], _ rexWins: [RexWindow], _ primaryHeight: CGFloat) -> RexWindow? {
    let label = v["label"] as? String ?? ""
    if let w = rexWins.first(where: { !$0.name.isEmpty && ($0.name == label || $0.name.hasSuffix(" - \(label)")) }) { return w }
    if let w = rexWins.first(where: { windowSession[$0.number] == p.session }) { return w }
    guard p.session == focusedSession else { return nil }
    let free = rexWins.filter { windowSession[$0.number] == nil }
    if free.count == 1 { return free[0] }
    guard free.count > 1, let g = grids[p.id] else { return nil }
    let ranked = free.map { ($0, score($0)) }.sorted { $0.1 < $1.1 }
    return ranked[1].1 - ranked[0].1 > 2 ? ranked[0].0 : nil
    func score(_ w: RexWindow) -> Double {
      let body = Tracker.body(place.rect, floating: place.floating, in: w.bounds, insets).body
      let s = Tracker.scale(at: w.bounds, primaryHeight: primaryHeight)
      return abs(body.width - g.columns * g.cellWidth / s) + abs(body.height - g.rows * g.cellHeight / s)
    }
  }

  static func body(_ frac: CGRect, floating: Bool, in b: CGRect, _ ins: Insets) -> (body: CGRect, radius: Double) {
    let area = floating
      ? CGRect(x: b.minX + ins.floatLeft, y: b.minY + ins.floatTop,
               width: b.width - ins.floatLeft - ins.floatRight, height: b.height - ins.floatTop)
      : CGRect(x: b.minX + ins.left, y: b.minY + ins.top,
               width: b.width - ins.left - ins.right, height: b.height - ins.top - ins.bottom)
    var card = CGRect(x: area.minX + frac.minX * area.width, y: area.minY + frac.minY * area.height,
                      width: frac.width * area.width, height: frac.height * area.height)
    var header = ins.header, radius = ins.radius
    if floating {
      card = card.insetBy(dx: 2, dy: 2)
      header = ins.floatHeader; radius = 10
    } else {
      let g = ins.gap / 2, eps = 0.001
      if frac.minX > eps { card.origin.x += g; card.size.width -= g }
      if frac.maxX < 1 - eps { card.size.width -= g }
      if frac.minY > eps { card.origin.y += g; card.size.height -= g }
      if frac.maxY < 1 - eps { card.size.height -= g }
    }
    return (CGRect(x: card.minX, y: card.minY + header, width: card.width, height: card.height - header), radius)
  }

  static func scale(at r: CGRect, primaryHeight: CGFloat) -> Double {
    let center = NSPoint(x: r.midX, y: primaryHeight - r.midY)
    return Double(NSScreen.screens.first { $0.frame.contains(center) }?.backingScaleFactor ?? 2)
  }

  func hide(_ p: Panel) {
    if p.visible { p.window.orderOut(nil); p.visible = false }
  }
}

// ---------------------------------------------------------------------------
// Authenticated Localhost HTTP Control Server (127.0.0.1 only)
// ---------------------------------------------------------------------------

final class Server {
  var listener: NWListener!

  static func refuse(method: String, path: String, headers: [String: String]) -> (Int, String)? {
    if headers["origin"] != nil || headers["sec-fetch-site"] != nil || headers["sec-fetch-mode"] != nil {
      return (403, "rexchrome doesn't accept requests from web pages")
    }
    let host = headers["host"] ?? ""
    guard host == "127.0.0.1:\(config.port)" || host == "localhost:\(config.port)" else {
      return (403, "rexchrome only accepts requests to 127.0.0.1:\(config.port)")
    }
    guard method == "POST" else { return (405, "use POST") }
    let route = path.split(separator: "?").first.map(String.init) ?? path
    if route == "/health" { return nil }
    guard Auth.matches(headers["x-rexchrome-token"]) else {
      return (401, "missing or wrong token; send ~/.rexchrome/token in x-rexchrome-token")
    }
    return nil
  }

  func start() {
    do {
      let params = NWParameters.tcp
      params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(config.port))!)
      params.allowLocalEndpointReuse = true
      listener = try NWListener(using: params)
    } catch { log("listen failed: \(error)"); cef_bridge_request_quit(); return }
    listener.newConnectionHandler = { conn in
      conn.start(queue: .main)
      self.read(conn, Data())
    }
    listener.stateUpdateHandler = { st in
      if case .failed(let e) = st { log("listener failed: \(e)"); cef_bridge_request_quit() }
    }
    listener.start(queue: .main)
  }

  func stop() {
    listener?.cancel()
  }

  func read(_ conn: NWConnection, _ sofar: Data) {
    conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 22) { data, _, done, _ in
      var buf = sofar
      if let data { buf.append(data) }
      guard let split = buf.range(of: Data("\r\n\r\n".utf8)) else {
        return done ? conn.cancel() : self.read(conn, buf)
      }
      let head = String(decoding: buf[..<split.lowerBound], as: UTF8.self)
      let lines = head.split(separator: "\r\n")
      var headers: [String: String] = [:]
      for line in lines.dropFirst() {
        guard let c = line.firstIndex(of: ":") else { continue }
        headers[line[..<c].lowercased()] = line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)
      }
      let length = Int(headers["content-length"] ?? "") ?? 0
      let body = buf[split.upperBound...]
      if body.count < length && !done { return self.read(conn, buf) }
      let request = lines.first?.split(separator: " ") ?? []
      let method = request.first.map(String.init) ?? ""
      let path = request.dropFirst().first.map(String.init) ?? "/"
      let respond = { (status: Int, out: Any) in
        let bytes = (try? JSONSerialization.data(withJSONObject: out, options: [.fragmentsAllowed])) ?? Data("{}".utf8)
        let top = "HTTP/1.1 \(status) X\r\ncontent-type: application/json\r\ncontent-length: \(bytes.count)\r\nconnection: close\r\n\r\n"
        conn.send(content: Data(top.utf8) + bytes, completion: .contentProcessed { _ in conn.cancel() })
      }
      if let refusal = Server.refuse(method: method, path: path, headers: headers) { return respond(refusal.0, ["error": refusal.1]) }
      let input = (try? JSONSerialization.jsonObject(with: Data(body))) as? [String: Any] ?? [:]
      App.shared.handle(path: path, input: input, reply: respond)
    }
  }
}

// ---------------------------------------------------------------------------
// Page JS Snippets (Executed via In-Process CDP Runtime.evaluate)
// ---------------------------------------------------------------------------

enum JS {
  static func jsonLiteral(_ value: Any) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
          let str = String(data: data, encoding: .utf8) else { return "null" }
    return str
  }

  static func call(_ body: String, args: [String: Any]) -> String {
    "(async (args) => { \(body) })(\(jsonLiteral(args)))"
  }

  static let snapshot = #"""
  const max = args.max || 400;
  const sel = 'a[href],button,input,textarea,select,summary,[role=button],[role=link],[role=checkbox],[role=tab],[role=menuitem],[role=option],[role=switch],[contenteditable=""],[contenteditable=true],[onclick],[tabindex]:not([tabindex="-1"])';
  const vis = el => { const r = el.getBoundingClientRect(); const s = getComputedStyle(el);
    return r.width > 0 && r.height > 0 && s.visibility !== 'hidden' && s.display !== 'none'; };
  const name = el => (el.getAttribute('aria-label') || el.labels?.[0]?.innerText || el.innerText || el.value ||
    el.getAttribute('placeholder') || el.getAttribute('title') || el.getAttribute('alt') || el.getAttribute('name') || '')
    .replace(/\s+/g, ' ').trim().slice(0, 80);
  document.querySelectorAll('[data-rexchrome-ref]').forEach(e => e.removeAttribute('data-rexchrome-ref'));
  const lines = []; let n = 0;
  for (const el of document.querySelectorAll(sel)) {
    if (n >= max || !vis(el)) continue;
    const ref = 'e' + (++n); el.setAttribute('data-rexchrome-ref', ref);
    const tag = el.tagName.toLowerCase();
    const role = el.getAttribute('role') || (tag === 'a' ? 'link' : tag === 'input' ? (el.type || 'text') : tag);
    let extra = '';
    if (tag === 'a') extra = ' -> ' + el.getAttribute('href');
    if ('checked' in el && (el.type === 'checkbox' || el.type === 'radio')) extra += el.checked ? ' [checked]' : ' [ ]';
    if ((tag === 'textarea' || (tag === 'input' && !['checkbox','radio','password','hidden','submit','button'].includes(el.type))) && el.value) extra += ' value=' + JSON.stringify(el.value.slice(0, 60));
    if (el.disabled) extra += ' [disabled]';
    lines.push(`[${ref}] ${role} "${name(el)}"${extra}`);
  }
  const text = (document.body?.innerText || '').replace(/\n{3,}/g, '\n\n').slice(0, args.textMax || 6000);
  return { url: location.href, title: document.title, elements: lines.join('\n'), text };
  """#

  static let resolve = #"""
  const t = args.target;
  const el = /^@?e\d+$/.test(t) ? document.querySelector(`[data-rexchrome-ref="${t.replace('@','')}"]`) : document.querySelector(t);
  if (!el) return { error: 'no element for ' + t + ' (run snapshot first for e-refs)' };
  el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
  const r = el.getBoundingClientRect();
  return { x: r.left + r.width / 2, y: r.top + r.height / 2, tag: el.tagName.toLowerCase() };
  """#

  static let focusForType = #"""
  const t = args.target;
  const el = t ? (/^@?e\d+$/.test(t) ? document.querySelector(`[data-rexchrome-ref="${t.replace('@','')}"]`) : document.querySelector(t)) : document.activeElement;
  if (!el) return { error: 'no element for ' + t };
  el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
  el.focus();
  if (args.clear) {
    if (el.isContentEditable) {
      const range = document.createRange(); range.selectNodeContents(el);
      const sel = window.getSelection(); sel.removeAllRanges(); sel.addRange(range);
      document.execCommand('delete');
    } else if ('value' in el) {
      const proto = el instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype : el instanceof HTMLSelectElement ? HTMLSelectElement.prototype : HTMLInputElement.prototype;
      const set = Object.getOwnPropertyDescriptor(proto, 'value')?.set;
      if (set) set.call(el, ''); else el.value = '';
      el.dispatchEvent(new Event('input', { bubbles: true }));
    }
  }
  const r = el.getBoundingClientRect();
  return { ok: true, x: r.left + r.width / 2, y: r.top + r.height / 2 };
  """#

  static let exists = #"""
  if (args.selector) return !!document.querySelector(args.selector);
  if (args.text) return (document.body?.innerText || '').includes(args.text);
  return document.readyState === 'complete';
  """#

  static func evalExpression(_ code: String, asExpression: Bool) -> String {
    let body = asExpression ? "return (\n\(code)\n);" : code
    return "(async () => { const __v = await (async () => { \(body) })(); try { return JSON.parse(JSON.stringify(__v === undefined ? null : __v)); } catch (e) { return String(__v); } })()"
  }
}

// ---------------------------------------------------------------------------
// Main Application Coordinator
// ---------------------------------------------------------------------------

final class App: NSObject, NSApplicationDelegate {
  static let shared = App()
  var panels: [String: Panel] = [:]
  var panelsByHandle: [Int64: Panel] = [:]
  var cdpCallbacks: [Int: (Bool, String) -> Void] = [:]
  var nextCdpReqId = 1
  let tracker = Tracker()
  let server = Server()
  var quitting = false
  var sigintSource: DispatchSourceSignal?
  var sigtermSource: DispatchSourceSignal?

  static func makeCEFCallbacks() -> CefBridgeCallbacks {
    var cbs = CefBridgeCallbacks()
    cbs.on_created = { handle, _ in
      guard let p = App.shared.panelsByHandle[handle] else { return }
      log("pane \(p.id.suffix(6)) CEF browser created (handle=\(handle))")
      p.layout()
    }
    cbs.on_loading_state = { handle, isLoading, canGoBack, canGoForward, _ in
      guard let p = App.shared.panelsByHandle[handle] else { return }
      p.isLoading = isLoading
      p.canGoBack = canGoBack
      p.canGoForward = canGoForward
      p.updateChrome()
      if !isLoading { p.finishWaiters(p.lastError) }
    }
    cbs.on_load_end = { handle, status, _ in
      guard let p = App.shared.panelsByHandle[handle] else { return }
      log("pane \(p.id.suffix(6)) load end status=\(status) url=\(p.currentURL)")
      p.lastError = nil
      p.isLoading = false
      p.finishWaiters(nil)
      p.updateChrome()
    }
    cbs.on_load_error = { handle, _, errText, _, _ in
      guard let p = App.shared.panelsByHandle[handle] else { return }
      let msg = errText.map { String(cString: $0) } ?? "navigation failed"
      p.lastError = msg
      p.isLoading = false
      p.finishWaiters(msg)
    }
    cbs.on_address_change = { handle, urlPtr, _ in
      guard let p = App.shared.panelsByHandle[handle], let urlPtr else { return }
      p.currentURL = String(cString: urlPtr)
      p.updateChrome()
    }
    cbs.on_title_change = { handle, titlePtr, _ in
      guard let p = App.shared.panelsByHandle[handle], let titlePtr else { return }
      p.currentTitle = String(cString: titlePtr)
      p.updateChrome()
    }
    cbs.on_before_close = { handle, _ in
      if let p = App.shared.panelsByHandle.removeValue(forKey: handle) {
        p.window.orderOut(nil)
        p.window.close()
        App.shared.panels.removeValue(forKey: p.id)
      }
    }
    cbs.on_got_focus = { handle, _ in
      guard let p = App.shared.panelsByHandle[handle] else { return }
      p.lastActive = Date()
      Rex.async(["focus", "-s", p.session, p.id])
    }
    cbs.on_open_url_in_pane = { handle, urlPtr, _ in
      guard let p = App.shared.panelsByHandle[handle], let urlPtr else { return }
      let url = String(cString: urlPtr)
      App.shared.openPane(beside: p.id, session: p.session, url: url)
    }
    return cbs
  }

  func startServices() {
    try? FileManager.default.createDirectory(at: Config.dir, withIntermediateDirectories: true)
    _ = Auth.token
    Rex.checkVersion()
    if let e = config.configError { log(e) }
    buildMenu()
    server.start()
    tracker.start()
    NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in self?.key(e) == true ? nil : e }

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

    let ver = String(cString: cef_bridge_version_string())
    let cdpMsg = config.cdpPort > 0 ? ", cdp=127.0.0.1:\(config.cdpPort)" : ", cdp=in-process"
    log("ready (\(ver)) listening on 127.0.0.1:\(config.port)\(cdpMsg)")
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

  var keyPanel: Panel? { panels.values.first { $0.window.isKeyWindow } }

  func key(_ e: NSEvent) -> Bool {
    guard let p = keyPanel else { return false }
    let m = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
    let c = e.charactersIgnoringModifiers?.lowercased() ?? ""
    if m == .command {
      switch c {
      case "l": p.focusURL(); return true
      case "r": cef_bridge_reload(p.cefHandle, false); return true
      case "[": cef_bridge_go_back(p.cefHandle); return true
      case "]": cef_bridge_go_forward(p.cefHandle); return true
      case "=", "+": cef_bridge_set_zoom_level(p.cefHandle, min(5.0, cef_bridge_get_zoom_level(p.cefHandle) + 0.5)); return true
      case "-": cef_bridge_set_zoom_level(p.cefHandle, max(-5.0, cef_bridge_get_zoom_level(p.cefHandle) - 0.5)); return true
      case "0": cef_bridge_set_zoom_level(p.cefHandle, 0.0); return true
      case "w": Rex.async(["block", "close", p.id]); return true
      default: break
      }
    }
    if m == [.command, .shift], c == "r" { cef_bridge_reload(p.cefHandle, true); return true }
    if m == [.command, .option], c == "i" { cef_bridge_show_devtools(p.cefHandle); return true }
    if m == [.command, .shift], c == "b" { openPane(beside: p.id, session: p.session, url: ""); return true }
    if m == [.control, .option] || m == [.control, .option, .function] || m == [.control, .option, .numericPad, .function] {
      let dir: String? = [123: "left", 124: "right", 125: "down", 126: "up"][Int(e.keyCode)]
      if let dir { returnToRex(p, focus: dir); return true }
    }
    if m == [.control, .option], c == "`" { returnToRex(p, focus: nil); return true }
    return false
  }

  func returnToRex(_ p: Panel, focus dir: String?) {
    p.focusedInRex = true
    activateRex()
    if let dir { Rex.async(["focus", "-s", p.session, "-b", p.id, dir]) }
  }

  func activateRex() {
    _ = NSRunningApplication.runningApplications(withBundleIdentifier: "com.superlogical.rex").first?.activate()
      ?? NSWorkspace.shared.runningApplications.first { $0.localizedName?.hasPrefix("Rex") == true && $0.activationPolicy == .regular }?.activate()
  }

  func focus(_ p: Panel) {
    p.lastActive = Date()
    guard p.visible else { p.pendingFocus = true; return }
    NSApp.activate(ignoringOtherApps: true)
    p.window.makeKey()
    p.focusContent()
    if p.focusURLWhenShown { p.focusURLWhenShown = false; p.focusURL() }
  }

  func closePanel(_ id: String) {
    guard let p = panels.removeValue(forKey: id) else { return }
    p.close()
  }

  func openPane(beside id: String, session: String, url: String) {
    let pane = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/rexchrome-pane").path
    Rex.async(["split", "-s", session, "-b", id, "--split=right", "--shell=none", "--label", "chromium",
               "--", "env", "REXCHROME_FOCUS=true", pane, url])
  }

  func resolve(_ raw: Any?) -> Panel? {
    let s = (raw as? String) ?? ""
    if s.isEmpty { return panels.values.max { $0.lastActive < $1.lastActive } }
    if let p = panels[s] { return p }
    let m = panels.values.filter { $0.id.hasSuffix(s) || $0.lastLabel.localizedCaseInsensitiveContains(s) }
    return m.count == 1 ? m[0] : nil
  }

  // -------------------------------------------------------------------------
  // In-Process CDP Bridge Helpers (Works ON-SCREEN and OFF-SCREEN)
  // -------------------------------------------------------------------------

  func sendCDP(_ p: Panel, method: String, params: [String: Any]? = nil, _ done: @escaping (Bool, [String: Any]) -> Void) {
    let paramsStr: String
    if let params, let d = try? JSONSerialization.data(withJSONObject: params), let s = String(data: d, encoding: .utf8) {
      paramsStr = s
    } else {
      paramsStr = ""
    }
    let reqId = nextCdpReqId
    nextCdpReqId += 1
    cdpCallbacks[reqId] = { success, jsonStr in
      let obj = (try? JSONSerialization.jsonObject(with: Data(jsonStr.utf8))) as? [String: Any] ?? [:]
      done(success, obj)
    }
    let ok = cef_bridge_send_cdp(
      p.cefHandle,
      method,
      paramsStr.isEmpty ? nil : paramsStr,
      { success, resultPtr, ctx in
        let id = Int(bitPattern: ctx)
        guard let cb = App.shared.cdpCallbacks.removeValue(forKey: id) else { return }
        let jsonStr = resultPtr.map { String(cString: $0) } ?? "{}"
        cb(success, jsonStr)
      },
      UnsafeMutableRawPointer(bitPattern: reqId)
    )
    if ok == 0 {
      cdpCallbacks.removeValue(forKey: reqId)
      done(false, ["message": "browser not ready for CDP method \(method)"])
    }
  }

  func evalJS(_ p: Panel, expression: String, _ done: @escaping (Any?, String?) -> Void) {
    sendCDP(p, method: "Runtime.evaluate", params: [
      "expression": expression,
      "awaitPromise": true,
      "returnByValue": true,
    ]) { success, obj in
      guard success else {
        done(nil, (obj["message"] as? String) ?? "CDP Runtime.evaluate failed")
        return
      }
      if let ex = obj["exceptionDetails"] as? [String: Any] {
        let desc = (ex["exception"] as? [String: Any])?["description"] as? String
          ?? (ex["text"] as? String) ?? "JavaScript exception"
        done(nil, desc)
        return
      }
      let res = obj["result"] as? [String: Any] ?? [:]
      done(res["value"], nil)
    }
  }

  func cdpClick(_ p: Panel, x: Double, y: Double, _ done: @escaping (String?) -> Void) {
    let base: [String: Any] = ["x": x, "y": y, "button": "left", "clickCount": 1]
    sendCDP(p, method: "Input.dispatchMouseEvent", params: ["type": "mouseMoved", "x": x, "y": y]) { _, _ in
      var down = base; down["type"] = "mousePressed"
      self.sendCDP(p, method: "Input.dispatchMouseEvent", params: down) { ok1, err1 in
        guard ok1 else { done((err1["message"] as? String) ?? "mousePressed failed"); return }
        var up = base; up["type"] = "mouseReleased"
        self.sendCDP(p, method: "Input.dispatchMouseEvent", params: up) { ok2, err2 in
          done(ok2 ? nil : ((err2["message"] as? String) ?? "mouseReleased failed"))
        }
      }
    }
  }

  func cdpKey(_ p: Panel, name: String, _ done: @escaping (String?) -> Void) {
    let map: [String: (String, String, Int, String)] = [
      "enter": ("Enter", "Enter", 13, "\r"),
      "return": ("Enter", "Enter", 13, "\r"),
      "tab": ("Tab", "Tab", 9, "\t"),
      "escape": ("Escape", "Escape", 27, ""),
      "esc": ("Escape", "Escape", 27, ""),
      "backspace": ("Backspace", "Backspace", 8, ""),
      "delete": ("Delete", "Delete", 46, ""),
      "space": (" ", "Space", 32, " "),
      "up": ("ArrowUp", "ArrowUp", 38, ""),
      "down": ("ArrowDown", "ArrowDown", 40, ""),
      "left": ("ArrowLeft", "ArrowLeft", 37, ""),
      "right": ("ArrowRight", "ArrowRight", 39, ""),
      "home": ("Home", "Home", 36, ""),
      "end": ("End", "End", 35, ""),
      "pageup": ("PageUp", "PageUp", 33, ""),
      "pagedown": ("PageDown", "PageDown", 34, ""),
    ]
    let keyInfo: (String, String, Int, String)
    if let found = map[name.lowercased()] {
      keyInfo = found
    } else if name.count == 1, let scalar = name.unicodeScalars.first {
      keyInfo = (name, "", Int(scalar.value), name)
    } else {
      done("unknown key \(name)")
      return
    }
    var down: [String: Any] = [
      "type": "keyDown",
      "key": keyInfo.0,
      "windowsVirtualKeyCode": keyInfo.2,
      "nativeVirtualKeyCode": keyInfo.2,
    ]
    if !keyInfo.1.isEmpty { down["code"] = keyInfo.1 }
    if !keyInfo.3.isEmpty { down["text"] = keyInfo.3; down["unmodifiedText"] = keyInfo.3 }
    sendCDP(p, method: "Input.dispatchKeyEvent", params: down) { ok1, err1 in
      guard ok1 else { done((err1["message"] as? String) ?? "keyDown failed"); return }
      var up: [String: Any] = [
        "type": "keyUp",
        "key": keyInfo.0,
        "windowsVirtualKeyCode": keyInfo.2,
        "nativeVirtualKeyCode": keyInfo.2,
      ]
      if !keyInfo.1.isEmpty { up["code"] = keyInfo.1 }
      self.sendCDP(p, method: "Input.dispatchKeyEvent", params: up) { ok2, err2 in
        done(ok2 ? nil : ((err2["message"] as? String) ?? "keyUp failed"))
      }
    }
  }

  // -------------------------------------------------------------------------
  // HTTP Route Handling
  // -------------------------------------------------------------------------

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
        "engine": "chromium-cef",
        "cef_version": String(cString: cef_bridge_version_string()),
        "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0",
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
      guard let id = input["id"] as? String, let session = input["session"] as? String else { return fail("id and session required") }
      if let p = panels[id] { return ok(p.info()) }
      let url = input["url"] as? String ?? ""
      let p = Panel(id: id, session: session, initialURL: url)
      panels[id] = p
      tracker.refresh(session)
      log("pane \(id.suffix(6)) registered (url=\(url.isEmpty ? "blank" : url))")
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
      return fail(panels.isEmpty ? "no chromium panes; open one with `rexchrome open URL`" : "no single pane matches \(input["id"] ?? "")")
    }
    if route != "/info" { p.lastActive = Date() }

    switch route {
    case "/info":
      ok(p.info())
    case "/loaded":
      var replied = false
      let timeout = (input["timeout"] as? NSNumber)?.doubleValue ?? 30
      DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
        if !replied { replied = true; reply(408, ["error": "page still loading after \(Int(timeout))s", "url": p.currentURL]) }
      }
      p.waitForLoad { err in
        guard !replied else { return }
        replied = true
        err == nil ? ok(p.info()) : reply(502, ["error": err!, "url": p.currentURL])
      }
    case "/nav", "/open":
      guard let url = input["url"] as? String else { return fail("url required") }
      p.load(url) { err in
        err == nil ? ok(p.info()) : reply(502, ["error": err!, "url": url])
      }
    case "/back":
      cef_bridge_go_back(p.cefHandle)
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { p.waitForLoad { _ in ok(p.info()) } }
    case "/forward":
      cef_bridge_go_forward(p.cefHandle)
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { p.waitForLoad { _ in ok(p.info()) } }
    case "/reload":
      cef_bridge_reload(p.cefHandle, input["ignore_cache"] as? Bool ?? false)
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { p.waitForLoad { _ in ok(p.info()) } }
    case "/focus":
      focus(p)
      ok(p.info())
    case "/devtools":
      cef_bridge_show_devtools(p.cefHandle)
      ok(["ok": true, "id": p.id])
    case "/cdp":
      if let method = input["method"] as? String, !method.isEmpty {
        let params = input["params"] as? [String: Any]
        sendCDP(p, method: method, params: params) { success, obj in
          success ? ok(["ok": true, "result": obj]) : fail((obj["message"] as? String) ?? "CDP error")
        }
      } else {
        var out: [String: Any] = [
          "id": p.id,
          "url": p.currentURL,
          "in_process_cdp": true,
          "cdp_port": config.cdpPort,
        ]
        if config.cdpPort > 0 {
          out["http_url"] = "http://127.0.0.1:\(config.cdpPort)"
          if let listURL = URL(string: "http://127.0.0.1:\(config.cdpPort)/json/list"),
             let data = try? Data(contentsOf: listURL),
             let targets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            if let m = targets.first(where: { ($0["url"] as? String) == p.currentURL }) ?? targets.first {
              out["target_id"] = m["id"] ?? ""
              out["ws_url"] = m["webSocketDebuggerUrl"] ?? ""
            }
          }
        }
        ok(out)
      }
    case "/eval":
      let code = input["js"] as? String ?? ""
      evalJS(p, expression: JS.evalExpression(code, asExpression: true)) { v, e in
        guard let e else { return ok(["value": v ?? NSNull()]) }
        if !e.contains("SyntaxError") && !e.contains("Unexpected") { return fail(e) }
        self.evalJS(p, expression: JS.evalExpression(code, asExpression: false)) { v2, e2 in
          e2 == nil ? ok(["value": v2 ?? NSNull()]) : fail(e2!)
        }
      }
    case "/snapshot":
      let args: [String: Any] = ["max": input["max"] ?? 400, "textMax": input["text_max"] ?? 6000]
      evalJS(p, expression: JS.call(JS.snapshot, args: args)) { v, e in
        if let e { return fail(e) }
        guard let d = v as? [String: Any] else { return fail("snapshot returned no object") }
        ok(d)
      }
    case "/click":
      evalJS(p, expression: JS.call(JS.resolve, args: ["target": input["target"] as? String ?? ""])) { v, e in
        guard e == nil, let d = v as? [String: Any] else { return fail(e ?? "resolve failed") }
        if let err = d["error"] as? String { return fail(err) }
        let x = (d["x"] as? NSNumber)?.doubleValue ?? 0
        let y = (d["y"] as? NSNumber)?.doubleValue ?? 0
        self.cdpClick(p, x: x, y: y) { cerr in
          if let cerr { return fail(cerr) }
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { p.waitForLoad { _ in ok(p.info()) } }
        }
      }
    case "/type":
      let target = input["target"] as? String ?? ""
      let text = input["text"] as? String ?? ""
      let clear = input["clear"] as? Bool ?? false
      let submit = input["submit"] as? Bool ?? false
      evalJS(p, expression: JS.call(JS.focusForType, args: ["target": target, "clear": clear])) { v, e in
        guard e == nil, let d = v as? [String: Any] else { return fail(e ?? "focus failed") }
        if let err = d["error"] as? String { return fail(err) }
        self.sendCDP(p, method: "Input.insertText", params: ["text": text]) { okIns, errIns in
          guard okIns else { return fail((errIns["message"] as? String) ?? "Input.insertText failed") }
          if submit {
            self.cdpKey(p, name: "enter") { _ in
              DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { p.waitForLoad { _ in ok(p.info()) } }
            }
          } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { p.waitForLoad { _ in ok(p.info()) } }
          }
        }
      }
    case "/press":
      guard let k = input["key"] as? String else { return fail("key required") }
      cdpKey(p, name: k) { err in
        err == nil ? ok(["pressed": k]) : fail(err!)
      }
    case "/shot":
      let path = (input["path"] as? String) ?? NSTemporaryDirectory() + "rexchrome-\(p.id.suffix(6))-\(Int(Date().timeIntervalSince1970)).png"
      guard path.lowercased().hasSuffix(".png") else { return fail("screenshot path must end in .png") }
      sendCDP(p, method: "Page.captureScreenshot", params: ["format": "png"]) { success, obj in
        guard success, let b64 = obj["data"] as? String, let png = Data(base64Encoded: b64) else {
          return fail((obj["message"] as? String) ?? "Page.captureScreenshot failed")
        }
        do {
          try png.write(to: URL(fileURLWithPath: path))
          ok(["path": path, "bytes": png.count])
        } catch {
          fail(error.localizedDescription)
        }
      }
    case "/wait":
      let deadline = Date().addingTimeInterval((input["timeout"] as? NSNumber)?.doubleValue ?? 15)
      let args: [String: Any] = ["selector": input["selector"] as? String ?? "", "text": input["text"] as? String ?? ""]
      func poll() {
        self.evalJS(p, expression: JS.call(JS.exists, args: args)) { v, _ in
          if v as? Bool == true { return ok(p.info()) }
          if Date() > deadline { return reply(408, ["error": "timed out"]) }
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: poll)
        }
      }
      p.waitForLoad { err in
        if let err { return reply(502, ["error": err, "url": p.currentURL]) }
        poll()
      }
    default:
      reply(404, ["error": "unknown route \(route)"])
    }
  }
}

// ---------------------------------------------------------------------------
// Entry Point
// ---------------------------------------------------------------------------

cef_bridge_prepare_application()
let nsApp = NSApplication.shared
nsApp.delegate = App.shared
nsApp.setActivationPolicy(.accessory)

try? FileManager.default.createDirectory(at: Config.profileDir, withIntermediateDirectories: true)

let initOk = Config.profileDir.path.withCString { cachePath in
  cef_bridge_init(
    CommandLine.argc,
    CommandLine.unsafeArgv,
    cachePath,
    Int32(config.cdpPort),
    { App.shared.startServices() },
    {
      App.shared.quitting = true
      App.shared.server.stop()
      App.shared.tracker.stop()
    }
  )
}

if initOk == 0 {
  log("CEF initialization failed")
  exit(1)
}

cef_bridge_run_message_loop()
cef_bridge_shutdown()
