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
  let engineBadge = NSTextField(labelWithString: "")
  let devtoolsButton = NSButton()

  var loadWaiters: [(String?) -> Void] = []
  var lastLabel = ""
  var lastActive = Date()
  var focusURLWhenShown = false
  var closed = false

  var policy: PanePolicy
  var suspendedURL: String?
  var isFrozen = false
  private var suspendWork: DispatchWorkItem?

  var onOpenURLInNewPane: ((String) -> Void)?
  var onClosed: (() -> Void)?

  static let barHeight: CGFloat = 30

  init(id: String, session: String, backend: BrowserBackend, initialURL: String, policy: PanePolicy = .keepAlive) {
    self.id = id
    self.session = session
    self.backend = backend
    self.policy = policy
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

    backend.delegate = self
    root.addSubview(bar)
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
    log("pane \(id.suffix(6)) suspended (\(cur))")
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
    log("pane \(id.suffix(6)) resuming (\(saved))")
    load(saved, done: done)
    return true
  }

  func layout() {
    guard let root = window.contentView else { return }
    let b = root.bounds
    let h = BrowserPanel.barHeight
    bar.frame = NSRect(x: 0, y: b.height - h, width: b.width, height: h)
    backButton.frame = NSRect(x: 6, y: 4, width: 24, height: 22)
    forwardButton.frame = NSRect(x: 30, y: 4, width: 24, height: 22)
    reloadButton.frame = NSRect(x: 54, y: 4, width: 24, height: 22)
    devtoolsButton.frame = NSRect(x: max(126, b.width - 30), y: 4, width: 24, height: 22)
    engineBadge.frame = NSRect(x: max(94, b.width - 62), y: 7, width: 30, height: 16)
    urlField.frame = NSRect(x: 84, y: 4, width: max(40, b.width - 152), height: 22)
    let contentRect = NSRect(x: 0, y: 0, width: b.width, height: max(0, b.height - h))
    backend.view.frame = contentRect
    backend.resize(to: contentRect.size)
  }

  func updateChrome() {
    backButton.isEnabled = backend.canGoBack
    forwardButton.isEnabled = backend.canGoForward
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
      "suspended": suspendedURL != nil,
      "suspended_url": orNull(suspendedURL),
      "throttled": isFrozen,
      "has_devtools": backend.hasDevTools,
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
  @objc func submitURL() {
    load(urlField.stringValue)
    backend.focus()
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

  func backendDidClose(_ backend: BrowserBackend) {
    window.orderOut(nil)
    window.close()
    onClosed?()
  }
}
