import AppKit
import CoreGraphics

struct RexWindow: Equatable {
  let number: Int
  let name: String
  let bounds: CGRect
}

// Engine-agnostic Rex pane synchronization tracker.
// Uses adaptive polling: 60 Hz burst during window movement, Rex events, app/Space
// switches, and layout settling; drops to 2 Hz when steady to minimize idle CPU.
final class Tracker {
  weak var host: TrackerHost?

  var views: [String: [String: Any]] = [:]
  var displayed: [String: Bool] = [:]
  var grids: [String: Rex.Grid] = [:]
  var windowSession: [Int: String] = [:]
  var pendingPair: (Int, String)?
  var focusedSession: String?
  var refreshing = Set<String>()
  var dirty = Set<String>()
  var eventsProcess: Process?
  var insets = RexPrefs.read()

  private var tickTimer: Timer?
  private var currentInterval: TimeInterval = 0
  private var fastUntil = Date.distantPast
  private var lastLearnAt = Date.distantPast
  private var refreshDebounceWork: DispatchWorkItem?
  private var lastRexSnapshot: [RexWindow] = []
  private var lastFrontmostBundle = ""

  private let fastInterval: TimeInterval = 1.0 / 60.0
  private let idleInterval: TimeInterval = 0.5  // 2 Hz when completely steady

  init(host: TrackerHost) {
    self.host = host
  }

  func start() {
    bumpActivity(seconds: 2.0)
    scheduleTick(interval: fastInterval)
    Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
      guard let self, let host = self.host, !host.allSurfaces.isEmpty else { return }
      self.insets = RexPrefs.read()
    }
    Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [weak self] _ in
      self?.refreshAll()
    }
    let nc = NSWorkspace.shared.notificationCenter
    nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
      self?.bumpActivity(seconds: 1.5)
      self?.tick()
    }
    nc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
      self?.bumpActivity(seconds: 1.5)
      self?.tick()
    }
    startEvents()
  }

  func stop() {
    tickTimer?.invalidate()
    tickTimer = nil
    if let p = eventsProcess, p.isRunning { p.terminate() }
    eventsProcess = nil
  }

  func bumpActivity(seconds: TimeInterval = 1.5) {
    let target = Date().addingTimeInterval(seconds)
    if target > fastUntil { fastUntil = target }
    if currentInterval != fastInterval {
      scheduleTick(interval: fastInterval)
    }
  }

  private func scheduleTick(interval: TimeInterval) {
    if currentInterval == interval && tickTimer != nil { return }
    tickTimer?.invalidate()
    currentInterval = interval
    tickTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
      self?.tick()
    }
  }

  func startEvents() {
    guard !config.rexBin.isEmpty else { log("rex_bin empty; skipping rex events"); return }
    let p = Process()
    if config.rexBin.contains("/") {
      p.executableURL = URL(fileURLWithPath: config.rexBin)
      p.arguments = ["events", "--json"]
    } else {
      p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
      p.arguments = [config.rexBin, "events", "--json"]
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
      // Parse JSON lines and ignore noisy client_joined/client_left/client_disconnected
      // events (which our own `rex` CLI calls emit!) and terminal output chunks.
      let chunk = String(decoding: d, as: UTF8.self)
      var relevant = false
      for rawLine in chunk.split(separator: "\n") {
        guard let ld = rawLine.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: ld) as? [String: Any],
              let topType = obj["type"] as? String else { continue }
        if topType == "client_joined" || topType == "client_left" || topType == "client_disconnected" || topType == "client_connected" {
          continue
        }
        if topType == "session_event",
           let payload = obj["payload"] as? [String: Any],
           let ev = payload["event"] as? [String: Any],
           let evType = ev["type"] as? String {
          if evType.hasPrefix("client_") || evType == "output" || evType == "terminal_output" || evType == "heartbeat" {
            continue
          }
        }
        relevant = true
        break
      }
      if !relevant { return }
      DispatchQueue.main.async {
        guard let self else { return }
        self.bumpActivity(seconds: 1.0)
        self.refreshDebounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refreshAll() }
        self.refreshDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
      }
    }
    p.terminationHandler = { [weak self] _ in
      out.fileHandleForReading.readabilityHandler = nil
      if self?.host?.isQuitting == true { return }
      DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.startEvents() }
    }
    do { try p.run(); eventsProcess = p } catch {
      out.fileHandleForReading.readabilityHandler = nil
      log("events failed: \(error)")
    }
  }

  func refreshAll() {
    guard let host else { return }
    for s in Set(host.allSurfaces.map(\.session)) { refresh(s) }
  }

  func refresh(_ session: String) {
    guard let host else { return }
    if refreshing.contains(session) { dirty.insert(session); return }
    refreshing.insert(session)
    let ids = host.allSurfaces.filter { $0.session == session }.map(\.id)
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
        if let v { self.views[session] = v; self.reconcile(session, snapshotIDs: Set(ids)) }
        if self.dirty.remove(session) != nil { self.refresh(session) }
      }
    }
  }

  func reconcile(_ session: String, snapshotIDs: Set<String>) {
    guard let host, let v = views[session] else { return }
    let liveIDs = Set(RexGeometry.allBlockIDs(v))
    for p in host.allSurfaces where p.session == session && snapshotIDs.contains(p.id) && !liveIDs.contains(p.id) {
      host.closeSurface(id: p.id)
    }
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

  func tick() {
    guard let host else { return }
    let surfaces = host.allSurfaces
    if surfaces.isEmpty {
      if currentInterval != idleInterval { scheduleTick(interval: idleInterval) }
      return
    }

    let (rexWins, order) = Tracker.rexWindows()
    let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
    let rexActive = frontBundle.hasPrefix("com.superlogical.rex")
    let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
    let ours = Set(surfaces.map { $0.window.windowNumber })

    let now = Date()
    if now.timeIntervalSince(lastLearnAt) >= 0.5 {
      lastLearnAt = now
      learnWindows(wins: rexWins, rexActive: rexActive)
    }

    if rexWins != lastRexSnapshot || frontBundle != lastFrontmostBundle {
      lastRexSnapshot = rexWins
      lastFrontmostBundle = frontBundle
      bumpActivity(seconds: 1.0)
    }

    var anySettling = false
    for p in surfaces {
      let s = p.sync
      guard displayed[p.id] == true, let v = views[p.session], let place = RexGeometry.placement(of: p.id, in: v) else {
        hide(p)
        continue
      }
      let ins = insets
      let frac = place.rect
      guard let rw = window(for: p, place, v, rexWins, primaryHeight) else { hide(p); continue }

      let key = "\(frac) \(place.floating) \(ins) \(rw.number)"
      if key != s.layoutKey {
        s.layoutKey = key
        s.settleUntil = Date().addingTimeInterval(0.35)
        if p.window.isKeyWindow { s.pendingFocus = true }
        bumpActivity(seconds: 1.5)
      }
      if Date() < s.settleUntil {
        anySettling = true
        hide(p)
        continue
      }

      let (body, radius) = RexGeometry.body(frac, floating: place.floating, in: rw.bounds, ins)
      if let l = p.window.contentView?.layer, l.cornerRadius != CGFloat(radius) { l.cornerRadius = CGFloat(radius) }
      guard body.width > 20, body.height > 20 else { hide(p); continue }

      let ns = RexGeometry.appKitFrame(forBody: body, primaryScreenHeight: primaryHeight)
      if ns != s.lastFrame {
        p.window.setFrame(ns, display: true)
        s.lastFrame = ns
        p.onFrameApplied()
        bumpActivity(seconds: 1.0)
      }

      let mine = p.window.windowNumber
      let iMine = order.firstIndex(of: mine), iRex = order.firstIndex(of: rw.number)
      var stacked = false
      if let iMine, let iRex, iMine < iRex {
        stacked = order[(iMine + 1)..<iRex].allSatisfy { ours.contains($0) }
      }
      let wasVisible = s.visible
      if !s.visible || !stacked {
        p.window.order(.above, relativeTo: rw.number)
      }
      s.visible = true
      if !wasVisible {
        p.onVisibilityChanged(visible: true)
      }
      if s.pendingFocus {
        s.pendingFocus = false
        host.focusSurface(p)
      }

      let isFocused = RexGeometry.focused(in: v) == p.id
      if isFocused && !s.focusedInRex && rexActive {
        host.focusSurface(p)
      }
      s.focusedInRex = isFocused
    }

    if !anySettling && Date() >= fastUntil && currentInterval != idleInterval {
      scheduleTick(interval: idleInterval)
    }
  }

  func learnWindows(wins: [RexWindow], rexActive: Bool) {
    let live = Set(wins.map(\.number))
    windowSession = windowSession.filter { live.contains($0.key) }
    focusedSession = (RexPrefs.value("lastFocusedSession") as? Data)
      .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["sessionID"] as? String
    guard rexActive, let front = wins.first, let session = focusedSession else { pendingPair = nil; return }
    if let p = pendingPair, p.0 == front.number, p.1 == session {
      windowSession = windowSession.filter { $0.value != session }
      windowSession[front.number] = session
    }
    pendingPair = (front.number, session)
  }

  func window(for p: PaneSurface, _ place: (rect: CGRect, floating: Bool), _ v: [String: Any], _ rexWins: [RexWindow], _ primaryHeight: CGFloat) -> RexWindow? {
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
      let body = RexGeometry.body(place.rect, floating: place.floating, in: w.bounds, insets).body
      let s = Tracker.scale(at: w.bounds, primaryHeight: primaryHeight)
      return abs(body.width - g.columns * g.cellWidth / s) + abs(body.height - g.rows * g.cellHeight / s)
    }
  }

  static func scale(at r: CGRect, primaryHeight: CGFloat) -> Double {
    let center = NSPoint(x: r.midX, y: primaryHeight - r.midY)
    return Double(NSScreen.screens.first { $0.frame.contains(center) }?.backingScaleFactor ?? 2)
  }

  func hide(_ p: PaneSurface) {
    if p.sync.visible {
      p.window.orderOut(nil)
      p.sync.visible = false
      p.onVisibilityChanged(visible: false)
    }
  }
}
