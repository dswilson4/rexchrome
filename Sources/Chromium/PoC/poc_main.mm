// Phase 1 Proof of Concept: Minimal standalone native macOS AppKit + CEF Alloy
// browser window (zero Rex dependency, zero Electron, zero offscreen rendering).

#import <AppKit/AppKit.h>

#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <string>

#include "Sources/Chromium/CEFBridge.h"

static NSWindow* g_window = nil;
static NSView* g_container = nil;
static int64_t g_browser_handle = 0;
static std::string g_initial_url = "about:blank";
static int g_auto_exit_seconds = 0;
static bool g_cdp_checked = false;

@interface PoCWindowDelegate : NSObject <NSWindowDelegate>
@end

@implementation PoCWindowDelegate

- (void)windowDidResize:(NSNotification*)notification {
  (void)notification;
  if (g_container && g_browser_handle > 0) {
    NSRect b = g_container.bounds;
    cef_bridge_resize_browser(g_browser_handle, (int)b.size.width, (int)b.size.height);
  }
}

- (BOOL)windowShouldClose:(NSWindow*)sender {
  (void)sender;
  cef_bridge_request_quit();
  return NO;
}

@end

static PoCWindowDelegate* g_delegate = nil;

static void on_cdp_eval(bool success, const char* result_json, void* ctx) {
  (void)ctx;
  fprintf(stderr, "[cefpoc] in-process CDP Runtime.evaluate success=%d result=%s\n",
          success ? 1 : 0, result_json ? result_json : "");
  fflush(stderr);
}

static void on_load_end(int64_t handle, int http_status, void* ctx) {
  (void)ctx;
  fprintf(stderr, "[cefpoc] OnLoadEnd handle=%lld status=%d\n", (long long)handle, http_status);
  fflush(stderr);
  if (!g_cdp_checked) {
    g_cdp_checked = true;
    const char* params =
        "{\"expression\":\"JSON.stringify({title:document.title,url:location.href,dpr:window.devicePixelRatio,ua:navigator.userAgent,w:window.innerWidth,h:window.innerHeight})\",\"returnByValue\":true}";
    cef_bridge_send_cdp(handle, "Runtime.evaluate", params, on_cdp_eval, nullptr);
  }
}

static void on_title_change(int64_t handle, const char* title, void* ctx) {
  (void)handle;
  (void)ctx;
  if (g_window && title) {
    g_window.title = [NSString stringWithUTF8String:title];
  }
}

static void on_before_close(int64_t handle, void* ctx) {
  (void)handle;
  (void)ctx;
  fprintf(stderr, "[cefpoc] OnBeforeClose\n");
  fflush(stderr);
  if (g_window) {
    [g_window orderOut:nil];
    [g_window close];
    g_window = nil;
  }
}

static void on_cef_ready(void) {
  NSRect rect = NSMakeRect(160, 140, 1024, 720);
  g_window = [[NSWindow alloc]
      initWithContentRect:rect
                styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                           NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable)
                  backing:NSBackingStoreBuffered
                    defer:NO];
  g_window.title = @"RexChrome CEF Phase 1 PoC";
  g_window.releasedWhenClosed = NO;

  g_delegate = [[PoCWindowDelegate alloc] init];
  g_window.delegate = g_delegate;

  g_container = [[NSView alloc] initWithFrame:g_window.contentView.bounds];
  g_container.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  [g_window.contentView addSubview:g_container];
  [g_window makeKeyAndOrderFront:nil];

  CefBridgeCallbacks cbs = {};
  cbs.on_load_end = on_load_end;
  cbs.on_title_change = on_title_change;
  cbs.on_before_close = on_before_close;

  g_browser_handle = cef_bridge_create_browser((__bridge void*)g_container,
                                               (int)g_container.bounds.size.width,
                                               (int)g_container.bounds.size.height,
                                               g_initial_url.c_str(),
                                               nullptr,
                                               cbs,
                                               nullptr);
  fprintf(stderr, "[cefpoc] created browser handle=%lld url=%s (%s)\n",
          (long long)g_browser_handle, g_initial_url.c_str(), cef_bridge_version_string());
  fflush(stderr);

  if (g_auto_exit_seconds > 0) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)g_auto_exit_seconds * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
                     fprintf(stderr, "[cefpoc] auto-exit timer fired after %ds\n", g_auto_exit_seconds);
                     fflush(stderr);
                     cef_bridge_request_quit();
                   });
  }
}

int main(int argc, char* argv[]) {
  @autoreleasepool {
    int cdp_port = 0;
    for (int i = 1; i < argc; i++) {
      std::string arg(argv[i]);
      if (arg.rfind("--url=", 0) == 0) {
        g_initial_url = arg.substr(6);
      } else if (arg == "--url" && i + 1 < argc) {
        g_initial_url = argv[++i];
      } else if (arg.rfind("--auto-exit=", 0) == 0) {
        g_auto_exit_seconds = std::atoi(arg.substr(12).c_str());
      } else if (arg == "--auto-exit" && i + 1 < argc) {
        g_auto_exit_seconds = std::atoi(argv[++i]);
      } else if (arg.rfind("--cdp-port=", 0) == 0) {
        cdp_port = std::atoi(arg.substr(11).c_str());
      } else if (arg == "--cdp-port" && i + 1 < argc) {
        cdp_port = std::atoi(argv[++i]);
      }
    }

    cef_bridge_prepare_application();
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];

    NSString* cacheDir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"rexchrome-poc-profile"];
    [[NSFileManager defaultManager] createDirectoryAtPath:cacheDir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];

    if (!cef_bridge_init(argc, argv, cacheDir.UTF8String, cdp_port, false, on_cef_ready, nullptr)) {
      fprintf(stderr, "[cefpoc] cef_bridge_init failed\n");
      return 1;
    }

    // Handle SIGINT/SIGTERM gracefully on main thread.
    signal(SIGINT, SIG_IGN);
    signal(SIGTERM, SIG_IGN);
    dispatch_source_t sigint = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(sigint, ^{ cef_bridge_request_quit(); });
    dispatch_resume(sigint);
    dispatch_source_t sigterm = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(sigterm, ^{ cef_bridge_request_quit(); });
    dispatch_resume(sigterm);

    cef_bridge_run_message_loop();
    cef_bridge_shutdown();
    fprintf(stderr, "[cefpoc] clean shutdown complete\n");
    return 0;
  }
}
