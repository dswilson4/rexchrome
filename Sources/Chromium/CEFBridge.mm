#import <AppKit/AppKit.h>
#import <Cocoa/Cocoa.h>

#include <atomic>
#include <cstdio>
#include <cstring>
#include <deque>
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

#include "Sources/Chromium/CEFBridge.h"

#include "include/cef_app.h"
#include "include/cef_application_mac.h"
#include "include/cef_browser.h"
#include "include/cef_browser_process_handler.h"
#include "include/cef_client.h"
#include "include/cef_command_line.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_display_handler.h"
#include "include/cef_focus_handler.h"
#include "include/cef_life_span_handler.h"
#include "include/cef_load_handler.h"
#include "include/cef_parser.h"
#include "include/cef_version.h"
#include "include/wrapper/cef_helpers.h"
#include "include/wrapper/cef_library_loader.h"

// ---------------------------------------------------------------------------
// NSApplication subclass required by CEF on macOS (CefAppProtocol)
// ---------------------------------------------------------------------------

@interface RexChromeApplication : NSApplication <CefAppProtocol> {
 @private
  BOOL handlingSendEvent_;
}
@end

@implementation RexChromeApplication

- (BOOL)isHandlingSendEvent {
  return handlingSendEvent_;
}

- (void)setHandlingSendEvent:(BOOL)handlingSendEvent {
  handlingSendEvent_ = handlingSendEvent;
}

- (void)sendEvent:(NSEvent*)event {
  CefScopedSendingEvent sendingEventScoper;
  [super sendEvent:event];
}

- (void)terminate:(id)sender {
  (void)sender;
  cef_bridge_request_quit();
}

@end

// ---------------------------------------------------------------------------
// Internal CEF runtime & per-pane browser state
// ---------------------------------------------------------------------------

namespace {

struct PendingCDP {
  CefBridgeCDPCallback callback = nullptr;
  void* ctx = nullptr;
};

struct PendingBrowserSpec {
  int64_t handle = 0;
  void* parent_nsview = nullptr;  // Retained via CFBridgingRetain until created
  int width = 400;
  int height = 300;
  std::string initial_url;
  CefBridgeCallbacks callbacks = {};
  void* ctx = nullptr;
};

class PaneClient;

struct PaneRecord {
  int64_t handle = 0;
  NSView* __weak parent_view = nil;
  CefRefPtr<PaneClient> client;
  CefRefPtr<CefBrowser> browser;
  CefRefPtr<CefRegistration> devtools_reg;
  CefBridgeCallbacks callbacks = {};
  void* ctx = nullptr;
  bool closing = false;
  std::string pending_url;
  std::unordered_map<int, PendingCDP> cdp_pending;
};

struct RuntimeState {
  std::unique_ptr<CefScopedLibraryLoader> library_loader;
  bool initialized = false;
  bool context_initialized = false;
  bool quitting = false;
  int remote_debugging_port = 0;
  CefBridgeReadyCallback on_ready = nullptr;
  CefBridgeQuitRequestedCallback on_quit_requested = nullptr;
  int64_t next_handle = 1;
  std::unordered_map<int64_t, std::unique_ptr<PaneRecord>> panes;
  std::deque<PendingBrowserSpec> pending_creations;
};

RuntimeState& state() {
  static RuntimeState s;
  return s;
}

void maybe_finish_quit() {
  RuntimeState& st = state();
  if (st.quitting && st.panes.empty()) {
    CefQuitMessageLoop();
  }
}

void sync_browser_view_frame(PaneRecord* rec, int width, int height) {
  if (!rec || !rec->browser) {
    return;
  }
  NSView* parent = rec->parent_view;
  CefWindowHandle wh = rec->browser->GetHost()->GetWindowHandle();
  if (!wh) {
    return;
  }
  NSView* child = CAST_CEF_WINDOW_HANDLE_TO_NSVIEW(wh);
  if (!child) {
    return;
  }
  NSRect frame = parent ? parent.bounds : NSMakeRect(0, 0, width, height);
  if (width > 0 && height > 0) {
    frame = NSMakeRect(0, 0, width, height);
  }
  child.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  if (!NSEqualRects(child.frame, frame)) {
    [child setFrame:frame];
  }
}

class PaneDevToolsObserver final : public CefDevToolsMessageObserver {
 public:
  explicit PaneDevToolsObserver(int64_t handle) : handle_(handle) {}

  void OnDevToolsMethodResult(CefRefPtr<CefBrowser> browser,
                              int message_id,
                              bool success,
                              const void* result,
                              size_t result_size) override {
    (void)browser;
    CEF_REQUIRE_UI_THREAD();
    auto it = state().panes.find(handle_);
    if (it == state().panes.end()) {
      return;
    }
    PaneRecord* rec = it->second.get();
    auto pit = rec->cdp_pending.find(message_id);
    if (pit == rec->cdp_pending.end()) {
      return;
    }
    PendingCDP pending = pit->second;
    rec->cdp_pending.erase(pit);
    if (pending.callback) {
      std::string json(result && result_size > 0 ? static_cast<const char*>(result) : "{}",
                       result && result_size > 0 ? result_size : 2);
      pending.callback(success, json.c_str(), pending.ctx);
    }
  }

  void OnDevToolsAgentDetached(CefRefPtr<CefBrowser> browser) override {
    (void)browser;
    CEF_REQUIRE_UI_THREAD();
    auto it = state().panes.find(handle_);
    if (it == state().panes.end()) {
      return;
    }
    PaneRecord* rec = it->second.get();
    auto pending = std::move(rec->cdp_pending);
    rec->cdp_pending.clear();
    for (auto& kv : pending) {
      if (kv.second.callback) {
        kv.second.callback(false, "{\"message\":\"DevTools agent detached\"}", kv.second.ctx);
      }
    }
  }

 private:
  int64_t handle_;
  IMPLEMENT_REFCOUNTING(PaneDevToolsObserver);
};

class PaneClient final : public CefClient,
                         public CefLifeSpanHandler,
                         public CefLoadHandler,
                         public CefDisplayHandler,
                         public CefFocusHandler {
 public:
  explicit PaneClient(int64_t handle) : handle_(handle) {}

  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
  CefRefPtr<CefFocusHandler> GetFocusHandler() override { return this; }

  // CefLifeSpanHandler
  bool OnBeforePopup(CefRefPtr<CefBrowser> browser,
                     CefRefPtr<CefFrame> frame,
                     int popup_id,
                     const CefString& target_url,
                     const CefString& target_frame_name,
                     WindowOpenDisposition target_disposition,
                     bool user_gesture,
                     const CefPopupFeatures& popupFeatures,
                     CefWindowInfo& windowInfo,
                     CefRefPtr<CefClient>& client,
                     CefBrowserSettings& settings,
                     CefRefPtr<CefDictionaryValue>& extra_info,
                     bool* no_javascript_access) override {
    (void)browser;
    (void)frame;
    (void)popup_id;
    (void)target_frame_name;
    (void)user_gesture;
    (void)popupFeatures;
    (void)windowInfo;
    (void)client;
    (void)settings;
    (void)extra_info;
    (void)no_javascript_access;
    CEF_REQUIRE_UI_THREAD();

    // Let explicit popup windows (e.g. OAuth sign-in) open natively; route new-tab
    // navigations (Cmd-click / target=_blank) to Rex pane or same pane.
    if (target_disposition == CEF_WOD_NEW_POPUP) {
      return false;
    }
    auto it = state().panes.find(handle_);
    if (it != state().panes.end()) {
      PaneRecord* rec = it->second.get();
      std::string url = target_url.ToString();
      if (!url.empty()) {
        if ((target_disposition == CEF_WOD_NEW_BACKGROUND_TAB ||
             target_disposition == CEF_WOD_NEW_FOREGROUND_TAB) &&
            rec->callbacks.on_open_url_in_pane) {
          rec->callbacks.on_open_url_in_pane(handle_, url.c_str(), rec->ctx);
          return true;
        }
        if (rec->browser) {
          rec->browser->GetMainFrame()->LoadURL(target_url);
          return true;
        }
      }
    }
    return false;
  }

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    CEF_REQUIRE_UI_THREAD();
    auto it = state().panes.find(handle_);
    if (it == state().panes.end()) {
      // Popup browsers share this client if not overridden; ignore popups here.
      return;
    }
    PaneRecord* rec = it->second.get();
    if (rec->browser) {
      // Secondary popup browser created by this client — do not overwrite main pane browser.
      return;
    }
    rec->browser = browser;
    rec->devtools_reg = browser->GetHost()->AddDevToolsMessageObserver(new PaneDevToolsObserver(handle_));

    NSView* parent = rec->parent_view;
    if (parent) {
      sync_browser_view_frame(rec, (int)parent.bounds.size.width, (int)parent.bounds.size.height);
    }

    if (rec->closing) {
      browser->GetHost()->CloseBrowser(true);
      return;
    }

    if (!rec->pending_url.empty()) {
      std::string url = rec->pending_url;
      rec->pending_url.clear();
      browser->GetMainFrame()->LoadURL(url);
    }

    if (rec->callbacks.on_created) {
      rec->callbacks.on_created(handle_, rec->ctx);
    }
  }

  bool DoClose(CefRefPtr<CefBrowser> browser) override {
    CEF_REQUIRE_UI_THREAD();
    auto it = state().panes.find(handle_);
    if (it == state().panes.end() || !it->second->browser ||
        !it->second->browser->IsSame(browser)) {
      return false;
    }
    // For Alloy browsers embedded as a child NSView inside a borderless OverlayWindow,
    // returning false sends performClose: to the parent NSWindow, which no-ops on a
    // borderless window without NSWindowStyleMaskClosable. Instead, detach the child
    // view so Chromium tears down the browser cleanly without depending on performClose:.
    CefWindowHandle wh = browser->GetHost()->GetWindowHandle();
    if (wh) {
      NSView* child = CAST_CEF_WINDOW_HANDLE_TO_NSVIEW(wh);
      [child removeFromSuperview];
    }
    return true;
  }

  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    CEF_REQUIRE_UI_THREAD();
    auto it = state().panes.find(handle_);
    if (it == state().panes.end() || !it->second->browser ||
        !it->second->browser->IsSame(browser)) {
      return;
    }
    std::unique_ptr<PaneRecord> rec = std::move(it->second);
    state().panes.erase(it);

    // Fail any in-flight CDP callbacks cleanly.
    for (auto& kv : rec->cdp_pending) {
      if (kv.second.callback) {
        kv.second.callback(false, "{\"message\":\"browser closed\"}", kv.second.ctx);
      }
    }
    rec->cdp_pending.clear();
    rec->devtools_reg = nullptr;
    rec->browser = nullptr;

    if (rec->callbacks.on_before_close) {
      rec->callbacks.on_before_close(handle_, rec->ctx);
    }
    maybe_finish_quit();
  }

  // CefLoadHandler
  void OnLoadingStateChange(CefRefPtr<CefBrowser> browser,
                            bool isLoading,
                            bool canGoBack,
                            bool canGoForward) override {
    CEF_REQUIRE_UI_THREAD();
    auto it = state().panes.find(handle_);
    if (it == state().panes.end() || !it->second->browser ||
        !it->second->browser->IsSame(browser)) {
      return;
    }
    PaneRecord* rec = it->second.get();
    if (rec->callbacks.on_loading_state) {
      rec->callbacks.on_loading_state(handle_, isLoading, canGoBack, canGoForward, rec->ctx);
    }
  }

  void OnLoadEnd(CefRefPtr<CefBrowser> browser,
                 CefRefPtr<CefFrame> frame,
                 int httpStatusCode) override {
    CEF_REQUIRE_UI_THREAD();
    if (!frame || !frame->IsMain()) {
      return;
    }
    auto it = state().panes.find(handle_);
    if (it == state().panes.end() || !it->second->browser ||
        !it->second->browser->IsSame(browser)) {
      return;
    }
    PaneRecord* rec = it->second.get();
    if (rec->callbacks.on_load_end) {
      rec->callbacks.on_load_end(handle_, httpStatusCode, rec->ctx);
    }
  }

  void OnLoadError(CefRefPtr<CefBrowser> browser,
                   CefRefPtr<CefFrame> frame,
                   ErrorCode errorCode,
                   const CefString& errorText,
                   const CefString& failedUrl) override {
    CEF_REQUIRE_UI_THREAD();
    if (!frame || !frame->IsMain() || errorCode == ERR_ABORTED) {
      return;
    }
    auto it = state().panes.find(handle_);
    if (it == state().panes.end() || !it->second->browser ||
        !it->second->browser->IsSame(browser)) {
      return;
    }
    PaneRecord* rec = it->second.get();
    if (rec->callbacks.on_load_error) {
      std::string err = errorText.ToString();
      std::string url = failedUrl.ToString();
      rec->callbacks.on_load_error(handle_, static_cast<int>(errorCode), err.c_str(), url.c_str(), rec->ctx);
    }
  }

  // CefDisplayHandler
  void OnAddressChange(CefRefPtr<CefBrowser> browser,
                       CefRefPtr<CefFrame> frame,
                       const CefString& url) override {
    CEF_REQUIRE_UI_THREAD();
    if (!frame || !frame->IsMain()) {
      return;
    }
    auto it = state().panes.find(handle_);
    if (it == state().panes.end() || !it->second->browser ||
        !it->second->browser->IsSame(browser)) {
      return;
    }
    PaneRecord* rec = it->second.get();
    if (rec->callbacks.on_address_change) {
      std::string s = url.ToString();
      rec->callbacks.on_address_change(handle_, s.c_str(), rec->ctx);
    }
  }

  void OnTitleChange(CefRefPtr<CefBrowser> browser,
                     const CefString& title) override {
    CEF_REQUIRE_UI_THREAD();
    auto it = state().panes.find(handle_);
    if (it == state().panes.end() || !it->second->browser ||
        !it->second->browser->IsSame(browser)) {
      return;
    }
    PaneRecord* rec = it->second.get();
    if (rec->callbacks.on_title_change) {
      std::string s = title.ToString();
      rec->callbacks.on_title_change(handle_, s.c_str(), rec->ctx);
    }
  }

  // CefFocusHandler
  void OnGotFocus(CefRefPtr<CefBrowser> browser) override {
    CEF_REQUIRE_UI_THREAD();
    auto it = state().panes.find(handle_);
    if (it == state().panes.end() || !it->second->browser ||
        !it->second->browser->IsSame(browser)) {
      return;
    }
    PaneRecord* rec = it->second.get();
    if (rec->callbacks.on_got_focus) {
      rec->callbacks.on_got_focus(handle_, rec->ctx);
    }
  }

 private:
  int64_t handle_;
  IMPLEMENT_REFCOUNTING(PaneClient);
};

void spawn_browser_now(const PendingBrowserSpec& spec) {
  CEF_REQUIRE_UI_THREAD();
  NSView* parent = (__bridge_transfer NSView*)spec.parent_nsview;

  auto it = state().panes.find(spec.handle);
  if (it == state().panes.end() || it->second->closing) {
    return;
  }
  PaneRecord* rec = it->second.get();
  rec->parent_view = parent;

  CefWindowInfo window_info;
  window_info.SetAsChild(CAST_NSVIEW_TO_CEF_WINDOW_HANDLE(parent),
                         CefRect(0, 0, spec.width > 0 ? spec.width : 400,
                                 spec.height > 0 ? spec.height : 300));
  window_info.runtime_style = CEF_RUNTIME_STYLE_ALLOY;

  CefBrowserSettings browser_settings;
  CefBrowserHost::CreateBrowser(window_info,
                                rec->client,
                                spec.initial_url.empty() ? "about:blank" : spec.initial_url,
                                browser_settings,
                                nullptr,
                                nullptr);
}

class RexChromeCefApp final : public CefApp, public CefBrowserProcessHandler {
 public:
  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override {
    return this;
  }

  void OnBeforeCommandLineProcessing(const CefString& process_type,
                                     CefRefPtr<CefCommandLine> command_line) override {
    if (!process_type.empty()) {
      return;
    }
    // Never prompt macOS Keychain for mock/local encryption during automated PoC unless needed;
    // keep Chromium's standard web security, site isolation, and process sandbox intact.
    if (state().remote_debugging_port > 0) {
      command_line->AppendSwitchWithValue("remote-debugging-address", "127.0.0.1");
    }
    // Keep background renderer frames responsive for off-screen CDP automation & dashboards.
    command_line->AppendSwitch("disable-renderer-backgrounding");
    command_line->AppendSwitch("disable-background-timer-throttling");
  }

  void OnContextInitialized() override {
    CEF_REQUIRE_UI_THREAD();
    state().context_initialized = true;
    while (!state().pending_creations.empty()) {
      PendingBrowserSpec spec = std::move(state().pending_creations.front());
      state().pending_creations.pop_front();
      spawn_browser_now(spec);
    }
    if (state().on_ready) {
      state().on_ready();
    }
  }

 private:
  IMPLEMENT_REFCOUNTING(RexChromeCefApp);
};

}  // namespace

// ---------------------------------------------------------------------------
// Public C API
// ---------------------------------------------------------------------------

extern "C" {

void cef_bridge_prepare_application(void) {
  [RexChromeApplication sharedApplication];
}

int cef_bridge_init(int argc,
                    char* const* argv,
                    const char* root_cache_path,
                    int remote_debugging_port,
                    CefBridgeReadyCallback on_ready,
                    CefBridgeQuitRequestedCallback on_quit_requested) {
  RuntimeState& st = state();
  if (st.initialized) {
    return 1;
  }

  st.library_loader = std::make_unique<CefScopedLibraryLoader>();
  if (!st.library_loader->LoadInMain()) {
    fprintf(stderr, "[rexchrome] Failed to load Chromium Embedded Framework.\n");
    st.library_loader.reset();
    return 0;
  }

  st.remote_debugging_port = remote_debugging_port;
  st.on_ready = on_ready;
  st.on_quit_requested = on_quit_requested;

  CefMainArgs main_args(argc, const_cast<char**>(argv));
  CefSettings settings;
  settings.no_sandbox = 0;  // Keep Chromium sandbox enabled.
  settings.windowless_rendering_enabled = 0;
  settings.log_severity = LOGSEVERITY_WARNING;

  if (root_cache_path && root_cache_path[0] != '\0') {
    CefString(&settings.root_cache_path).FromString(root_cache_path);
    CefString(&settings.cache_path).FromString(root_cache_path);
    settings.persist_session_cookies = 1;
  }
  if (remote_debugging_port > 0) {
    settings.remote_debugging_port = remote_debugging_port;
  }

  CefRefPtr<RexChromeCefApp> app(new RexChromeCefApp());
  if (!CefInitialize(main_args, settings, app, nullptr)) {
    fprintf(stderr, "[rexchrome] CefInitialize failed (exit code %d).\n", CefGetExitCode());
    st.library_loader.reset();
    return 0;
  }

  st.initialized = true;
  return 1;
}

void cef_bridge_run_message_loop(void) {
  CefRunMessageLoop();
}

void cef_bridge_request_quit(void) {
  RuntimeState& st = state();
  if (st.quitting) {
    return;
  }
  st.quitting = true;

  if (st.on_quit_requested) {
    st.on_quit_requested();
  }

  // Drain any queued creations.
  while (!st.pending_creations.empty()) {
    PendingBrowserSpec spec = std::move(st.pending_creations.front());
    st.pending_creations.pop_front();
    if (spec.parent_nsview) {
      CFRelease(spec.parent_nsview);
    }
  }

  // Snapshot handles because CloseBrowser may trigger synchronous removal.
  std::vector<int64_t> handles;
  handles.reserve(st.panes.size());
  for (auto& kv : st.panes) {
    handles.push_back(kv.first);
  }
  for (int64_t h : handles) {
    cef_bridge_close_browser(h);
  }

  maybe_finish_quit();
}

void cef_bridge_shutdown(void) {
  RuntimeState& st = state();
  if (!st.initialized) {
    return;
  }
  CefShutdown();
  st.initialized = false;
  st.context_initialized = false;
  st.library_loader.reset();
}

const char* cef_bridge_version_string(void) {
  static std::string ver = std::string("CEF ") + CEF_VERSION;
  return ver.c_str();
}

int64_t cef_bridge_create_browser(void* parent_nsview,
                                  int width,
                                  int height,
                                  const char* initial_url,
                                  CefBridgeCallbacks callbacks,
                                  void* ctx) {
  RuntimeState& st = state();
  int64_t handle = st.next_handle++;

  auto rec = std::make_unique<PaneRecord>();
  rec->handle = handle;
  rec->parent_view = (__bridge NSView*)parent_nsview;
  rec->client = new PaneClient(handle);
  rec->callbacks = callbacks;
  rec->ctx = ctx;
  st.panes.emplace(handle, std::move(rec));

  PendingBrowserSpec spec;
  spec.handle = handle;
  spec.parent_nsview = (__bridge_retained void*)((__bridge NSView*)parent_nsview);
  spec.width = width;
  spec.height = height;
  spec.initial_url = initial_url ? initial_url : "about:blank";
  spec.callbacks = callbacks;
  spec.ctx = ctx;

  if (st.context_initialized) {
    spawn_browser_now(spec);
  } else {
    st.pending_creations.push_back(std::move(spec));
  }

  return handle;
}

void cef_bridge_close_browser(int64_t handle) {
  auto it = state().panes.find(handle);
  if (it == state().panes.end()) {
    return;
  }
  PaneRecord* rec = it->second.get();
  rec->closing = true;
  if (rec->browser) {
    rec->browser->GetHost()->CloseBrowser(true);
  } else {
    // Browser hasn't finished OnAfterCreated yet; remove if context not ready.
    if (!state().context_initialized) {
      auto cb = rec->callbacks.on_before_close;
      void* ctx = rec->ctx;
      state().panes.erase(it);
      if (cb) {
        cb(handle, ctx);
      }
      maybe_finish_quit();
    }
  }
}

void cef_bridge_resize_browser(int64_t handle, int width, int height) {
  auto it = state().panes.find(handle);
  if (it == state().panes.end()) {
    return;
  }
  sync_browser_view_frame(it->second.get(), width, height);
}

void cef_bridge_load_url(int64_t handle, const char* url) {
  if (!url) {
    return;
  }
  auto it = state().panes.find(handle);
  if (it == state().panes.end()) {
    return;
  }
  PaneRecord* rec = it->second.get();
  if (rec->browser) {
    rec->browser->GetMainFrame()->LoadURL(url);
  } else {
    rec->pending_url = url;
  }
}

void cef_bridge_go_back(int64_t handle) {
  auto it = state().panes.find(handle);
  if (it != state().panes.end() && it->second->browser) {
    it->second->browser->GoBack();
  }
}

void cef_bridge_go_forward(int64_t handle) {
  auto it = state().panes.find(handle);
  if (it != state().panes.end() && it->second->browser) {
    it->second->browser->GoForward();
  }
}

void cef_bridge_reload(int64_t handle, bool ignore_cache) {
  auto it = state().panes.find(handle);
  if (it != state().panes.end() && it->second->browser) {
    if (ignore_cache) {
      it->second->browser->ReloadIgnoreCache();
    } else {
      it->second->browser->Reload();
    }
  }
}

void cef_bridge_set_focus(int64_t handle, bool focus) {
  auto it = state().panes.find(handle);
  if (it == state().panes.end() || !it->second->browser) {
    return;
  }
  CefRefPtr<CefBrowserHost> host = it->second->browser->GetHost();
  host->SetFocus(focus);
  if (focus) {
    CefWindowHandle wh = host->GetWindowHandle();
    if (wh) {
      NSView* child = CAST_CEF_WINDOW_HANDLE_TO_NSVIEW(wh);
      if (child.window) {
        [child.window makeFirstResponder:child];
      }
    }
  }
}

void cef_bridge_set_zoom_level(int64_t handle, double level) {
  auto it = state().panes.find(handle);
  if (it != state().panes.end() && it->second->browser) {
    it->second->browser->GetHost()->SetZoomLevel(level);
  }
}

double cef_bridge_get_zoom_level(int64_t handle) {
  auto it = state().panes.find(handle);
  if (it != state().panes.end() && it->second->browser) {
    return it->second->browser->GetHost()->GetZoomLevel();
  }
  return 0.0;
}

void cef_bridge_show_devtools(int64_t handle) {
  auto it = state().panes.find(handle);
  if (it == state().panes.end() || !it->second->browser) {
    return;
  }
  CefWindowInfo info;
  CefBrowserSettings settings;
  CefPoint inspect_at;
  it->second->browser->GetHost()->ShowDevTools(info, nullptr, settings, inspect_at);
}

void cef_bridge_close_devtools(int64_t handle) {
  auto it = state().panes.find(handle);
  if (it != state().panes.end() && it->second->browser) {
    it->second->browser->GetHost()->CloseDevTools();
  }
}

int cef_bridge_send_cdp(int64_t handle,
                        const char* method,
                        const char* params_json,
                        CefBridgeCDPCallback callback,
                        void* ctx) {
  if (!method || method[0] == '\0') {
    return 0;
  }
  auto it = state().panes.find(handle);
  if (it == state().panes.end() || !it->second->browser) {
    return 0;
  }
  PaneRecord* rec = it->second.get();

  CefRefPtr<CefDictionaryValue> params;
  if (params_json && params_json[0] != '\0') {
    CefRefPtr<CefValue> parsed = CefParseJSON(params_json, JSON_PARSER_RFC);
    if (!parsed || parsed->GetType() != VTYPE_DICTIONARY) {
      return 0;
    }
    params = parsed->GetDictionary();
  }

  int msg_id = rec->browser->GetHost()->ExecuteDevToolsMethod(0, method, params);
  if (msg_id == 0) {
    return 0;
  }
  rec->cdp_pending[msg_id] = PendingCDP{callback, ctx};
  return 1;
}

}  // extern "C"
