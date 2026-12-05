import AppKit
import CryptoKit
import Foundation
import WebKit

final class WebKitBackend: NSObject, BrowserBackend, WKNavigationDelegate, WKUIDelegate {
  let engine: BrowserEngine = .webkit
  let profile: String
  let web: WKWebView
  var view: NSView { web }
  weak var delegate: BrowserBackendDelegate?

  var currentURL: String { web.url?.absoluteString ?? "" }
  var currentTitle: String { web.title ?? "" }
  var isLoading: Bool { web.isLoading }
  var canGoBack: Bool { web.canGoBack }
  var canGoForward: Bool { web.canGoForward }
  var lastError: String?
  let supportsOffscreenInput = false
  var hasDevTools: Bool { false }
  var isMuted: Bool { false }

  private var popups: [WebKitPopup] = []
  private var observersRegistered = false

  // Distinct persistent store identifier so rexchrome never touches rexweb's store.
  static let defaultStore = WKWebsiteDataStore(forIdentifier: UUID(uuidString: "7A2D1E3B-8B4C-4F66-AC8B-6F4C1BFC0002")!)
  static var namedStores: [String: WKWebsiteDataStore] = [:]

  static func store(forProfile raw: String) -> (String, WKWebsiteDataStore) {
    let clean = raw.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." }
    if clean.isEmpty || clean == "default" || clean == "." || clean == ".." {
      return ("default", defaultStore)
    }
    if let existing = namedStores[clean] { return (clean, existing) }
    let digest = Array(SHA256.hash(data: Data("rexchrome.webkit.profile.\(clean)".utf8)))
    let uuid = UUID(uuid: (
      digest[0], digest[1], digest[2], digest[3],
      digest[4], digest[5], (digest[6] & 0x0F) | 0x40, digest[7],
      (digest[8] & 0x3F) | 0x80, digest[9], digest[10], digest[11],
      digest[12], digest[13], digest[14], digest[15]
    ))
    let store = WKWebsiteDataStore(forIdentifier: uuid)
    namedStores[clean] = store
    return (clean, store)
  }

  init(profile rawProfile: String = "default") {
    let (resolvedProfile, dataStore) = WebKitBackend.store(forProfile: rawProfile)
    self.profile = resolvedProfile
    let conf = WKWebViewConfiguration()
    conf.websiteDataStore = dataStore
    conf.applicationNameForUserAgent = "Version/26.4 Safari/605.1.15"
    conf.preferences.isElementFullscreenEnabled = true
    conf.allowsAirPlayForMediaPlayback = true
    self.web = WKWebView(frame: .zero, configuration: conf)
    super.init()

    web.navigationDelegate = self
    web.uiDelegate = self
    web.isInspectable = true
    web.allowsBackForwardNavigationGestures = true
    web.allowsMagnification = true
    for key in ["title", "URL", "canGoBack", "canGoForward", "loading"] {
      web.addObserver(self, forKeyPath: key, options: .new, context: nil)
    }
    observersRegistered = true
  }

  func resize(to size: CGSize) {
    web.frame = NSRect(origin: .zero, size: size)
  }

  func load(_ url: URL) {
    lastError = nil
    if url.isFileURL {
      web.loadFileURL(url, allowingReadAccessTo: URL(fileURLWithPath: "/"))
    } else {
      web.load(URLRequest(url: url))
    }
  }

  func goBack() { web.goBack() }
  func goForward() { web.goForward() }
  func reload(ignoreCache: Bool) { _ = ignoreCache ? web.reloadFromOrigin() : web.reload() }
  func focus() { web.window?.makeFirstResponder(web) }
  func zoomIn() { web.pageZoom = min(3.0, web.pageZoom + 0.1) }
  func zoomOut() { web.pageZoom = max(0.3, web.pageZoom - 0.1) }
  func zoomReset() { web.pageZoom = 1.0 }

  func openDevTools() {
    // WebKit exposes Safari Web Inspector via context menu (isInspectable = true).
    log("webkit pane: right-click and choose Inspect Element (Safari Web Inspector)")
  }
  func closeDevTools() {}
  func notifyScreenChanged() {}
  func setLifecycleFrozen(_ frozen: Bool) {}
  func setMuted(_ muted: Bool) {}
  func find(_ text: String, forward: Bool, findNext: Bool) {
    let cfg = WKFindConfiguration()
    cfg.backwards = !forward
    cfg.wraps = true
    web.find(text, configuration: cfg) { [weak self] result in
      guard let self else { return }
      let count = result.matchFound ? 1 : 0
      self.delegate?.backend(self, didUpdateFind: count, active: count, final: true)
    }
  }
  func stopFinding(clearSelection: Bool) {
    delegate?.backend(self, didUpdateFind: 0, active: 0, final: true)
  }

  func evalExpression(_ expression: String, _ done: @escaping (Any?, String?) -> Void) {
    web.callAsyncJavaScript("return await (\(expression));", arguments: [:], in: nil, in: .page) { r in
      switch r {
      case .success(let v): done(v, nil)
      case .failure(let e):
        done(nil, (e as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? e.localizedDescription)
      }
    }
  }

  func click(x: Double, y: Double, _ done: @escaping (String?) -> Void) {
    guard let win = web.window else { done("webkit window unavailable"); return }
    let zoom = web.pageZoom * web.magnification
    let pt = web.convert(NSPoint(x: x * zoom, y: y * zoom), to: nil)
    let t = ProcessInfo.processInfo.systemUptime
    for (type, dt) in [(NSEvent.EventType.leftMouseDown, 0.0), (.leftMouseUp, 0.03)] {
      if let ev = NSEvent.mouseEvent(with: type, location: pt, modifierFlags: [], timestamp: t + dt,
                                     windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
        win.sendEvent(ev)
      }
    }
    done(nil)
  }

  func insertText(_ text: String, _ done: @escaping (String?) -> Void) {
    web.window?.makeFirstResponder(web)
    web.insertText(text)
    done(nil)
  }

  func pressKey(_ key: String, _ done: @escaping (String?) -> Void) {
    guard let win = web.window else { done("webkit window unavailable"); return }
    let keys: [String: (UInt16, String)] = [
      "enter": (36, "\r"), "return": (36, "\r"), "tab": (48, "\t"), "escape": (53, "\u{1b}"), "esc": (53, "\u{1b}"),
      "backspace": (51, "\u{7f}"), "delete": (117, "\u{f728}"), "space": (49, " "),
      "up": (126, "\u{f700}"), "down": (125, "\u{f701}"), "left": (123, "\u{f702}"), "right": (124, "\u{f703}"),
      "home": (115, "\u{f729}"), "end": (119, "\u{f72b}"), "pageup": (116, "\u{f72c}"), "pagedown": (121, "\u{f72d}"),
    ]
    guard let (code, chars) = keys[key.lowercased()] else { done("unknown key \(key)"); return }
    if win.firstResponder == nil || win.firstResponder === win { win.makeFirstResponder(web) }
    let t = ProcessInfo.processInfo.systemUptime
    for type in [NSEvent.EventType.keyDown, .keyUp] {
      if let ev = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: t, windowNumber: win.windowNumber,
                                   context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) {
        win.sendEvent(ev)
      }
    }
    done(nil)
  }

  func screenshot(path: String, fullPage: Bool, _ done: @escaping ([String: Any]?, String?) -> Void) {
    let _ = fullPage
    web.takeSnapshot(with: nil) { img, err in
      guard let img, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
            let png = rep.representation(using: .png, properties: [:]) else {
        done(nil, err?.localizedDescription ?? "webkit snapshot failed")
        return
      }
      do {
        try png.write(to: URL(fileURLWithPath: path))
        done(["path": path, "width": rep.pixelsWide, "height": rep.pixelsHigh, "bytes": png.count], nil)
      } catch {
        done(nil, error.localizedDescription)
      }
    }
  }

  func printToPDF(path: String, _ done: @escaping ([String: Any]?, String?) -> Void) {
    web.createPDF(configuration: WKPDFConfiguration()) { result in
      switch result {
      case .success(let data):
        do {
          try data.write(to: URL(fileURLWithPath: path))
          done(["path": path, "bytes": data.count], nil)
        } catch {
          done(nil, error.localizedDescription)
        }
      case .failure(let err):
        done(nil, err.localizedDescription)
      }
    }
  }

  func close() {
    popups.forEach { $0.window.close() }
    popups = []
    if observersRegistered {
      observersRegistered = false
      for key in ["title", "URL", "canGoBack", "canGoForward", "loading"] {
        web.removeObserver(self, forKeyPath: key)
      }
    }
    delegate?.backendDidClose(self)
  }

  override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
    delegate?.backendDidUpdateState(self)
  }

  // MARK: WKNavigationDelegate

  func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
    lastError = nil
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    lastError = nil
    delegate?.backendDidFinishLoad(self)
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    handleError(error)
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    handleError(error)
  }

  private func handleError(_ error: Error) {
    let e = error as NSError
    if e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled { return }
    lastError = e.localizedDescription
    delegate?.backendDidFailLoad(self, error: e.localizedDescription)
  }

  func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
               decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
    if navigationAction.modifierFlags.contains(.command),
       let url = navigationAction.request.url,
       navigationAction.navigationType == .linkActivated {
      delegate?.backend(self, openURLInNewPane: url.absoluteString)
      decisionHandler(.cancel)
      return
    }
    decisionHandler(.allow)
  }

  // MARK: WKUIDelegate

  func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
               for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
    let isPopup = windowFeatures.width != nil || windowFeatures.height != nil || navigationAction.navigationType == .other
    if !isPopup {
      if let url = navigationAction.request.url { webView.load(URLRequest(url: url)) }
      return nil
    }
    guard let win = web.window else { return nil }
    let popup = WebKitPopup(configuration: configuration, features: windowFeatures, parent: win)
    popup.onClose = { [weak self, weak popup] in self?.popups.removeAll { $0 === popup } }
    popups.append(popup)
    return popup.web
  }

  func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
               initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
    guard let win = web.window else { completionHandler(); return }
    let a = NSAlert(); a.messageText = message; a.beginSheetModal(for: win) { _ in completionHandler() }
  }

  func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
               initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
    guard let win = web.window else { completionHandler(false); return }
    let a = NSAlert(); a.messageText = message; a.addButton(withTitle: "OK"); a.addButton(withTitle: "Cancel")
    a.beginSheetModal(for: win) { completionHandler($0 == .alertFirstButtonReturn) }
  }

  func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
               initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
    guard let win = web.window else { completionHandler(nil); return }
    let p = NSOpenPanel(); p.allowsMultipleSelection = parameters.allowsMultipleSelection
    p.canChooseDirectories = parameters.allowsDirectories
    p.beginSheetModal(for: win) { completionHandler($0 == .OK ? p.urls : nil) }
  }
}

final class WebKitPopup: NSObject, WKUIDelegate, WKNavigationDelegate, NSWindowDelegate {
  let web: WKWebView
  let window: NSWindow
  var onClose: (() -> Void)?

  init(configuration: WKWebViewConfiguration, features: WKWindowFeatures, parent: NSWindow) {
    let w = CGFloat(features.width?.doubleValue ?? 520), h = CGFloat(features.height?.doubleValue ?? 680)
    web = WKWebView(frame: NSRect(x: 0, y: 0, width: w, height: h), configuration: configuration)
    window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                      styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
    super.init()
    window.isReleasedWhenClosed = false
    window.contentView = web
    window.delegate = self
    web.uiDelegate = self
    web.navigationDelegate = self
    web.isInspectable = true
    let pf = parent.frame
    window.setFrameOrigin(NSPoint(x: pf.midX - w / 2, y: pf.midY - h / 2))
    window.level = .floating
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  func webViewDidClose(_ webView: WKWebView) { window.close() }
  func windowWillClose(_ n: Notification) { onClose?() }
  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { window.title = webView.title ?? "" }
}
