import AppKit
import Foundation

// Shared lazy Chromium (CEF) runtime manager.
// WebKit-only sessions never load Chromium Embedded Framework or launch helper processes.
final class ChromiumRuntime {
  static let shared = ChromiumRuntime()

  var backendsByHandle: [Int64: ChromiumBackend] = [:]
  var cdpCallbacks: [Int: (Bool, String) -> Void] = [:]
  var nextCdpReqId = 1

  var isInitialized: Bool { cef_bridge_is_initialized() != 0 }

  func ensureInitialized() -> Bool {
    if isInitialized { return true }
    try? FileManager.default.createDirectory(at: Config.profileDir, withIntermediateDirectories: true)
    let ok = Config.profileDir.path.withCString { cachePath in
      cef_bridge_init(
        CommandLine.argc,
        CommandLine.unsafeArgv,
        cachePath,
        Int32(config.cdpPort),
        true,  // external_pump: integrate into already-running AppKit [NSApp run] loop
        {
          let ver = String(cString: cef_bridge_version_string())
          let cdpMsg = config.cdpPort > 0 ? "127.0.0.1:\(config.cdpPort)" : "in-process"
          log("CEF lazily initialized (\(ver), cdp=\(cdpMsg))")
        },
        nil
      )
    }
    if ok == 0 {
      log("CEF lazy initialization failed")
      return false
    }
    return true
  }

  static func makeCallbacks() -> CefBridgeCallbacks {
    var cbs = CefBridgeCallbacks()
    cbs.on_created = { handle, _ in
      guard let b = ChromiumRuntime.shared.backendsByHandle[handle] else { return }
      b.handleCreated()
    }
    cbs.on_loading_state = { handle, isLoading, canGoBack, canGoForward, _ in
      guard let b = ChromiumRuntime.shared.backendsByHandle[handle] else { return }
      b.isLoading = isLoading
      b.canGoBack = canGoBack
      b.canGoForward = canGoForward
      b.delegate?.backendDidUpdateState(b)
    }
    cbs.on_load_end = { handle, _, _ in
      guard let b = ChromiumRuntime.shared.backendsByHandle[handle] else { return }
      b.lastError = nil
      b.isLoading = false
      b.delegate?.backendDidFinishLoad(b)
    }
    cbs.on_load_error = { handle, _, errText, _, _ in
      guard let b = ChromiumRuntime.shared.backendsByHandle[handle] else { return }
      let msg = errText.map { String(cString: $0) } ?? "navigation failed"
      b.lastError = msg
      b.isLoading = false
      b.delegate?.backendDidFailLoad(b, error: msg)
    }
    cbs.on_address_change = { handle, urlPtr, _ in
      guard let b = ChromiumRuntime.shared.backendsByHandle[handle], let urlPtr else { return }
      b.currentURL = String(cString: urlPtr)
      b.delegate?.backendDidUpdateState(b)
    }
    cbs.on_title_change = { handle, titlePtr, _ in
      guard let b = ChromiumRuntime.shared.backendsByHandle[handle], let titlePtr else { return }
      b.currentTitle = String(cString: titlePtr)
      b.delegate?.backendDidUpdateState(b)
    }
    cbs.on_before_close = { handle, _ in
      if let b = ChromiumRuntime.shared.backendsByHandle.removeValue(forKey: handle) {
        b.delegate?.backendDidClose(b)
      }
    }
    cbs.on_got_focus = { handle, _ in
      guard let b = ChromiumRuntime.shared.backendsByHandle[handle] else { return }
      b.delegate?.backendDidReceiveFocus(b)
    }
    cbs.on_open_url_in_pane = { handle, urlPtr, _ in
      guard let b = ChromiumRuntime.shared.backendsByHandle[handle], let urlPtr else { return }
      b.delegate?.backend(b, openURLInNewPane: String(cString: urlPtr))
    }
    cbs.on_render_crash = { handle, status, reasonPtr, _ in
      guard let b = ChromiumRuntime.shared.backendsByHandle[handle] else { return }
      let reason = reasonPtr.map { String(cString: $0) } ?? "renderer terminated"
      let msg = "renderer terminated (status=\(status)): \(reason)"
      log("handle=\(handle) \(msg)")
      b.lastError = msg
      b.isLoading = false
      b.delegate?.backendDidFailLoad(b, error: msg)
    }
    cbs.on_download = { handle, pathPtr, complete, _ in
      let path = pathPtr.map { String(cString: $0) } ?? ""
      log("handle=\(handle) download \(complete ? "completed" : "started"): \(path)")
    }
    return cbs
  }
}

final class ChromiumBackend: BrowserBackend, CDPBackendCapability {
  let engine: BrowserEngine = .chromium
  let containerView = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 450))
  var view: NSView { containerView }
  weak var delegate: BrowserBackendDelegate?

  var cefHandle: Int64 = 0
  var currentURL: String = ""
  var currentTitle: String = ""
  var isLoading = false
  var canGoBack = false
  var canGoForward = false
  var lastError: String?
  let supportsOffscreenInput = true

  init?(initialURL: String) {
    guard ChromiumRuntime.shared.ensureInitialized() else { return nil }
    let normalized = BrowserPanel.normalize(initialURL)?.absoluteString ?? "about:blank"
    if !initialURL.isEmpty {
      currentURL = normalized
      isLoading = true
    }
    let cbs = ChromiumRuntime.makeCallbacks()
    let b = containerView.bounds
    cefHandle = cef_bridge_create_browser(
      Unmanaged.passUnretained(containerView).toOpaque(),
      Int32(max(100, Int(b.width))),
      Int32(max(100, Int(b.height))),
      normalized,
      cbs,
      nil
    )
    ChromiumRuntime.shared.backendsByHandle[cefHandle] = self
  }

  func handleCreated() {
    let b = containerView.bounds
    cef_bridge_resize_browser(cefHandle, Int32(b.width), Int32(b.height))
  }

  func resize(to size: CGSize) {
    containerView.frame = NSRect(origin: .zero, size: size)
    if cefHandle > 0 {
      cef_bridge_resize_browser(cefHandle, Int32(size.width), Int32(size.height))
    }
  }

  func load(_ url: URL) {
    lastError = nil
    isLoading = true
    cef_bridge_load_url(cefHandle, url.absoluteString)
  }

  func goBack() { cef_bridge_go_back(cefHandle) }
  func goForward() { cef_bridge_go_forward(cefHandle) }
  func reload(ignoreCache: Bool) { cef_bridge_reload(cefHandle, ignoreCache) }
  func focus() { cef_bridge_set_focus(cefHandle, true) }
  func zoomIn() { cef_bridge_set_zoom_level(cefHandle, min(5.0, cef_bridge_get_zoom_level(cefHandle) + 0.5)) }
  func zoomOut() { cef_bridge_set_zoom_level(cefHandle, max(-5.0, cef_bridge_get_zoom_level(cefHandle) - 0.5)) }
  func zoomReset() { cef_bridge_set_zoom_level(cefHandle, 0.0) }
  func openDevTools() { cef_bridge_show_devtools(cefHandle) }

  func close() {
    if cefHandle > 0 {
      cef_bridge_close_browser(cefHandle)
    } else {
      delegate?.backendDidClose(self)
    }
  }

  // MARK: CDPBackendCapability

  func sendCDP(method: String, params: [String: Any]? = nil, _ done: @escaping (Bool, [String: Any]) -> Void) {
    let paramsStr: String
    if let params, let d = try? JSONSerialization.data(withJSONObject: params), let s = String(data: d, encoding: .utf8) {
      paramsStr = s
    } else {
      paramsStr = ""
    }
    let rt = ChromiumRuntime.shared
    let reqId = rt.nextCdpReqId
    rt.nextCdpReqId += 1
    rt.cdpCallbacks[reqId] = { success, jsonStr in
      let obj = (try? JSONSerialization.jsonObject(with: Data(jsonStr.utf8))) as? [String: Any] ?? [:]
      done(success, obj)
    }
    let ok = cef_bridge_send_cdp(
      cefHandle,
      method,
      paramsStr.isEmpty ? nil : paramsStr,
      { success, resultPtr, ctx in
        let id = Int(bitPattern: ctx)
        guard let cb = ChromiumRuntime.shared.cdpCallbacks.removeValue(forKey: id) else { return }
        let jsonStr = resultPtr.map { String(cString: $0) } ?? "{}"
        cb(success, jsonStr)
      },
      UnsafeMutableRawPointer(bitPattern: reqId)
    )
    if ok == 0 {
      rt.cdpCallbacks.removeValue(forKey: reqId)
      done(false, ["message": "browser not ready for CDP method \(method)"])
    }
  }

  // Deterministic pane -> CDP targetId mapping: Chromium's Page.getFrameTree main
  // frame ID equals the exact page targetId exposed on /json/list.
  func resolveTargetID(_ done: @escaping (String?) -> Void) {
    sendCDP(method: "Page.getFrameTree") { success, obj in
      guard success,
            let tree = obj["frameTree"] as? [String: Any],
            let frame = tree["frame"] as? [String: Any],
            let id = frame["id"] as? String, !id.isEmpty else {
        done(nil)
        return
      }
      done(id)
    }
  }

  // MARK: CDP Automation Methods (Work ON-SCREEN and OFF-SCREEN)

  func evalExpression(_ expression: String, _ done: @escaping (Any?, String?) -> Void) {
    sendCDP(method: "Runtime.evaluate", params: [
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

  func click(x: Double, y: Double, _ done: @escaping (String?) -> Void) {
    let base: [String: Any] = ["x": x, "y": y, "button": "left", "clickCount": 1]
    sendCDP(method: "Input.dispatchMouseEvent", params: ["type": "mouseMoved", "x": x, "y": y]) { _, _ in
      var down = base; down["type"] = "mousePressed"
      self.sendCDP(method: "Input.dispatchMouseEvent", params: down) { ok1, err1 in
        guard ok1 else { done((err1["message"] as? String) ?? "mousePressed failed"); return }
        var up = base; up["type"] = "mouseReleased"
        self.sendCDP(method: "Input.dispatchMouseEvent", params: up) { ok2, err2 in
          done(ok2 ? nil : ((err2["message"] as? String) ?? "mouseReleased failed"))
        }
      }
    }
  }

  func insertText(_ text: String, _ done: @escaping (String?) -> Void) {
    sendCDP(method: "Input.insertText", params: ["text": text]) { ok, err in
      done(ok ? nil : ((err["message"] as? String) ?? "Input.insertText failed"))
    }
  }

  func pressKey(_ name: String, _ done: @escaping (String?) -> Void) {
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
    sendCDP(method: "Input.dispatchKeyEvent", params: down) { ok1, err1 in
      guard ok1 else { done((err1["message"] as? String) ?? "keyDown failed"); return }
      var up: [String: Any] = [
        "type": "keyUp",
        "key": keyInfo.0,
        "windowsVirtualKeyCode": keyInfo.2,
        "nativeVirtualKeyCode": keyInfo.2,
      ]
      if !keyInfo.1.isEmpty { up["code"] = keyInfo.1 }
      self.sendCDP(method: "Input.dispatchKeyEvent", params: up) { ok2, err2 in
        done(ok2 ? nil : ((err2["message"] as? String) ?? "keyUp failed"))
      }
    }
  }

  func screenshot(path: String, _ done: @escaping ([String: Any]?, String?) -> Void) {
    sendCDP(method: "Page.captureScreenshot", params: ["format": "png"]) { success, obj in
      guard success, let b64 = obj["data"] as? String, let png = Data(base64Encoded: b64) else {
        done(nil, (obj["message"] as? String) ?? "Page.captureScreenshot failed")
        return
      }
      do {
        try png.write(to: URL(fileURLWithPath: path))
        done(["path": path, "bytes": png.count], nil)
      } catch {
        done(nil, error.localizedDescription)
      }
    }
  }
}
