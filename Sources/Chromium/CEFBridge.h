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
  void (*on_render_crash)(int64_t handle, int status, const char* reason, void* ctx);
  void (*on_download)(int64_t handle, const char* path, bool complete, void* ctx);
  void (*on_cdp_event)(int64_t handle, const char* method, const char* params_json, void* ctx);
  void (*on_permission)(int64_t handle, const char* origin, const char* permissions, const char* decision, void* ctx);
  void (*on_find_result)(int64_t handle, int count, int active_ordinal, bool final_update, void* ctx);
} CefBridgeCallbacks;

// Must be called before touching NSApplication.shared in Swift/Obj-C so that
// NSApp is a RexChromeApplication conforming to CefAppProtocol.
// Does NOT load CEF or spawn any helper processes.
void cef_bridge_prepare_application(void);

// Registers the quit callback invoked on Cmd-Q / SIGINT / SIGTERM before CEF is initialized.
void cef_bridge_set_quit_callback(CefBridgeQuitRequestedCallback on_quit_requested);

// Configures optional CEF security policies before cef_bridge_init().
void cef_bridge_configure_security(bool use_keychain,
                                   bool persist_session_cookies,
                                   bool prompt_downloads);

// Lazily loads Chromium Embedded Framework from Contents/Frameworks and initializes CEF.
// - remote_debugging_port <= 0 disables TCP CDP (in-process CDP still works).
//   When > 0, binds strictly to 127.0.0.1.
// - external_pump == true integrates CEF into an already-running AppKit [NSApp run] loop
//   via OnScheduleMessagePumpWork + CefDoMessageLoopWork (enabling true lazy init).
// - external_pump == false expects the caller to invoke cef_bridge_run_message_loop().
// Returns 1 on success, 0 on failure.
int cef_bridge_init(int argc,
                    char* const* argv,
                    const char* root_cache_path,
                    int remote_debugging_port,
                    bool external_pump,
                    CefBridgeReadyCallback on_ready,
                    CefBridgeQuitRequestedCallback on_quit_requested);

// Returns 1 if CEF has been initialized in this process, 0 otherwise.
int cef_bridge_is_initialized(void);

// Runs the native macOS AppKit / CEF message loop (when external_pump == false).
void cef_bridge_run_message_loop(void);

// Closes all open CEF browsers and exits the active message loop cleanly.
void cef_bridge_request_quit(void);

// Shuts down CEF and unloads the framework (no-op if CEF was never initialized).
void cef_bridge_shutdown(void);

// Returns static version info string (CEF + Chromium version).
const char* cef_bridge_version_string(void);

// Creates a native GPU-accelerated Alloy CEF browser embedded as a child NSView
// inside parent_nsview. profile_name NULL/""/"default" uses the shared default
// profile; any other name creates/reuses an isolated CefRequestContext under
// <root_cache_path>/profiles/<profile_name>. Returns a positive handle ID.
int64_t cef_bridge_create_browser(void* parent_nsview,
                                  int width,
                                  int height,
                                  const char* initial_url,
                                  const char* profile_name,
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
int cef_bridge_has_devtools(int64_t handle);
void cef_bridge_notify_screen_changed(int64_t handle);
void cef_bridge_find(int64_t handle, const char* text, bool forward, bool match_case, bool find_next);
void cef_bridge_stop_finding(int64_t handle, bool clear_selection);
void cef_bridge_set_audio_muted(int64_t handle, bool muted);
int cef_bridge_is_audio_muted(int64_t handle);

// Sends an in-process Chrome DevTools Protocol method call directly to the
// browser (no TCP debugging port required; works even when window is hidden).
int cef_bridge_send_cdp(int64_t handle,
                        const char* method,
                        const char* params_json,
                        CefBridgeCDPCallback callback,
                        void* ctx);

#ifdef __cplusplus
}
#endif

#endif  // REXCHROME_CEF_BRIDGE_H_
