import AppKit

// Instantiate RexChromeApplication (<CefAppProtocol>) before AppKit touches NSApp.
// This does NOT load CEF or spawn Chromium helpers; CEF initializes lazily only
// when the first `--engine chromium` pane is opened.
cef_bridge_prepare_application()
cef_bridge_set_quit_callback {
  App.shared.prepareForQuit()
}

let nsApp = NSApplication.shared
nsApp.delegate = App.shared
nsApp.setActivationPolicy(.accessory)
nsApp.run()

// Cleanly shut down CEF if it was lazily initialized during the session.
cef_bridge_shutdown()
