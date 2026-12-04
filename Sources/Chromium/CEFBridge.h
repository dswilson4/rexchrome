#ifndef REXCHROME_CEF_BRIDGE_H_
#define REXCHROME_CEF_BRIDGE_H_

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*CefBridgeReadyCallback)(void);
typedef void (*CefBridgeQuitRequestedCallback)(void);
typedef void (*CefBridgeCDPCallback)(bool success, const char* result_json, void* ctx);

typedef struct {
  void (*on_created)(int64_t handle, void* ctx);
  void (*on_loading_state)(int64_t handle, bool is_loading, bool can_go_back, bool can_go_forward, void* ctx);
  void (*on_load_end)(int64_t handle, int http_status, void* ctx);
  void (*on_load_error)(int64_t handle, int error_code, const char* error_text, const char* failed_url, void* ctx);
  void (*on_address_change)(int64_t handle, const char* url, void* ctx);
  void (*on_title_change)(int64_t handle, const char* title, void* ctx);
  void (*on_before_close)(int64_t handle, void* ctx);
  void (*on_got_focus)(int64_t handle, void* ctx);
  void (*on_open_url_in_pane)(int64_t handle, const char* url, void* ctx);
} CefBridgeCallbacks;

// Must be called before touching NSApplication.shared in Swift/Obj-C so that
// NSApp is a RexChromeApplication conforming to CefAppProtocol.
void cef_bridge_prepare_application(void);

// Loads Chromium Embedded Framework from Contents/Frameworks and initializes CEF.
// remote_debugging_port <= 0 disables TCP CDP (in-process CDP still works).
// When > 0, binds strictly to 127.0.0.1.
// Returns 1 on success, 0 on failure.
int cef_bridge_init(int argc,
                    char* const* argv,
                    const char* root_cache_path,
                    int remote_debugging_port,
                    CefBridgeReadyCallback on_ready,
                    CefBridgeQuitRequestedCallback on_quit_requested);

// Runs the native macOS AppKit / CEF message loop (blocks until quit).
void cef_bridge_run_message_loop(void);

// Closes all open browsers and exits the message loop cleanly once closed.
void cef_bridge_request_quit(void);

// Shuts down CEF and unloads the framework. Call after run_message_loop returns.
void cef_bridge_shutdown(void);

// Returns static version info string (CEF + Chromium version).
const char* cef_bridge_version_string(void);

// Creates a native GPU-accelerated Alloy CEF browser embedded as a child NSView
// inside parent_nsview. Returns a positive handle ID.
int64_t cef_bridge_create_browser(void* parent_nsview,
                                  int width,
                                  int height,
                                  const char* initial_url,
                                  CefBridgeCallbacks callbacks,
                                  void* ctx);

void cef_bridge_close_browser(int64_t handle);
void cef_bridge_resize_browser(int64_t handle, int width, int height);
void cef_bridge_load_url(int64_t handle, const char* url);
void cef_bridge_go_back(int64_t handle);
void cef_bridge_go_forward(int64_t handle);
void cef_bridge_reload(int64_t handle, bool ignore_cache);
void cef_bridge_set_focus(int64_t handle, bool focus);
void cef_bridge_set_zoom_level(int64_t handle, double level);
double cef_bridge_get_zoom_level(int64_t handle);
void cef_bridge_show_devtools(int64_t handle);
void cef_bridge_close_devtools(int64_t handle);

// Sends an in-process Chrome DevTools Protocol method call directly to the
// browser (no TCP debugging port required; works even when window is hidden).
// Returns 1 if dispatched (callback will fire on UI thread), 0 on immediate error.
int cef_bridge_send_cdp(int64_t handle,
                        const char* method,
                        const char* params_json,
                        CefBridgeCDPCallback callback,
                        void* ctx);

#ifdef __cplusplus
}
#endif

#endif  // REXCHROME_CEF_BRIDGE_H_
