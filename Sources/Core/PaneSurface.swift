import AppKit

// Mutable synchronization state owned per PaneSurface so the Tracker does not
// depend on concrete browser panel types or rendering engines.
final class PaneSyncState {
  var visible = false
  var lastFrame = NSRect.zero
  var layoutKey = ""
  var settleUntil = Date.distantPast
  var focusedInRex = false
  var pendingFocus = false
}

protocol PaneSurface: AnyObject {
  var id: String { get }
  var session: String { get }
  var window: NSWindow { get }
  var sync: PaneSyncState { get }
  func onFrameApplied()
  func onVisibilityChanged(visible: Bool)
}

protocol TrackerHost: AnyObject {
  var isQuitting: Bool { get }
  var allSurfaces: [PaneSurface] { get }
  func focusSurface(_ surface: PaneSurface)
  func closeSurface(id: String)
}
