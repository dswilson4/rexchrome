import AppKit
import Foundation

enum BrowserEngine: String {
  case chromium
  case webkit

  static func parse(_ raw: String?) -> BrowserEngine {
    switch raw?.lowercased() {
    case "webkit", "safari", "wk": return .webkit
    case "chromium", "chrome", "cef": return .chromium
    default: return config.defaultEngine == "webkit" ? .webkit : .chromium
    }
  }

  var shortTag: String { self == .chromium ? "cef" : "wk" }
  var apiName: String { self == .chromium ? "chromium-cef" : "webkit" }
}

enum PanePolicy: String {
  case keepAlive = "keep-alive"
  case throttle = "throttle"
  case suspend = "suspend"

  static func parse(_ raw: String?) -> PanePolicy {
    switch raw?.lowercased() {
    case "throttle", "throttled", "freeze": return .throttle
    case "suspend", "suspended": return .suspend
    case "keep-alive", "keepalive", "active": return .keepAlive
    default: return PanePolicy(rawValue: config.defaultPolicy) ?? .keepAlive
    }
  }
}

protocol BrowserBackendDelegate: AnyObject {
  func backendDidUpdateState(_ backend: BrowserBackend)
  func backendDidFinishLoad(_ backend: BrowserBackend)
  func backendDidFailLoad(_ backend: BrowserBackend, error: String)
  func backendDidReceiveFocus(_ backend: BrowserBackend)
  func backend(_ backend: BrowserBackend, openURLInNewPane url: String)
  func backend(_ backend: BrowserBackend, didUpdateFind count: Int, active: Int, final: Bool)
  func backend(_ backend: BrowserBackend, didDownload path: String, complete: Bool)
  func backendDidClose(_ backend: BrowserBackend)
}

protocol BrowserBackend: AnyObject {
  var engine: BrowserEngine { get }
  var profile: String { get }
  var view: NSView { get }
  var currentURL: String { get }
  var currentTitle: String { get }
  var isLoading: Bool { get }
  var canGoBack: Bool { get }
  var canGoForward: Bool { get }
  var lastError: String? { get }
  var supportsOffscreenInput: Bool { get }
  var hasDevTools: Bool { get }
  var isMuted: Bool { get }
  var delegate: BrowserBackendDelegate? { get set }

  func resize(to size: CGSize)
  func load(_ url: URL)
  func goBack()
  func goForward()
  func reload(ignoreCache: Bool)
  func focus()
  func zoomIn()
  func zoomOut()
  func zoomReset()
  func openDevTools()
  func closeDevTools()
  func notifyScreenChanged()
  func setLifecycleFrozen(_ frozen: Bool)
  func setMuted(_ muted: Bool)
  func find(_ text: String, forward: Bool, findNext: Bool)
  func stopFinding(clearSelection: Bool)

  func evalExpression(_ expression: String, _ done: @escaping (Any?, String?) -> Void)
  func click(x: Double, y: Double, _ done: @escaping (String?) -> Void)
  func insertText(_ text: String, _ done: @escaping (String?) -> Void)
  func pressKey(_ key: String, _ done: @escaping (String?) -> Void)
  func screenshot(path: String, fullPage: Bool, _ done: @escaping ([String: Any]?, String?) -> Void)
  func printToPDF(path: String, _ done: @escaping ([String: Any]?, String?) -> Void)
  func close()
}

// Explicit engine-specific capability interface for Chromium CDP (Section 6.4).
protocol CDPBackendCapability: AnyObject {
  func sendCDP(method: String, params: [String: Any]?, _ done: @escaping (Bool, [String: Any]) -> Void)
  func resolveTargetID(_ done: @escaping (String?) -> Void)
}

protocol TelemetryBackendCapability: AnyObject {
  var inflightRequestCount: Int { get }
  var lastNetworkActivity: Date { get }
  func consoleEntries(clear: Bool, errorsOnly: Bool, limit: Int) -> [[String: Any]]
  func networkRequests(clear: Bool, errorsOnly: Bool, limit: Int) -> [[String: Any]]
}
