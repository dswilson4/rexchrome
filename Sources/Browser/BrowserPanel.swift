import AppKit
import Foundation

// Shared native pane host combining OverlayWindow, AppKit toolbar, PaneSurface
// synchronization state, and any interchangeable BrowserBackend (WebKit or CEF).
final class BrowserPanel: NSObject, PaneSurface, BrowserBackendDelegate, NSTextFieldDelegate {
  let id: String
  let session: String
  let window: NSWindow
  let sync = PaneSyncState()
  let backend: BrowserBackend

  let bar = NSView()
  let urlField = NSTextField()
  let backButton = NSButton()
  let forwardButton = NSButton()
  let reloadButton = NSButton()
  let muteButton = NSButton()
  let automationButton = NSButton()
  let engineBadge = NSTextField(labelWithString: "")
  let downloadBadge = NSTextField(labelWithString: "")
  let devtoolsButton = NSButton()

  let findBar = NSView()
  let findField = NSTextField()
  let findCountLabel = NSTextField(labelWithString: "")
  let findPrevButton = NSButton()
  let findNextButton = NSButton()
  let findCloseButton = NSButton()
  var isFindVisible = false
  var lastFindQuery = ""
  var findMatches = 0
  var findActive = 0
  private var findWaiters: [([String: Any]) -> Void] = []

  var lastDownload: String?
  private var downloadHideWork: DispatchWorkItem?

  var loadWaiters: [(String?) -> Void] = []
  var lastLabel = ""
  var lastActive = Date()
  var focusURLWhenShown = false
  var closed = false

  var policy: PanePolicy
  var automationAllowed: Bool
  var suspendedURL: String?
  var isFrozen = false
  private var suspendWork: DispatchWorkItem?

  var onOpenURLInNewPane: ((String) -> Void)?
  var onClosed: (() -> Void)?

  static let barHeight: CGFloat = 30
  static let findBarHeight: CGFloat = 28

  init(id: String, session: String, backend: BrowserBackend, initialURL: String, policy: PanePolicy = .keepAlive, automationAllowed: Bool = false) {
    self.id = id
    self.session = session
    self.backend = backend
    self.policy = policy
    self.automationAllowed = automationAllowed
    let overlay = OverlayWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                                styleMask: [.borderless], backing: .buffered, defer: false)
    self.window = overlay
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
      (automationButton, "lock.fill", "Agent access locked - click to unlock automation for this pane", #selector(toggleAutomation)),
      (muteButton, "speaker.wave.2", "Mute / Unmute Audio", #selector(toggleMute)),
      (devtoolsButton, "wrench.and.screwdriver", "DevTools (Opt-Cmd-I)", #selector(openDevTools)),
    ] {
      b.image = NSImage(systemSymbolName: sym, accessibilityDescription: tip)
      b.bezelStyle = .accessoryBarAction
      b.isBordered = false
      b.toolTip = tip
      b.target = self
      b.action = sel
      bar.addSubview(b)
    }
    muteButton.isHidden = (backend.engine != .chromium)

    downloadBadge.font = .systemFont(ofSize: 10, weight: .medium)
    downloadBadge.textColor = .systemGreen
    downloadBadge.alignment = .right
    downloadBadge.lineBreakMode = .byTruncatingMiddle
    downloadBadge.isHidden = true
    bar.addSubview(downloadBadge)

    engineBadge.stringValue = backend.engine == .chromium ? "CEF" : "WK"
    engineBadge.font = .monospacedSystemFont(ofSize: 10, weight: .semibold)
    engineBadge.textColor = .secondaryLabelColor
    engineBadge.alignment = .center
    engineBadge.toolTip = backend.engine == .chromium ? "Chromium (CEF)" : "WebKit (Safari)"
    bar.addSubview(engineBadge)

    urlField.placeholderString = backend.engine == .chromium
      ? "Search or enter address (Chromium)"
      : "Search or enter address (WebKit)"
    urlField.font = .systemFont(ofSize: 12)
    urlField.bezelStyle = .roundedBezel
    urlField.focusRingType = .none
    urlField.lineBreakMode = .byTruncatingTail
    urlField.usesSingleLineMode = true
    urlField.delegate = self
    urlField.target = self
    urlField.action = #selector(submitURL)
    bar.addSubview(urlField)

    findBar.isHidden = true
    findField.placeholderString = "Find in page (Enter: next, Esc: close)"
    findField.font = .systemFont(ofSize: 12)
    findField.bezelStyle = .roundedBezel
    findField.focusRingType = .none
    findField.usesSingleLineMode = true
    findField.delegate = self
    findField.target = self
    findField.action = #selector(findNextAction)
    findBar.addSubview(findField)

    findCountLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    findCountLabel.textColor = .secondaryLabelColor
    findCountLabel.alignment = .right
    findBar.addSubview(findCountLabel)

    for (b, sym, tip, sel) in [
      (findPrevButton, "chevron.up", "Previous Match (Shift-Cmd-G)", #selector(findPrevAction)),
      (findNextButton, "chevron.down", "Next Match (Cmd-G)", #selector(findNextAction)),
      (findCloseButton, "xmark", "Close Find (Esc)", #selector(closeFindAction)),
    ] {
      b.image = NSImage(systemSymbolName: sym, accessibilityDescription: tip)
      b.bezelStyle = .accessoryBarAction
      b.isBordered = false
      b.toolTip = tip
      b.target = self
      b.action = sel
      findBar.addSubview(b)
    }

    backend.delegate = self
    root.addSubview(bar)
    root.addSubview(findBar)
    root.addSubview(backend.view)
    layout()

    NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self] _ in
      self?.layout()
    }
    NotificationCenter.default.addObserver(forName: NSWindow.didChangeBackingPropertiesNotification, object: window, queue: .main) { [weak self] _ in
      self?.backend.notifyScreenChanged()
      self?.layout()
    }
    NotificationCenter.default.addObserver(forName: NSWindow.didChangeScreenNotification, object: window, queue: .main) { [weak self] _ in
      self?.backend.notifyScreenChanged()
    }
    NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
      guard let self else { return }
      self.lastActive = Date()
      Rex.async(["focus", "-s", self.session, self.id])
    }

    if backend.engine == .webkit, let url = BrowserPanel.normalize(initialURL) {
      backend.load(url)
    }
    updateChrome()
  }

  func onFrameApplied() {
    layout()
  }

  func onVisibilityChanged(visible: Bool) {
    if visible {
      suspendWork?.cancel()
      suspendWork = nil
      if suspendedURL != nil {
        resumeIfSuspended()
      }
      if isFrozen {
        setFrozen(false)
      }
    } else {
      switch policy {
      case .keepAlive:
        break
      case .throttle:
        setFrozen(true)
      case .suspend:
        suspendWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
          guard let self, !self.closed, !self.sync.visible, self.policy == .suspend else { return }
          self.suspendNow()
        }
        suspendWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + config.suspendAfterSeconds, execute: work)
      }
    }
  }

  func setPolicy(_ newPolicy: PanePolicy) {
    policy = newPolicy
    suspendWork?.cancel()
    suspendWork = nil
    switch newPolicy {
    case .keepAlive:
      if suspendedURL != nil { resumeIfSuspended() }
      if isFrozen { setFrozen(false) }
    case .throttle:
      if suspendedURL != nil { resumeIfSuspended() }
      setFrozen(!sync.visible)
    case .suspend:
      if isFrozen { setFrozen(false) }
      if !sync.visible {
        onVisibilityChanged(visible: false)
      }
    }
  }

  func setFrozen(_ frozen: Bool) {
    guard isFrozen != frozen else { return }
    isFrozen = frozen
    backend.setLifecycleFrozen(frozen)
  }

  @discardableResult
  func suspendNow() -> Bool {
    guard suspendedURL == nil else { return false }
    let cur = backend.currentURL
    guard !cur.isEmpty, cur != "about:blank" else { return false }
    suspendWork?.cancel()
    suspendWork = nil
    if isFrozen { setFrozen(false) }
    suspendedURL = cur
    if let blank = URL(string: "about:blank") {
      backend.load(blank)
    }
    log("pane \(id.suffix(6)) suspended (\(Config.redactURLForLog(cur)))")
    return true
  }

  @discardableResult
  func resumeIfSuspended(_ done: ((String?) -> Void)? = nil) -> Bool {
    suspendWork?.cancel()
    suspendWork = nil
    guard let saved = suspendedURL else {
      done?(nil)
      return false
    }
    suspendedURL = nil
    log("pane \(id.suffix(6)) resuming (\(Config.redactURLForLog(saved)))")
    load(saved, done: done)
    return true
  }

  func layout() {
    guard let root = window.contentView else { return }
    let b = root.bounds
    let h = BrowserPanel.barHeight
    let fh: CGFloat = isFindVisible ? BrowserPanel.findBarHeight : 0
    bar.frame = NSRect(x: 0, y: b.height - h, width: b.width, height: h)
    backButton.frame = NSRect(x: 6, y: 4, width: 24, height: 22)
    forwardButton.frame = NSRect(x: 30, y: 4, width: 24, height: 22)
    reloadButton.frame = NSRect(x: 54, y: 4, width: 24, height: 22)

    var rightEdge = b.width - 6
    devtoolsButton.frame = NSRect(x: max(126, rightEdge - 24), y: 4, width: 24, height: 22)
    rightEdge -= 26
    if !muteButton.isHidden {
      muteButton.frame = NSRect(x: max(102, rightEdge - 24), y: 4, width: 24, height: 22)
      rightEdge -= 26
    }
    automationButton.frame = NSRect(x: max(102, rightEdge - 24), y: 4, width: 24, height: 22)
    rightEdge -= 26
    engineBadge.frame = NSRect(x: max(94, rightEdge - 30), y: 7, width: 30, height: 16)
    rightEdge -= 34
    if !downloadBadge.isHidden && b.width > 380 {
      let dw: CGFloat = min(140, b.width * 0.28)
      downloadBadge.frame = NSRect(x: max(130, rightEdge - dw), y: 7, width: dw, height: 16)
      rightEdge -= (dw + 6)
    }
    urlField.frame = NSRect(x: 84, y: 4, width: max(40, rightEdge - 84), height: 22)

    findBar.isHidden = !isFindVisible
    if isFindVisible {
      findBar.frame = NSRect(x: 0, y: b.height - h - fh, width: b.width, height: fh)
      findCloseButton.frame = NSRect(x: max(140, b.width - 28), y: 3, width: 22, height: 22)
      findNextButton.frame = NSRect(x: max(116, b.width - 52), y: 3, width: 22, height: 22)
      findPrevButton.frame = NSRect(x: max(92, b.width - 76), y: 3, width: 22, height: 22)
      findCountLabel.frame = NSRect(x: max(60, b.width - 134), y: 6, width: 54, height: 16)
      findField.frame = NSRect(x: 8, y: 3, width: max(40, b.width - 148), height: 22)
    }

    let contentRect = NSRect(x: 0, y: 0, width: b.width, height: max(0, b.height - h - fh))
    backend.view.frame = contentRect
    backend.resize(to: contentRect.size)
  }

  func updateChrome() {
    backButton.isEnabled = backend.canGoBack
    forwardButton.isEnabled = backend.canGoForward
    let muted = backend.isMuted
    muteButton.image = NSImage(systemSymbolName: muted ? "speaker.slash.fill" : "speaker.wave.2",
                               accessibilityDescription: muted ? "Unmute Audio" : "Mute Audio")
    automationButton.image = NSImage(
      systemSymbolName: automationAllowed ? "lock.open.fill" : "lock.fill",
      accessibilityDescription: automationAllowed ? "Agent Access Unlocked" : "Agent Access Locked"
    )
    automationButton.contentTintColor = (automationAllowed && !config.defaultAutomate) ? .systemOrange : .secondaryLabelColor
    automationButton.toolTip = automationAllowed
      ? "Agent access unlocked - click to lock this pane against CLI/agent automation"
      : "Agent access locked - click to allow CLI/agent automation on this pane"
    if window.firstResponder != urlField.currentEditor() {
      urlField.stringValue = backend.currentURL
    }
    let fallbackHost = URL(string: backend.currentURL)?.host ?? ""
    let title = !backend.currentTitle.isEmpty ? backend.currentTitle : fallbackHost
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
      "engine": backend.engine.apiName,
      "profile": backend.profile,
      "policy": policy.rawValue,
      "automatable": automationAllowed,
      "suspended": suspendedURL != nil,
      "suspended_url": orNull(suspendedURL),
      "throttled": isFrozen,
      "has_devtools": backend.hasDevTools,
      "muted": backend.isMuted,
      "last_download": orNull(lastDownload),
      "find_query": lastFindQuery,
      "find_matches": findMatches,
      "find_active": findActive,
      "url": suspendedURL ?? backend.currentURL,
      "title": backend.currentTitle,
      "loading": backend.isLoading,
      "visible": sync.visible,
      "error": orNull(backend.lastError),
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
    guard let url = BrowserPanel.normalize(raw) else { done?("bad url"); return }
    suspendWork?.cancel()
    suspendWork = nil
    suspendedURL = nil
    if isFrozen { setFrozen(false) }
    if let done { loadWaiters.append(done) }
    backend.load(url)
  }

  func waitForLoad(_ done: @escaping (String?) -> Void) {
    if !backend.isLoading { done(backend.lastError); return }
    loadWaiters.append(done)
  }

  func finishWaiters(_ err: String?) {
    let w = loadWaiters
    loadWaiters = []
    w.forEach { $0(err) }
  }

  @objc func goBack() { backend.goBack() }
  @objc func goForward() { backend.goForward() }
  @objc func reload() { backend.reload(ignoreCache: false) }
  @objc func openDevTools() { backend.openDevTools() }
  @objc func toggleMute() {
    backend.setMuted(!backend.isMuted)
    updateChrome()
  }
  @objc func toggleAutomation() {
    automationAllowed.toggle()
    updateChrome()
    log("pane \(id.suffix(6)) automation=\(automationAllowed ? "unlocked" : "locked")")
  }
  @objc func submitURL() {
    load(urlField.stringValue)
    backend.focus()
  }

  // MARK: Find in Page

  func showFindBar() {
    if !isFindVisible {
      isFindVisible = true
      layout()
    }
    window.makeFirstResponder(findField)
    findField.currentEditor()?.selectAll(nil)
  }

  func hideFindBar() {
    if isFindVisible {
      isFindVisible = false
      layout()
    }
    lastFindQuery = ""
    findMatches = 0
    findActive = 0
    findCountLabel.stringValue = ""
    backend.stopFinding(clearSelection: true)
    backend.focus()
  }

  @objc func findNextAction() { findNext() }
  @objc func findPrevAction() { findPrevious() }
  @objc func closeFindAction() { hideFindBar() }

  func findNext() {
    let q = findField.stringValue.isEmpty ? lastFindQuery : findField.stringValue
    guard !q.isEmpty else { showFindBar(); return }
    let isNext = (q == lastFindQuery)
    lastFindQuery = q
    backend.find(q, forward: true, findNext: isNext)
  }

  func findPrevious() {
    let q = findField.stringValue.isEmpty ? lastFindQuery : findField.stringValue
    guard !q.isEmpty else { showFindBar(); return }
    let isNext = (q == lastFindQuery)
    lastFindQuery = q
    backend.find(q, forward: false, findNext: isNext)
  }

  func findViaAPI(text: String, forward: Bool, findNext: Bool, clear: Bool, done: @escaping ([String: Any]) -> Void) {
    if clear || text.isEmpty {
      lastFindQuery = ""
      findMatches = 0
      findActive = 0
      findCountLabel.stringValue = ""
      backend.stopFinding(clearSelection: true)
      done(["id": id, "query": "", "matches": 0, "active": 0])
      return
    }
    let next = findNext && (text == lastFindQuery)
    if !next {
      findMatches = 0
      findActive = 0
    }
    lastFindQuery = text
    findField.stringValue = text
    var replied = false
    let finish: ([String: Any]) -> Void = { res in
      guard !replied else { return }
      replied = true
      done(res)
    }
    findWaiters.append(finish)
    backend.find(text, forward: forward, findNext: next)
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
      guard let self, !replied else { return }
      finish(["id": self.id, "query": self.lastFindQuery, "matches": self.findMatches, "active": self.findActive])
    }
  }

  func controlTextDidChange(_ obj: Notification) {
    guard let field = obj.object as? NSTextField, field === findField else { return }
    let q = field.stringValue
    if q.isEmpty {
      lastFindQuery = ""
      findMatches = 0
      findActive = 0
      findCountLabel.stringValue = ""
      backend.stopFinding(clearSelection: true)
    } else {
      lastFindQuery = q
      backend.find(q, forward: true, findNext: false)
    }
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
    if control === findField && commandSelector == #selector(NSResponder.cancelOperation(_:)) {
      hideFindBar()
      return true
    }
    return false
  }

  func focusURL() {
    window.makeFirstResponder(urlField)
    urlField.currentEditor()?.selectAll(nil)
  }

  func focusContent() {
    backend.focus()
  }

  func close() {
    if closed { return }
    closed = true
    suspendWork?.cancel()
    suspendWork = nil
    downloadHideWork?.cancel()
    downloadHideWork = nil
    finishWaiters("closed")
    window.orderOut(nil)
    backend.close()
  }

  // MARK: BrowserBackendDelegate

  func backendDidUpdateState(_ backend: BrowserBackend) {
    updateChrome()
    if !backend.isLoading {
      finishWaiters(backend.lastError)
    }
  }

  func backendDidFinishLoad(_ backend: BrowserBackend) {
    finishWaiters(nil)
    updateChrome()
    if !sync.visible && suspendedURL == nil {
      onVisibilityChanged(visible: false)
    }
  }

  func backendDidFailLoad(_ backend: BrowserBackend, error: String) {
    finishWaiters(error)
    updateChrome()
  }

  func backendDidReceiveFocus(_ backend: BrowserBackend) {
    lastActive = Date()
    Rex.async(["focus", "-s", session, id])
  }

  func backend(_ backend: BrowserBackend, openURLInNewPane url: String) {
    onOpenURLInNewPane?(url)
  }

  func backend(_ backend: BrowserBackend, didUpdateFind count: Int, active: Int, final: Bool) {
    if count >= 0 { findMatches = count }
    if findMatches == 0 {
      findActive = 0
    } else if active > 0 {
      findActive = active
    }
    findCountLabel.stringValue = lastFindQuery.isEmpty ? "" : "\(findActive)/\(findMatches)"
    if final && (findMatches == 0 || findActive > 0) && !findWaiters.isEmpty {
      let waiters = findWaiters
      findWaiters = []
      let payload: [String: Any] = ["id": id, "query": lastFindQuery, "matches": findMatches, "active": findActive]
      waiters.forEach { $0(payload) }
    }
  }

  func backend(_ backend: BrowserBackend, didDownload path: String, complete: Bool) {
    let name = URL(fileURLWithPath: path).lastPathComponent
    if complete {
      lastDownload = path
      downloadBadge.stringValue = "Saved \(name)"
      downloadBadge.textColor = .systemGreen
      downloadBadge.isHidden = false
      layout()
      downloadHideWork?.cancel()
      let work = DispatchWorkItem { [weak self] in
        self?.downloadBadge.isHidden = true
        self?.layout()
      }
      downloadHideWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: work)
    } else {
      downloadBadge.stringValue = "Saving \(name)…"
      downloadBadge.textColor = .secondaryLabelColor
      downloadBadge.isHidden = false
      layout()
    }
  }

  func backendDidClose(_ backend: BrowserBackend) {
    window.orderOut(nil)
    window.close()
    onClosed?()
  }
}
