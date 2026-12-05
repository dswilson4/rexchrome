#import <AppKit/AppKit.h>
#import <Cocoa/Cocoa.h>

#include <algorithm>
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
#include "include/cef_context_menu_handler.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_dialog_handler.h"
#include "include/cef_display_handler.h"
#include "include/cef_download_handler.h"
#include "include/cef_find_handler.h"
#include "include/cef_focus_handler.h"
#include "include/cef_jsdialog_handler.h"
#include "include/cef_life_span_handler.h"
#include "include/cef_load_handler.h"
#include "include/cef_parser.h"
#include "include/cef_permission_handler.h"
#include "include/cef_request_handler.h"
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

@interface RexOwnedWindowDelegate : NSObject <NSWindowDelegate>
@property(nonatomic, copy) void (^onUserClose)(void);
@end

@implementation RexOwnedWindowDelegate
- (BOOL)windowShouldClose:(NSWindow*)sender {
  (void)sender;
  if (self.onUserClose) {
    void (^cb)(void) = self.onUserClose;
    self.onUserClose = nil;
    cb();
    return NO;
  }
  return YES;
}
@end

// ---------------------------------------------------------------------------
// Internal CEF runtime, external message pump, and per-pane browser state
// ---------------------------------------------------------------------------

namespace {

struct PendingCDP {
  CefBridgeCDPCallback callback = nullptr;
  void* ctx = nullptr;
};

struct PendingBrowserSpec {
  int64_t handle = 0;
  void* parent_nsview = nullptr;  // Retained via __bridge_retained until spawned
  int width = 400;
  int height = 300;
  std::string initial_url;
  std::string profile_name;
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

// Lightweight CefClient for owned popup windows (e.g. OAuth sign-in).
class OwnedWindowClient final : public CefClient,
                                public CefLifeSpanHandler,
                                public CefDisplayHandler {
 public:
  explicit OwnedWindowClient(NSWindow* win) : window_(win) {
    if (window_) {
      delegate_ = [[RexOwnedWindowDelegate alloc] init];
      OwnedWindowClient* rawSelf = this;
      delegate_.onUserClose = ^{
        if (rawSelf->browser_) {
          rawSelf->browser_->GetHost()->CloseBrowser(true);
        } else if (rawSelf->window_) {
          NSWindow* w = rawSelf->window_;
          rawSelf->window_ = nil;
          w.delegate = nil;
          [w orderOut:nil];
          [w close];
        }
      };
      window_.delegate = delegate_;
    }
  }

  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    CEF_REQUIRE_UI_THREAD();
    browser_ = browser;
    if (window_ && browser->GetHost()->GetWindowHandle()) {
      NSView* child = CAST_CEF_WINDOW_HANDLE_TO_NSVIEW(browser->GetHost()->GetWindowHandle());
      child.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
      child.frame = window_.contentView.bounds;
    }
  }

  void OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString& title) override {
    (void)browser;
    CEF_REQUIRE_UI_THREAD();
    if (window_ && !title.empty()) {
      window_.title = [NSString stringWithUTF8String:title.ToString().c_str()];
    }
  }

  bool DoClose(CefRefPtr<CefBrowser> browser) override {
    CEF_REQUIRE_UI_THREAD();
    if (browser && browser->GetHost()->GetWindowHandle()) {
      NSView* child = CAST_CEF_WINDOW_HANDLE_TO_NSVIEW(browser->GetHost()->GetWindowHandle());
      [child removeFromSuperview];
    }
    return true;
  }

  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override;

 private:
  NSWindow* __strong window_ = nil;
  RexOwnedWindowDelegate* __strong delegate_ = nil;
  CefRefPtr<CefBrowser> browser_;
  IMPLEMENT_REFCOUNTING(OwnedWindowClient);
};

struct RuntimeState {
  std::unique_ptr<CefScopedLibraryLoader> library_loader;
  bool initialized = false;
  bool context_initialized = false;
  bool external_pump = false;
  bool quitting = false;
  bool pump_active = false;
  bool pump_reentrant = false;
  dispatch_source_t pump_timer = nil;
  dispatch_source_t heartbeat_timer = nil;
  std::string root_cache_path;
  int remote_debugging_port = 0;
  bool use_keychain = false;
  bool persist_session_cookies = true;
  bool prompt_downloads = false;
  CefBridgeReadyCallback on_ready = nullptr;
  CefBridgeQuitRequestedCallback on_quit_requested = nullptr;
  int64_t next_handle = 1;
  std::unordered_map<int64_t, std::unique_ptr<PaneRecord>> panes;
  std::unordered_map<std::string, CefRefPtr<CefRequestContext>> profile_contexts;
  std::deque<PendingBrowserSpec> pending_creations;
};

RuntimeState& state() {
  static RuntimeState s;
  return s;
}

void stop_appkit_runloop() {
  dispatch_async(dispatch_get_main_queue(), ^{
    [NSApp stop:nil];
    NSEvent* ev = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                     location:NSZeroPoint
                                modifierFlags:0
                                    timestamp:0
                                 windowNumber:0
                                      context:nil
                                      subtype:0
                                        data1:0
                                        data2:0];
    if (ev) {
      [NSApp postEvent:ev atStart:YES];
    }
  });
}

void cancel_pump_timers() {
  RuntimeState& st = state();
  if (st.pump_timer) {
    dispatch_source_cancel(st.pump_timer);
    st.pump_timer = nil;
  }
  if (st.heartbeat_timer) {
    dispatch_source_cancel(st.heartbeat_timer);
    st.heartbeat_timer = nil;
  }
}

void schedule_external_work(int64_t delay_ms);

void do_external_work() {
  RuntimeState& st = state();
  if (!st.initialized || !st.external_pump) {
    return;
  }
  if (st.pump_active) {
    st.pump_reentrant = true;
    return;
  }
  st.pump_active = true;
  st.pump_reentrant = false;
  CefDoMessageLoopWork();
  st.pump_active = false;
  if (st.pump_reentrant) {
    st.pump_reentrant = false;
    schedule_external_work(0);
  }
}

void schedule_external_work(int64_t delay_ms) {
  dispatch_async(dispatch_get_main_queue(), ^{
    RuntimeState& st = state();
    if (!st.initialized || !st.external_pump) {
      return;
    }
    if (st.pump_timer) {
      dispatch_source_cancel(st.pump_timer);
      st.pump_timer = nil;
    }
    if (delay_ms <= 0) {
      do_external_work();
      return;
    }
    int64_t clamped = std::min<int64_t>(delay_ms, 33);
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(t,
                              dispatch_time(DISPATCH_TIME_NOW, clamped * NSEC_PER_MSEC),
                              DISPATCH_TIME_FOREVER,
                              1 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(t, ^{
      if (state().pump_timer == t) {
        dispatch_source_cancel(t);
        state().pump_timer = nil;
      }
      do_external_work();
    });
    st.pump_timer = t;
    dispatch_resume(t);
  });
}

void start_heartbeat_timer() {
  RuntimeState& st = state();
  if (st.heartbeat_timer || !st.external_pump) {
    return;
  }
  // Low-rate 250ms fallback pump when idle; OnScheduleMessagePumpWork wakes
  // immediately (0-33ms) whenever Chromium schedules active tasks.
  dispatch_source_t hb = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
  dispatch_source_set_timer(hb,
                            dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC),
                            250 * NSEC_PER_MSEC,
                            30 * NSEC_PER_MSEC);
  dispatch_source_set_event_handler(hb, ^{
    do_external_work();
  });
  st.heartbeat_timer = hb;
  dispatch_resume(hb);
}

void OwnedWindowClient::OnBeforeClose(CefRefPtr<CefBrowser> browser) {
  (void)browser;
  CEF_REQUIRE_UI_THREAD();
  browser_ = nullptr;
  if (window_) {
    NSWindow* w = window_;
    window_ = nil;
    if (delegate_) {
      delegate_.onUserClose = nil;
    }
    w.delegate = nil;
    delegate_ = nil;
    [w orderOut:nil];
    [w close];
  }
}

std::string describe_permissions(uint32_t mask) {
  std::vector<std::string> names;
  if (mask & CEF_PERMISSION_TYPE_CAMERA_STREAM) names.push_back("camera");
  if (mask & CEF_PERMISSION_TYPE_MIC_STREAM) names.push_back("microphone");
  if (mask & CEF_PERMISSION_TYPE_CLIPBOARD) names.push_back("clipboard");
  if (mask & CEF_PERMISSION_TYPE_GEOLOCATION) names.push_back("geolocation");
  if (mask & CEF_PERMISSION_TYPE_NOTIFICATIONS) names.push_back("notifications");
  if (mask & CEF_PERMISSION_TYPE_LOCAL_FONTS) names.push_back("local-fonts");
  if (mask & CEF_PERMISSION_TYPE_FILE_SYSTEM_ACCESS) names.push_back("file-system");
  if (mask & CEF_PERMISSION_TYPE_LOCAL_NETWORK) names.push_back("local-network");
  if (mask & CEF_PERMISSION_TYPE_LOOPBACK_NETWORK) names.push_back("loopback-network");
  if (names.empty()) return "browser-permission";
  std::string out;
  for (size_t i = 0; i < names.size(); i++) {
    if (i > 0) out += ", ";
    out += names[i];
  }
  return out;
}

std::string describe_media_permissions(uint32_t mask) {
  std::vector<std::string> names;
  if (mask & CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE) names.push_back("microphone");
  if (mask & CEF_MEDIA_PERMISSION_DEVICE_VIDEO_CAPTURE) names.push_back("camera");
  if (mask & CEF_MEDIA_PERMISSION_DESKTOP_AUDIO_CAPTURE) names.push_back("desktop-audio");
  if (mask & CEF_MEDIA_PERMISSION_DESKTOP_VIDEO_CAPTURE) names.push_back("screen-capture");
  if (names.empty()) return "media";
  std::string out;
  for (size_t i = 0; i < names.size(); i++) {
    if (i > 0) out += ", ";
    out += names[i];
  }
  return out;
}

void maybe_finish_quit() {
  RuntimeState& st = state();
  if (!st.quitting) {
    return;
  }
  if (!st.initialized) {
    stop_appkit_runloop();
    return;
  }
  if (st.panes.empty()) {
    if (st.external_pump) {
      cancel_pump_timers();
      stop_appkit_runloop();
    } else {
      CefQuitMessageLoop();
    }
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

NSWindow* host_window_for_pane(int64_t handle) {
  auto it = state().panes.find(handle);
  if (it == state().panes.end()) {
    return nil;
  }
  NSView* parent = it->second->parent_view;
  return parent ? parent.window : nil;
}

NSString* unique_download_path(NSString* suggestedName) {
  NSFileManager* fm = [NSFileManager defaultManager];
  NSString* downloads = [NSHomeDirectory() stringByAppendingPathComponent:@"Downloads"];
  [fm createDirectoryAtPath:downloads withIntermediateDirectories:YES attributes:nil error:nil];
  NSString* cleanName = (suggestedName && suggestedName.length > 0)
                            ? [suggestedName lastPathComponent]
                            : @"download";
  NSString* base = [cleanName stringByDeletingPathExtension];
  NSString* ext = [cleanName pathExtension];
  NSString* candidate = [downloads stringByAppendingPathComponent:cleanName];
  int suffix = 1;
  while ([fm fileExistsAtPath:candidate]) {
    NSString* alt = ext.length > 0
                        ? [NSString stringWithFormat:@"%@ (%d).%@", base, suffix++, ext]
                        : [NSString stringWithFormat:@"%@ (%d)", base, suffix++];
    candidate = [downloads stringByAppendingPathComponent:alt];
  }
  return candidate;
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

  void OnDevToolsEvent(CefRefPtr<CefBrowser> browser,
                       const CefString& method,
                       const void* params,
                       size_t params_size) override {
    (void)browser;
    CEF_REQUIRE_UI_THREAD();
    auto it = state().panes.find(handle_);
    if (it == state().panes.end()) {
      return;
    }
    PaneRecord* rec = it->second.get();
    if (!rec->callbacks.on_cdp_event) {
      return;
    }
    std::string m = method.ToString();
    std::string json(params && params_size > 0 ? static_cast<const char*>(params) : "{}",
                     params && params_size > 0 ? params_size : 2);
    rec->callbacks.on_cdp_event(handle_, m.c_str(), json.c_str(), rec->ctx);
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
                         public CefFocusHandler,
                         public CefJSDialogHandler,
                         public CefDialogHandler,
                         public CefDownloadHandler,
                         public CefPermissionHandler,
                         public CefFindHandler,
                         public CefContextMenuHandler,
                         public CefRequestHandler {
 public:
  explicit PaneClient(int64_t handle) : handle_(handle) {}

  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
  CefRefPtr<CefFocusHandler> GetFocusHandler() override { return this; }
  CefRefPtr<CefJSDialogHandler> GetJSDialogHandler() override { return this; }
  CefRefPtr<CefDialogHandler> GetDialogHandler() override { return this; }
  CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return this; }
  CefRefPtr<CefPermissionHandler> GetPermissionHandler() override { return this; }
  CefRefPtr<CefFindHandler> GetFindHandler() override { return this; }
  CefRefPtr<CefContextMenuHandler> GetContextMenuHandler() override { return this; }
  CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }

  // -------------------------------------------------------------------------
  // CefLifeSpanHandler
  // -------------------------------------------------------------------------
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
    (void)settings;
    (void)extra_info;
    (void)no_javascript_access;
    CEF_REQUIRE_UI_THREAD();

    if (target_disposition == CEF_WOD_NEW_POPUP) {
      CGFloat w = popupFeatures.widthSet && popupFeatures.width > 120 ? popupFeatures.width : 520;
      CGFloat h = popupFeatures.heightSet && popupFeatures.height > 120 ? popupFeatures.height : 680;
      NSWindow* parentWin = host_window_for_pane(handle_);
      NSRect originRect = NSMakeRect(200, 160, w, h);
      if (parentWin) {
        NSRect pf = parentWin.frame;
        originRect = NSMakeRect(pf.origin.x + (pf.size.width - w) / 2.0,
                                pf.origin.y + (pf.size.height - h) / 2.0, w, h);
      }
      NSWindow* popupWin = [[NSWindow alloc]
          initWithContentRect:originRect
                    styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                               NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable)
                      backing:NSBackingStoreBuffered
                        defer:NO];
      popupWin.releasedWhenClosed = NO;
      popupWin.title = @"RexChrome Popup";
      popupWin.level = NSFloatingWindowLevel;
      NSView* container = [[NSView alloc] initWithFrame:popupWin.contentView.bounds];
      container.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
      [popupWin.contentView addSubview:container];
      if (parentWin && parentWin.isVisible) {
        [popupWin makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
      }
      windowInfo.SetAsChild(CAST_NSVIEW_TO_CEF_WINDOW_HANDLE(container), CefRect(0, 0, (int)w, (int)h));
      windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
      client = new OwnedWindowClient(popupWin);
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
      return;
    }
    PaneRecord* rec = it->second.get();
    if (rec->browser) {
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

  // -------------------------------------------------------------------------
  // CefLoadHandler
  // -------------------------------------------------------------------------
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

  // -------------------------------------------------------------------------
  // CefDisplayHandler
  // -------------------------------------------------------------------------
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

  // -------------------------------------------------------------------------
  // CefFocusHandler
  // -------------------------------------------------------------------------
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

  // -------------------------------------------------------------------------
  // CefJSDialogHandler (native NSAlert sheets for alert / confirm / prompt)
  // -------------------------------------------------------------------------
  bool OnJSDialog(CefRefPtr<CefBrowser> browser,
                  const CefString& origin_url,
                  JSDialogType dialog_type,
                  const CefString& message_text,
                  const CefString& default_prompt_text,
                  CefRefPtr<CefJSDialogCallback> callback,
                  bool& suppress_message) override {
    (void)browser;
    (void)origin_url;
    CEF_REQUIRE_UI_THREAD();
    NSWindow* win = host_window_for_pane(handle_);
    if (!win || !win.isVisible) {
      suppress_message = true;
      return false;
    }
    NSAlert* alert = [[NSAlert alloc] init];
    alert.messageText = [NSString stringWithUTF8String:message_text.ToString().c_str()];
    [alert addButtonWithTitle:@"OK"];
    NSTextField* input = nil;
    if (dialog_type == JSDIALOGTYPE_CONFIRM || dialog_type == JSDIALOGTYPE_PROMPT) {
      [alert addButtonWithTitle:@"Cancel"];
    }
    if (dialog_type == JSDIALOGTYPE_PROMPT) {
      input = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 260, 24)];
      input.stringValue = [NSString stringWithUTF8String:default_prompt_text.ToString().c_str()];
      alert.accessoryView = input;
    }
    CefRefPtr<CefJSDialogCallback> cb = callback;
    [alert beginSheetModalForWindow:win
                  completionHandler:^(NSModalResponse resp) {
                    bool ok = (resp == NSAlertFirstButtonReturn);
                    std::string val = input ? std::string(input.stringValue.UTF8String ?: "") : "";
                    cb->Continue(ok, val);
                  }];
    return true;
  }

  bool OnBeforeUnloadDialog(CefRefPtr<CefBrowser> browser,
                            const CefString& message_text,
                            bool is_reload,
                            CefRefPtr<CefJSDialogCallback> callback) override {
    (void)browser;
    (void)message_text;
    (void)is_reload;
    CEF_REQUIRE_UI_THREAD();
    // Allow reload/close without blocking scripted panes.
    callback->Continue(true, "");
    return true;
  }

  // -------------------------------------------------------------------------
  // CefDialogHandler (native NSOpenPanel / NSSavePanel for file uploads)
  // -------------------------------------------------------------------------
  bool OnFileDialog(CefRefPtr<CefBrowser> browser,
                    FileDialogMode mode,
                    const CefString& title,
                    const CefString& default_file_path,
                    const std::vector<CefString>& accept_filters,
                    const std::vector<CefString>& accept_extensions,
                    const std::vector<CefString>& accept_descriptions,
                    CefRefPtr<CefFileDialogCallback> callback) override {
    (void)browser;
    (void)accept_filters;
    (void)accept_extensions;
    (void)accept_descriptions;
    CEF_REQUIRE_UI_THREAD();
    NSWindow* win = host_window_for_pane(handle_);
    CefRefPtr<CefFileDialogCallback> cb = callback;

    if (mode == FILE_DIALOG_SAVE) {
      NSSavePanel* panel = [NSSavePanel savePanel];
      if (!title.empty()) {
        panel.title = [NSString stringWithUTF8String:title.ToString().c_str()];
      }
      if (!default_file_path.empty()) {
        NSString* p = [NSString stringWithUTF8String:default_file_path.ToString().c_str()];
        panel.nameFieldStringValue = [p lastPathComponent];
      }
      auto finish = ^(NSModalResponse resp) {
        if (resp == NSModalResponseOK && panel.URL.path) {
          std::vector<CefString> paths;
          paths.push_back(panel.URL.path.UTF8String);
          cb->Continue(paths);
        } else {
          cb->Cancel();
        }
      };
      if (win && win.isVisible) {
        [panel beginSheetModalForWindow:win completionHandler:finish];
      } else {
        [panel beginWithCompletionHandler:finish];
      }
      return true;
    }

    NSOpenPanel* panel = [NSOpenPanel openPanel];
    if (!title.empty()) {
      panel.title = [NSString stringWithUTF8String:title.ToString().c_str()];
    }
    panel.allowsMultipleSelection = (mode == FILE_DIALOG_OPEN_MULTIPLE);
    panel.canChooseDirectories = (mode == FILE_DIALOG_OPEN_FOLDER);
    panel.canChooseFiles = (mode != FILE_DIALOG_OPEN_FOLDER);
    auto finish = ^(NSModalResponse resp) {
      if (resp == NSModalResponseOK) {
        std::vector<CefString> paths;
        for (NSURL* u in panel.URLs) {
          if (u.path) {
            paths.push_back(u.path.UTF8String);
          }
        }
        cb->Continue(paths);
      } else {
        cb->Cancel();
      }
    };
    if (win && win.isVisible) {
      [panel beginSheetModalForWindow:win completionHandler:finish];
    } else {
      [panel beginWithCompletionHandler:finish];
    }
    return true;
  }

  // -------------------------------------------------------------------------
  // CefDownloadHandler (auto-save to ~/Downloads or prompt with Save dialog)
  // -------------------------------------------------------------------------
  bool OnBeforeDownload(CefRefPtr<CefBrowser> browser,
                        CefRefPtr<CefDownloadItem> download_item,
                        const CefString& suggested_name,
                        CefRefPtr<CefBeforeDownloadCallback> callback) override {
    (void)browser;
    (void)download_item;
    CEF_REQUIRE_UI_THREAD();
    NSString* suggested = [NSString stringWithUTF8String:suggested_name.ToString().c_str()];
    NSString* dest = unique_download_path(suggested);
    callback->Continue(dest.UTF8String, state().prompt_downloads);
    if (!state().prompt_downloads) {
      auto it = state().panes.find(handle_);
      if (it != state().panes.end() && it->second->callbacks.on_download) {
        it->second->callbacks.on_download(handle_, dest.UTF8String, false, it->second->ctx);
      }
    }
    return true;
  }

  void OnDownloadUpdated(CefRefPtr<CefBrowser> browser,
                         CefRefPtr<CefDownloadItem> download_item,
                         CefRefPtr<CefDownloadItemCallback> callback) override {
    (void)browser;
    (void)callback;
    CEF_REQUIRE_UI_THREAD();
    if (!download_item || !download_item->IsComplete()) {
      return;
    }
    auto it = state().panes.find(handle_);
    if (it != state().panes.end() && it->second->callbacks.on_download) {
      std::string p = download_item->GetFullPath().ToString();
      it->second->callbacks.on_download(handle_, p.c_str(), true, it->second->ctx);
    }
  }

  // -------------------------------------------------------------------------
  // CefPermissionHandler (native macOS permission prompts + localhost clipboard)
  // -------------------------------------------------------------------------
  bool OnShowPermissionPrompt(CefRefPtr<CefBrowser> browser,
                              uint64_t prompt_id,
                              const CefString& requesting_origin,
                              uint32_t requested_permissions,
                              CefRefPtr<CefPermissionPromptCallback> callback) override {
    (void)browser;
    (void)prompt_id;
    CEF_REQUIRE_UI_THREAD();
    std::string origin = requesting_origin.ToString();
    std::string desc = describe_permissions(requested_permissions);
    auto notify = [&](const char* decision) {
      auto it = state().panes.find(handle_);
      if (it != state().panes.end() && it->second->callbacks.on_permission) {
        it->second->callbacks.on_permission(handle_, origin.c_str(), desc.c_str(), decision, it->second->ctx);
      }
    };

    CefURLParts origin_parts;
    bool is_loopback = false;
    if (CefParseURL(origin, origin_parts)) {
      std::string scheme = CefString(&origin_parts.scheme).ToString();
      std::string host = CefString(&origin_parts.host).ToString();
      is_loopback = scheme == "http" &&
                    (host == "127.0.0.1" || host == "localhost" || host == "[::1]" || host == "::1");
    }
    if (is_loopback && requested_permissions == CEF_PERMISSION_TYPE_CLIPBOARD) {
      notify("allow-loopback");
      callback->Continue(CEF_PERMISSION_RESULT_ACCEPT);
      return true;
    }

    NSWindow* win = host_window_for_pane(handle_);
    if (!win || !win.isVisible) {
      notify("deny-hidden");
      callback->Continue(CEF_PERMISSION_RESULT_DENY);
      return true;
    }

    NSAlert* alert = [[NSAlert alloc] init];
    alert.messageText = [NSString stringWithFormat:@"Allow %s to access %s?", origin.c_str(), desc.c_str()];
    [alert addButtonWithTitle:@"Allow"];
    [alert addButtonWithTitle:@"Deny"];
    CefRefPtr<CefPermissionPromptCallback> cb = callback;
    int64_t h = handle_;
    [alert beginSheetModalForWindow:win
                  completionHandler:^(NSModalResponse resp) {
                    bool allowed = (resp == NSAlertFirstButtonReturn);
                    auto it = state().panes.find(h);
                    if (it != state().panes.end() && it->second->callbacks.on_permission) {
                      it->second->callbacks.on_permission(
                          h, origin.c_str(), desc.c_str(), allowed ? "allow" : "deny", it->second->ctx);
                    }
                    cb->Continue(allowed ? CEF_PERMISSION_RESULT_ACCEPT : CEF_PERMISSION_RESULT_DENY);
                  }];
    return true;
  }

  bool OnRequestMediaAccessPermission(CefRefPtr<CefBrowser> browser,
                                      CefRefPtr<CefFrame> frame,
                                      const CefString& requesting_origin,
                                      uint32_t requested_permissions,
                                      CefRefPtr<CefMediaAccessCallback> callback) override {
    (void)browser;
    (void)frame;
    CEF_REQUIRE_UI_THREAD();
    std::string origin = requesting_origin.ToString();
    std::string desc = describe_media_permissions(requested_permissions);
    NSWindow* win = host_window_for_pane(handle_);
    if (!win || !win.isVisible) {
      auto it = state().panes.find(handle_);
      if (it != state().panes.end() && it->second->callbacks.on_permission) {
        it->second->callbacks.on_permission(handle_, origin.c_str(), desc.c_str(), "deny-hidden", it->second->ctx);
      }
      callback->Cancel();
      return true;
    }

    NSAlert* alert = [[NSAlert alloc] init];
    alert.messageText = [NSString stringWithFormat:@"Allow %s to use your %s?", origin.c_str(), desc.c_str()];
    [alert addButtonWithTitle:@"Allow"];
    [alert addButtonWithTitle:@"Deny"];
    CefRefPtr<CefMediaAccessCallback> cb = callback;
    int64_t h = handle_;
    [alert beginSheetModalForWindow:win
                  completionHandler:^(NSModalResponse resp) {
                    bool allowed = (resp == NSAlertFirstButtonReturn);
                    auto it = state().panes.find(h);
                    if (it != state().panes.end() && it->second->callbacks.on_permission) {
                      it->second->callbacks.on_permission(
                          h, origin.c_str(), desc.c_str(), allowed ? "allow" : "deny", it->second->ctx);
                    }
                    if (allowed) {
                      cb->Continue(requested_permissions);
                    } else {
                      cb->Cancel();
                    }
                  }];
    return true;
  }

  // -------------------------------------------------------------------------
  // CefFindHandler (Cmd-F match count & active ordinal callbacks)
  // -------------------------------------------------------------------------
  void OnFindResult(CefRefPtr<CefBrowser> browser,
                    int identifier,
                    int count,
                    const CefRect& selectionRect,
                    int activeMatchOrdinal,
                    bool finalUpdate) override {
    (void)identifier;
    (void)selectionRect;
    CEF_REQUIRE_UI_THREAD();
    auto it = state().panes.find(handle_);
    if (it == state().panes.end() || !it->second->browser ||
        !it->second->browser->IsSame(browser)) {
      return;
    }
    PaneRecord* rec = it->second.get();
    if (rec->callbacks.on_find_result) {
      rec->callbacks.on_find_result(handle_, count, activeMatchOrdinal, finalUpdate, rec->ctx);
    }
  }

  // -------------------------------------------------------------------------
  // CefContextMenuHandler (Open Link in New Rex Pane, Copy Link, Inspect)
  // -------------------------------------------------------------------------
  static constexpr int kMenuOpenLinkInRexPane = MENU_ID_USER_FIRST + 1;
  static constexpr int kMenuCopyLinkAddress = MENU_ID_USER_FIRST + 2;
  static constexpr int kMenuInspectElement = MENU_ID_USER_FIRST + 3;

  void OnBeforeContextMenu(CefRefPtr<CefBrowser> browser,
                           CefRefPtr<CefFrame> frame,
                           CefRefPtr<CefContextMenuParams> params,
                           CefRefPtr<CefMenuModel> model) override {
    (void)browser;
    (void)frame;
    CEF_REQUIRE_UI_THREAD();
    if (!params || !model) {
      return;
    }
    std::string link = params->GetLinkUrl().ToString();
    if (!link.empty()) {
      model->InsertItemAt(0, kMenuOpenLinkInRexPane, "Open Link in New Rex Pane");
      model->InsertItemAt(1, kMenuCopyLinkAddress, "Copy Link Address");
      model->InsertSeparatorAt(2);
    }
    if (model->GetCount() > 0) {
      model->AddSeparator();
    }
    model->AddItem(kMenuInspectElement, "Inspect Element");
  }

  bool OnContextMenuCommand(CefRefPtr<CefBrowser> browser,
                            CefRefPtr<CefFrame> frame,
                            CefRefPtr<CefContextMenuParams> params,
                            int command_id,
                            EventFlags event_flags) override {
    (void)frame;
    (void)event_flags;
    CEF_REQUIRE_UI_THREAD();
    if (!params) {
      return false;
    }
    if (command_id == kMenuOpenLinkInRexPane) {
      std::string link = params->GetLinkUrl().ToString();
      auto it = state().panes.find(handle_);
      if (!link.empty() && it != state().panes.end() && it->second->callbacks.on_open_url_in_pane) {
        it->second->callbacks.on_open_url_in_pane(handle_, link.c_str(), it->second->ctx);
      }
      return true;
    }
    if (command_id == kMenuCopyLinkAddress) {
      std::string link = params->GetLinkUrl().ToString();
      if (!link.empty()) {
        NSPasteboard* pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        [pb setString:[NSString stringWithUTF8String:link.c_str()] forType:NSPasteboardTypeString];
      }
      return true;
    }
    if (command_id == kMenuInspectElement && browser) {
      CefWindowInfo info;
      CefBrowserSettings settings;
      CefPoint inspect_at(params->GetXCoord(), params->GetYCoord());
      browser->GetHost()->ShowDevTools(info, nullptr, settings, inspect_at);
      [NSApp activateIgnoringOtherApps:YES];
      return true;
    }
    return false;
  }

  // -------------------------------------------------------------------------
  // CefRequestHandler (renderer crash notification)
  // -------------------------------------------------------------------------
  void OnRenderProcessTerminated(CefRefPtr<CefBrowser> browser,
                                 TerminationStatus status,
                                 int error_code,
                                 const CefString& error_string) override {
    (void)error_code;
    CEF_REQUIRE_UI_THREAD();
    auto it = state().panes.find(handle_);
    if (it == state().panes.end() || !it->second->browser ||
        !it->second->browser->IsSame(browser)) {
      return;
    }
    PaneRecord* rec = it->second.get();
    if (rec->callbacks.on_render_crash) {
      std::string reason = error_string.ToString();
      if (reason.empty()) {
        reason = "renderer process terminated";
      }
      rec->callbacks.on_render_crash(handle_, static_cast<int>(status), reason.c_str(), rec->ctx);
    }
  }

 private:
  int64_t handle_;
  IMPLEMENT_REFCOUNTING(PaneClient);
};

std::string sanitize_profile_name(const std::string& raw) {
  std::string out;
  for (unsigned char ch : raw) {
    if ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
        (ch >= '0' && ch <= '9') || ch == '-' || ch == '_' || ch == '.') {
      out.push_back(static_cast<char>(ch));
    }
  }
  if (out.empty() || out == "." || out == ".." || out == "default") {
    return "";
  }
  return out;
}

CefRefPtr<CefRequestContext> request_context_for_profile(const std::string& raw_name) {
  std::string name = sanitize_profile_name(raw_name);
  if (name.empty()) {
    return nullptr;  // Use shared default global context.
  }
  RuntimeState& st = state();
  auto it = st.profile_contexts.find(name);
  if (it != st.profile_contexts.end()) {
    return it->second;
  }
  CefRequestContextSettings ctx_settings;
  if (!st.root_cache_path.empty()) {
    std::string dir = st.root_cache_path + "/profiles/" + name;
    NSString* nsDir = [NSString stringWithUTF8String:dir.c_str()];
    NSFileManager* fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:nsDir
        withIntermediateDirectories:YES
                         attributes:@{NSFilePosixPermissions : @(0700)}
                              error:nil];
    [fm setAttributes:@{NSFilePosixPermissions : @(0700)} ofItemAtPath:nsDir error:nil];
    CefString(&ctx_settings.cache_path).FromString(dir);
    ctx_settings.persist_session_cookies = state().persist_session_cookies ? 1 : 0;
  }
  CefRefPtr<CefRequestContext> ctx = CefRequestContext::CreateContext(ctx_settings, nullptr);
  st.profile_contexts[name] = ctx;
  return ctx;
}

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
  CefRefPtr<CefRequestContext> req_ctx = request_context_for_profile(spec.profile_name);
  CefBrowserHost::CreateBrowser(window_info,
                                rec->client,
                                spec.initial_url.empty() ? "about:blank" : spec.initial_url,
                                browser_settings,
                                nullptr,
                                req_ctx);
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
    if (state().remote_debugging_port > 0) {
      command_line->AppendSwitchWithValue("remote-debugging-address", "127.0.0.1");
    }
    // Ad-hoc signed macOS builds change CDHash on every rebuild, causing macOS
    // Login Keychain to repeatedly prompt for "Chromium Safe Storage". Default
    // to Chromium's mock keychain unless opted in via Config (use_keychain or
    // REXCHROME_USE_KEYCHAIN=1).
    if (!state().use_keychain) {
      command_line->AppendSwitch("use-mock-keychain");
    }
    command_line->AppendSwitch("disable-renderer-backgrounding");
    command_line->AppendSwitch("disable-background-timer-throttling");
  }

  void OnScheduleMessagePumpWork(int64_t delay_ms) override {
    if (state().external_pump) {
      schedule_external_work(delay_ms);
    }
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

void cef_bridge_set_quit_callback(CefBridgeQuitRequestedCallback on_quit_requested) {
  state().on_quit_requested = on_quit_requested;
}

void cef_bridge_configure_security(bool use_keychain,
                                   bool persist_session_cookies,
                                   bool prompt_downloads) {
  RuntimeState& st = state();
  st.use_keychain = use_keychain;
  st.persist_session_cookies = persist_session_cookies;
  st.prompt_downloads = prompt_downloads;
}

int cef_bridge_init(int argc,
                    char* const* argv,
                    const char* root_cache_path,
                    int remote_debugging_port,
                    bool external_pump,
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
  st.external_pump = external_pump;
  st.on_ready = on_ready;
  if (on_quit_requested) {
    st.on_quit_requested = on_quit_requested;
  }

  CefMainArgs main_args(argc, const_cast<char**>(argv));
  CefSettings settings;
  settings.no_sandbox = 0;  // Keep Chromium sandbox enabled.
  settings.windowless_rendering_enabled = 0;
  settings.external_message_pump = external_pump ? 1 : 0;
  settings.log_severity = LOGSEVERITY_WARNING;

  if (root_cache_path && root_cache_path[0] != '\0') {
    st.root_cache_path = root_cache_path;
    CefString(&settings.root_cache_path).FromString(root_cache_path);
    CefString(&settings.cache_path).FromString(root_cache_path);
    settings.persist_session_cookies = state().persist_session_cookies ? 1 : 0;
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
  if (external_pump) {
    start_heartbeat_timer();
    schedule_external_work(0);
  }
  return 1;
}

int cef_bridge_is_initialized(void) {
  return state().initialized ? 1 : 0;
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

  while (!st.pending_creations.empty()) {
    PendingBrowserSpec spec = std::move(st.pending_creations.front());
    st.pending_creations.pop_front();
    if (spec.parent_nsview) {
      CFRelease(spec.parent_nsview);
    }
  }

  std::vector<int64_t> handles;
  handles.reserve(st.panes.size());
  for (auto& kv : st.panes) {
    handles.push_back(kv.first);
  }
  for (int64_t h : handles) {
    cef_bridge_close_browser(h);
  }

  maybe_finish_quit();

  // Safety deadline in external_pump mode so app never hangs if a browser stalls closing.
  if (st.initialized && st.external_pump && !st.panes.empty()) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
                     cancel_pump_timers();
                     stop_appkit_runloop();
                   });
  }
}

void cef_bridge_shutdown(void) {
  RuntimeState& st = state();
  if (!st.initialized) {
    return;
  }
  cancel_pump_timers();
  st.profile_contexts.clear();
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
                                  const char* profile_name,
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
  spec.profile_name = profile_name ? profile_name : "";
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
  } else if (!state().context_initialized) {
    auto cb = rec->callbacks.on_before_close;
    void* ctx = rec->ctx;
    state().panes.erase(it);
    if (cb) {
      cb(handle, ctx);
    }
    maybe_finish_quit();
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
  // CEF DevTools requires Chrome runtime style (Alloy style is rejected by CEF 158).
  // Passing default CefWindowInfo opens/focuses Chromium's native DevTools window.
  CefWindowInfo info;
  CefBrowserSettings settings;
  CefPoint inspect_at;
  it->second->browser->GetHost()->ShowDevTools(info, nullptr, settings, inspect_at);
  [NSApp activateIgnoringOtherApps:YES];
}

void cef_bridge_close_devtools(int64_t handle) {
  auto it = state().panes.find(handle);
  if (it != state().panes.end() && it->second->browser) {
    it->second->browser->GetHost()->CloseDevTools();
  }
}

int cef_bridge_has_devtools(int64_t handle) {
  auto it = state().panes.find(handle);
  if (it == state().panes.end() || !it->second->browser) {
    return 0;
  }
  return it->second->browser->GetHost()->HasDevTools() ? 1 : 0;
}

void cef_bridge_notify_screen_changed(int64_t handle) {
  auto it = state().panes.find(handle);
  if (it == state().panes.end() || !it->second->browser) {
    return;
  }
  it->second->browser->GetHost()->NotifyScreenInfoChanged();
}

void cef_bridge_find(int64_t handle, const char* text, bool forward, bool match_case, bool find_next) {
  if (!text || text[0] == '\0') {
    cef_bridge_stop_finding(handle, true);
    return;
  }
  auto it = state().panes.find(handle);
  if (it == state().panes.end() || !it->second->browser) {
    return;
  }
  CefRefPtr<CefBrowserHost> host = it->second->browser->GetHost();
  if (!find_next) {
    host->StopFinding(true);
    host->Find(text, forward, match_case, false);
    host->Find(text, forward, match_case, true);
  } else {
    host->Find(text, forward, match_case, true);
  }
}

void cef_bridge_stop_finding(int64_t handle, bool clear_selection) {
  auto it = state().panes.find(handle);
  if (it == state().panes.end() || !it->second->browser) {
    return;
  }
  it->second->browser->GetHost()->StopFinding(clear_selection);
}

void cef_bridge_set_audio_muted(int64_t handle, bool muted) {
  auto it = state().panes.find(handle);
  if (it == state().panes.end() || !it->second->browser) {
    return;
  }
  it->second->browser->GetHost()->SetAudioMuted(muted);
}

int cef_bridge_is_audio_muted(int64_t handle) {
  auto it = state().panes.find(handle);
  if (it == state().panes.end() || !it->second->browser) {
    return 0;
  }
  return it->second->browser->GetHost()->IsAudioMuted() ? 1 : 0;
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
