#!/bin/bash
# Repeatable end-to-end integration test suite for rexchrome.
# Runs in an isolated REXCHROME_DIR, dedicated HTTP/CDP ports, and a temporary
# Rex session so it never interferes with an active RexChrome installation.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
APP="${REXCHROME_APP:-$ROOT/build/RexChrome.app}"
CLI="$ROOT/bin/rexchrome"
POC_APP="$ROOT/build/cmake/CefPoC.app"

export REXCHROME_DIR="$(mktemp -d /tmp/rexchrome-e2e-state.XXXXXX)"
export REXCHROME_PORT="${REXCHROME_E2E_PORT:-18873}"
export REXCHROME_CDP_PORT="${REXCHROME_E2E_CDP_PORT:-9239}"
export REXCHROME_APP="$APP"

SESS_ID=""
FIXTURE_PID=""
HOST_PID=""
TMP_PNG="$(mktemp /tmp/rexchrome-e2e-shot.XXXXXX).png"
TMP_FULL_PNG="$(mktemp /tmp/rexchrome-e2e-fullshot.XXXXXX).png"
TMP_PDF="$(mktemp /tmp/rexchrome-e2e-out.XXXXXX).pdf"
rm -f "$TMP_PNG" "$TMP_FULL_PNG" "$TMP_PDF"
DL_PREFIX="rexchrome-e2e-dl-$$"

cleanup() {
  set +e
  if [ -n "$HOST_PID" ]; then
    kill -TERM "$HOST_PID" 2>/dev/null
    for _ in $(seq 1 30); do kill -0 "$HOST_PID" 2>/dev/null || break; sleep 0.1; done
  fi
  if [ -n "$SESS_ID" ]; then
    rex session kill "$SESS_ID" >/dev/null 2>&1
  fi
  if [ -n "$FIXTURE_PID" ]; then
    kill "$FIXTURE_PID" 2>/dev/null
  fi
  rm -rf "$REXCHROME_DIR" "$TMP_PNG" "$TMP_FULL_PNG" "$TMP_PDF" "$HOME/Downloads/${DL_PREFIX}"*
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

echo "=== 1. Unit tests (GeometryTests) ==="
make -C "$ROOT" test
pass "Geometry unit tests"

echo "=== 2. Build check ==="
make -C "$ROOT" build build-poc >/dev/null
pass "App bundles built up to date"

echo "=== 3. Starting local multi-threaded E2E fixture server ==="
FIXTURE_PORT_FILE="$REXCHROME_DIR/fixture_port"
python3 - "$FIXTURE_PORT_FILE" "$DL_PREFIX" <<'PY' &
import http.server, socketserver, sys
port_file, dl_prefix = sys.argv[1], sys.argv[2]

PAGES = {
    "/page1": """<!doctype html><html><head><title>E2E Page One</title></head><body>
<h1>E2E Fixture</h1>
<input id="q" placeholder="Enter query" />
<button id="go" onclick="document.getElementById('status').textContent='clicked:'+document.getElementById('q').value; console.log('clicked-log'); console.warn('clicked-warn'); console.error('clicked-err'); fetch('/api/ok'); fetch('/api/fail');">Run</button>
<a id="next" href="/page2">Next Page</a>
<a id="dl" href="/download" download>Download</a>
<button id="oauth" onclick="window.__pop = window.open('/oauth-cb', 'oauth', 'width=420,height=480');">OAuth</button>
<div id="status">idle</div>
<div id="oauth-out">none</div>
<script>
window.addEventListener('message', e => { if (e.data && e.data.token) document.getElementById('oauth-out').textContent = e.data.token; });
window.addEventListener('beforeunload', e => { e.preventDefault(); e.returnValue = ''; });
setTimeout(() => { throw new Error('e2e-uncaught'); }, 150);
</script>
</body></html>""",
    "/page2": """<!doctype html><html><head><title>E2E Page Two</title></head><body>
<h1>Second Page</h1>
<div id="p2">page-two-ok</div>
</body></html>""",
    "/oauth-cb": """<!doctype html><html><head><title>OAuth Done</title></head><body>
<script>if (window.opener) window.opener.postMessage({token: 'e2e-oauth-token'}, '*'); setTimeout(() => window.close(), 120);</script>
</body></html>""",
    "/profile": """<!doctype html><html><head><title>Profile Isolation</title></head><body><h1>Profile</h1></body></html>""",
    "/ticker": """<!doctype html><html><head><title>Ticker</title></head><body>
<script>window.__last = Date.now(); setInterval(() => { window.__last = Date.now(); }, 50);</script>
</body></html>""",
    "/perm": """<!doctype html><html><head><title>Perms</title></head><body>
<button id="geo" onclick="navigator.geolocation.getCurrentPosition(()=>{window.__geo='ok'}, e=>{window.__geo='denied:'+e.code}); Notification.requestPermission().then(p=>{window.__notif=p});">Geo</button>
<button id="clip" onclick="navigator.clipboard.writeText('clip-e2e').then(()=>navigator.clipboard.readText()).then(t=>{window.__clip='ok:'+t}).catch(e=>{window.__clip='err:'+e.name});">Clip</button>
</body></html>""",
    "/tall": """<!doctype html><html><head><title>Tall & Find</title></head><body style="margin:0;">
<div style="height:2400px; padding:24px; background:linear-gradient(#111,#334);">
  <p>First rexchrome-needle here</p>
  <div style="height:1000px;"></div>
  <p>Second rexchrome-needle here</p>
  <div style="height:1000px;"></div>
  <p>Third rexchrome-needle here</p>
  <button id="slow-btn" onclick="fetch('/api/slow').then(r=>r.text()).then(t=>{document.getElementById('slow-out').textContent=t;});">Slow</button>
  <div id="slow-out">pending</div>
</div>
</body></html>""",
}

import time as _time
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        if self.path == "/api/slow":
            _time.sleep(0.6)
            body = b"slow-done"
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path == "/download":
            body = b"rexchrome-download-payload\n"
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Disposition", f'attachment; filename="{dl_prefix}.txt"')
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path == "/api/ok":
            body = b'{"ok":true}'
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path == "/api/fail":
            body = b'{"error":"boom"}'
            self.send_response(500)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)
            return
        body = PAGES.get(self.path, "<h1>404</h1>").encode()
        self.send_response(200 if self.path in PAGES else 404)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

srv = S(("127.0.0.1", 0), H)
open(port_file, "w").write(str(srv.server_address[1]))
srv.serve_forever()
PY
FIXTURE_PID=$!
disown "$FIXTURE_PID" 2>/dev/null || true
for _ in $(seq 1 50); do [ -s "$FIXTURE_PORT_FILE" ] && break; sleep 0.1; done
FPORT="$(cat "$FIXTURE_PORT_FILE")"
BASE="http://127.0.0.1:$FPORT"
pass "Fixture server listening on $BASE"

echo "=== 4. Standalone Phase 1 CefPoC smoke test ==="
POC_LOG="$REXCHROME_DIR/poc.log"
"$POC_APP/Contents/MacOS/CefPoC" --url="$BASE/page2" --auto-exit=3 >"$POC_LOG" 2>&1 || true
grep -q "Runtime.evaluate success=1" "$POC_LOG" || { cat "$POC_LOG"; fail "CefPoC CDP eval did not succeed"; }
sleep 0.5
POC_ORPHANS="$({ pgrep -f "CefPoC Helper" || true; } | wc -l | tr -d ' ')"
[ "$POC_ORPHANS" = "0" ] || fail "CefPoC left $POC_ORPHANS orphan helpers"
pass "CefPoC standalone CDP eval ok and 0 orphan helpers"

echo "=== 5. Creating isolated Rex session ==="
SESS_ID="$(rex session new rexchrome-e2e --json | jq -r '.session_id')"
[ -n "$SESS_ID" ] && [ "$SESS_ID" != "null" ] || fail "Failed to create Rex session"
pass "Created Rex session $SESS_ID"

echo "=== 6. Lazy CEF isolation (WebKit-only launch) ==="
WK_ID="$("$CLI" open --tab --focus=false -s "$SESS_ID" --engine webkit "$BASE/page2")"
sleep 0.5
HEALTH_WK="$(curl -s -X POST "http://127.0.0.1:$REXCHROME_PORT/health" -H 'content-type: application/json' -H "x-rexchrome-token: $(cat "$REXCHROME_DIR/token")" -d '{}')"
HOST_PID="$(jq -r '.pid' <<<"$HEALTH_WK")"
[ "$(jq -r '.cef_initialized' <<<"$HEALTH_WK")" = "false" ] || fail "CEF initialized unexpectedly on WebKit-only launch: $HEALTH_WK"
CEF_LOADED="$({ lsof -p "$HOST_PID" 2>/dev/null || true; } | grep -c 'Chromium Embedded Framework' || true)"
[ "$CEF_LOADED" = "0" ] || fail "CEF framework loaded on WebKit-only launch ($CEF_LOADED entries)"
WK_TITLE="$("$CLI" eval -b "$WK_ID" 'document.title' | jq -r .)"
[ "$WK_TITLE" = "E2E Page Two" ] || fail "WebKit eval returned unexpected title: $WK_TITLE"
pass "WebKit-only launch: cef_initialized=false, 0 CEF dylibs, WebKit eval ok"

echo "=== 7. Dual-engine coexistence + Chromium off-screen CDP automation ==="
CEF_ID="$("$CLI" open --tab --focus=false -s "$SESS_ID" --engine chromium "$BASE/page1")"
sleep 0.6
HEALTH_BOTH="$(curl -s -X POST "http://127.0.0.1:$REXCHROME_PORT/health" -H 'content-type: application/json' -H "x-rexchrome-token: $(cat "$REXCHROME_DIR/token")" -d '{}')"
[ "$(jq -r '.cef_initialized' <<<"$HEALTH_BOTH")" = "true" ] || fail "CEF failed to initialize lazily"
[ "$(jq -r '.panels' <<<"$HEALTH_BOTH")" = "2" ] || fail "Expected 2 dual-engine panels"

SNAP="$("$CLI" snapshot -b "$CEF_ID" --json)"
grep -q "E2E Fixture" <<<"$SNAP" || fail "Snapshot missing content"
"$CLI" type -b "$CEF_ID" --clear "#q" "hello-rexchrome" >/dev/null
"$CLI" click -b "$CEF_ID" "#go" >/dev/null
"$CLI" wait -b "$CEF_ID" --text "clicked:hello-rexchrome" --timeout 10 >/dev/null
"$CLI" press -b "$CEF_ID" escape
SHOT_OUT="$("$CLI" screenshot -b "$CEF_ID" "$TMP_PNG")"
[ -s "$SHOT_OUT" ] || fail "Screenshot missing or empty"
pass "Dual-engine + snapshot/type/click/wait/press/screenshot (off-screen CDP)"

echo "=== 8. Console & network telemetry ring buffers ==="
sleep 0.5
CONS_ALL="$("$CLI" console -b "$CEF_ID" --json)"
CONS_ERR="$("$CLI" console -b "$CEF_ID" --errors --json)"
grep -q "clicked-log" <<<"$CONS_ALL" || fail "console missing log entry"
grep -q "e2e-uncaught" <<<"$CONS_ERR" || fail "console --errors missing uncaught exception"
NET_ERR="$("$CLI" network -b "$CEF_ID" --errors --json)"
grep -q "/api/fail" <<<"$NET_ERR" || fail "network --errors missing HTTP 500"
"$CLI" console -b "$CEF_ID" --clear >/dev/null
[ "$(jq '.entries | length' <<<"$("$CLI" console -b "$CEF_ID" --json)")" = "0" ] || fail "console --clear failed"
"$CLI" network -b "$CEF_ID" --clear >/dev/null
[ "$(jq '.requests | length' <<<"$("$CLI" network -b "$CEF_ID" --json)")" = "0" ] || fail "network --clear failed"
pass "Console & network ring buffers (--errors, --clear)"

echo "=== 9. OAuth popup + DevTools open/close + file download ==="
"$CLI" click -b "$CEF_ID" "#oauth" >/dev/null
"$CLI" wait -b "$CEF_ID" --text "e2e-oauth-token" --timeout 10 >/dev/null
sleep 0.4
POP_CLOSED="$("$CLI" eval -b "$CEF_ID" 'Boolean(window.__pop && window.__pop.closed)')"
[ "$POP_CLOSED" = "true" ] || fail "OAuth popup did not close cleanly"

DT_OPEN="$("$CLI" devtools -b "$CEF_ID")"
[ "$(jq -r '.has_devtools' <<<"$DT_OPEN")" = "true" ] || fail "DevTools did not open: $DT_OPEN"
DT_CLOSE="$("$CLI" devtools -b "$CEF_ID" --close)"
[ "$(jq -r '.has_devtools' <<<"$DT_CLOSE")" = "false" ] || fail "DevTools did not close: $DT_CLOSE"

"$CLI" click -b "$CEF_ID" "#dl" >/dev/null
DL_OK=0
for _ in $(seq 1 30); do
  if ls "$HOME/Downloads/${DL_PREFIX}"* >/dev/null 2>&1; then DL_OK=1; break; fi
  sleep 0.1
done
[ "$DL_OK" = "1" ] || fail "Download did not land in ~/Downloads"
pass "OAuth popup, DevTools open/close, and auto-download to ~/Downloads"

echo "=== 10. Navigation through beforeunload, back/forward/reload, crash recovery ==="
"$CLI" nav -b "$CEF_ID" "$BASE/page2" >/dev/null
[ "$("$CLI" eval -b "$CEF_ID" 'document.title' | jq -r .)" = "E2E Page Two" ] || fail "nav through beforeunload failed"
"$CLI" back -b "$CEF_ID" >/dev/null
"$CLI" forward -b "$CEF_ID" >/dev/null
"$CLI" reload -b "$CEF_ID" --hard >/dev/null
"$CLI" nav -b "$CEF_ID" "chrome://crash" >/dev/null 2>&1 || true
sleep 0.5
"$CLI" nav -b "$CEF_ID" "$BASE/page2" >/dev/null
[ "$("$CLI" eval -b "$CEF_ID" 'document.getElementById("p2").textContent' | jq -r .)" = "page-two-ok" ] || fail "post-crash recovery failed"
pass "beforeunload nav, back/forward/hard-reload, and chrome://crash recovery"

echo "=== 11. Deterministic CDP targetId & optional Playwright attach ==="
CDP_INFO="$("$CLI" cdp -b "$CEF_ID")"
TID="$(jq -r '.target_id' <<<"$CDP_INFO")"
[ -n "$TID" ] && [ "$TID" != "null" ] || fail "missing deterministic target_id: $CDP_INFO"
curl -s "http://127.0.0.1:$REXCHROME_CDP_PORT/json/list" | jq -e --arg id "$TID" 'any(.[]; .id == $id)' >/dev/null \
  || fail "target_id $TID not found on /json/list"
RAW_CDP="$("$CLI" cdp -b "$CEF_ID" Runtime.evaluate '{"expression":"21*2","returnByValue":true}')"
[ "$(jq -r '.result.result.value' <<<"$RAW_CDP")" = "42" ] || fail "raw CDP call failed: $RAW_CDP"
if command -v node >/dev/null 2>&1 && node -e "require(process.env.PLAYWRIGHT_CORE_PATH || 'playwright-core')" >/dev/null 2>&1; then
  node - "$REXCHROME_CDP_PORT" <<'JS'
const { chromium } = require(process.env.PLAYWRIGHT_CORE_PATH || 'playwright-core');
(async () => {
  const browser = await chromium.connectOverCDP(`http://127.0.0.1:${process.argv[2]}`);
  const pages = browser.contexts().flatMap(c => c.pages());
  if (pages.length < 1) throw new Error('expected at least 1 CDP page');
  const title = await pages[0].title();
  if (!title) throw new Error('empty page title over Playwright CDP');
  await browser.close();
})().catch(e => { console.error(e); process.exit(1); });
JS
  pass "Deterministic CDP targetId ($TID), raw CDP, and Playwright connectOverCDP"
else
  pass "Deterministic CDP targetId ($TID) & raw CDP execution (playwright-core not installed; skipped)"
fi

echo "=== 12. Named profile storage isolation ==="
P_A="$("$CLI" open --tab --focus=false -s "$SESS_ID" --profile e2e-alpha "$BASE/profile")"
P_B="$("$CLI" open --tab --focus=false -s "$SESS_ID" --profile e2e-beta "$BASE/profile")"
"$CLI" eval -b "$P_A" 'localStorage.setItem("who", "alpha")' >/dev/null
"$CLI" eval -b "$P_B" 'localStorage.setItem("who", "beta")' >/dev/null
[ "$("$CLI" eval -b "$P_A" 'localStorage.getItem("who")' | jq -r .)" = "alpha" ] || fail "alpha storage mismatch"
[ "$("$CLI" eval -b "$P_B" 'localStorage.getItem("who")' | jq -r .)" = "beta" ] || fail "beta storage mismatch"
pass "Named profile isolation (e2e-alpha vs e2e-beta)"

echo "=== 13. Permission handler (hidden deny + loopback clipboard) ==="
PERM_ID="$("$CLI" open --tab --focus=false -s "$SESS_ID" "$BASE/perm")"
"$CLI" click -b "$PERM_ID" "#geo" >/dev/null
sleep 0.5
"$CLI" click -b "$PERM_ID" "#clip" >/dev/null
sleep 0.5
[ "$("$CLI" eval -b "$PERM_ID" 'window.__notif' | jq -r .)" = "denied" ] || fail "hidden notif not denied"
[[ "$("$CLI" eval -b "$PERM_ID" 'window.__geo' | jq -r .)" == denied:* ]] || fail "hidden geo not denied"
[ "$("$CLI" eval -b "$PERM_ID" 'window.__clip' | jq -r .)" = "ok:clip-e2e" ] || fail "loopback clipboard failed"
grep -q "deny-hidden" "$REXCHROME_DIR/rexchrome.log" || fail "deny-hidden missing from log"
pass "Permission handler (hidden deny + loopback clipboard allow)"

echo "=== 14. Lifecycle policies (throttle, keep-alive, suspend/resume) ==="
POL_ID="$("$CLI" open --tab --focus=false -s "$SESS_ID" --policy throttle "$BASE/ticker")"
sleep 0.4
[ "$(jq -r '.throttled' <<<"$("$CLI" info -b "$POL_ID" --json)")" = "true" ] || fail "throttle policy did not freeze hidden pane"
sleep 1.1
GAP_FROZEN="$("$CLI" eval -b "$POL_ID" 'Date.now() - window.__last')"
[ "$GAP_FROZEN" -ge 700 ] || fail "expected frozen timer gap >= 700ms, got ${GAP_FROZEN}ms"
"$CLI" policy -b "$POL_ID" keep-alive >/dev/null
sleep 0.3
GAP_ACTIVE="$("$CLI" eval -b "$POL_ID" 'Date.now() - window.__last')"
[ "$GAP_ACTIVE" -lt 300 ] || fail "expected active timer gap < 300ms, got ${GAP_ACTIVE}ms"
"$CLI" suspend -b "$POL_ID" >/dev/null
if "$CLI" eval -b "$POL_ID" '1+1' >/dev/null 2>&1; then fail "eval succeeded on suspended pane"; fi
"$CLI" resume -b "$POL_ID" >/dev/null
[ "$("$CLI" eval -b "$POL_ID" 'document.title' | jq -r .)" = "Ticker" ] || fail "resume did not reload page"
pass "Lifecycle policies (throttle gap=${GAP_FROZEN}ms, active=${GAP_ACTIVE}ms, suspend/resume)"

echo "=== 15. Find-in-page (find, --next, --clear) ==="
"$CLI" nav -b "$CEF_ID" "$BASE/tall" >/dev/null
FIND1="$("$CLI" find -b "$CEF_ID" "rexchrome-needle")"
[ "$(jq -r '.matches' <<<"$FIND1")" = "3" ] || fail "expected 3 find matches, got $FIND1"
[ "$(jq -r '.active' <<<"$FIND1")" = "1" ] || fail "expected active match 1, got $FIND1"
FIND2="$("$CLI" find -b "$CEF_ID" --next "rexchrome-needle")"
[ "$(jq -r '.active' <<<"$FIND2")" = "2" ] || fail "expected active match 2 after --next, got $FIND2"
FIND_CLR="$("$CLI" find -b "$CEF_ID" --clear)"
[ "$(jq -r '.matches' <<<"$FIND_CLR")" = "0" ] || fail "expected 0 matches after --clear, got $FIND_CLR"
pass "Find-in-page (3 matches, next -> 2, clear -> 0)"

echo "=== 16. Audio mute/unmute & download metadata ==="
MUTE_ON="$("$CLI" mute -b "$CEF_ID" --json)"
[ "$(jq -r '.muted' <<<"$MUTE_ON")" = "true" ] || fail "mute failed: $MUTE_ON"
MUTE_OFF="$("$CLI" unmute -b "$CEF_ID" --json)"
[ "$(jq -r '.muted' <<<"$MUTE_OFF")" = "false" ] || fail "unmute failed: $MUTE_OFF"
[[ "$(jq -r '.last_download' <<<"$MUTE_OFF")" == *"${DL_PREFIX}"* ]] || fail "last_download missing from info: $MUTE_OFF"
pass "Audio mute/unmute toggle & last_download metadata"

echo "=== 17. Full-page screenshot & PDF export ==="
"$CLI" screenshot -b "$CEF_ID" "$TMP_PNG" >/dev/null
"$CLI" screenshot -b "$CEF_ID" --full-page "$TMP_FULL_PNG" >/dev/null
H_VIEW="$(sips -g pixelHeight "$TMP_PNG" | awk '/pixelHeight/{print $2}')"
H_FULL="$(sips -g pixelHeight "$TMP_FULL_PNG" | awk '/pixelHeight/{print $2}')"
[ "$H_FULL" -gt "$H_VIEW" ] || fail "expected full-page height ($H_FULL) > viewport height ($H_VIEW)"
PDF_OUT="$("$CLI" pdf -b "$CEF_ID" "$TMP_PDF")"
[ -s "$PDF_OUT" ] || fail "PDF export empty or missing"
head -c 5 "$PDF_OUT" | grep -q '%PDF-' || fail "PDF header missing"
pass "Full-page screenshot (${H_FULL}px > ${H_VIEW}px) & PDF export ($(wc -c < "$PDF_OUT" | tr -d ' ') bytes)"

echo "=== 18. wait --network-idle ==="
"$CLI" eval -b "$CEF_ID" 'document.getElementById("slow-btn").click()' >/dev/null
T0="$(python3 -c 'import time; print(int(time.time()*1000))')"
"$CLI" wait -b "$CEF_ID" --network-idle 400 --timeout 10 >/dev/null
T1="$(python3 -c 'import time; print(int(time.time()*1000))')"
ELAPSED="$((T1 - T0))"
SLOW_OUT="$("$CLI" eval -b "$CEF_ID" 'document.getElementById("slow-out").textContent' | jq -r .)"
[ "$SLOW_OUT" = "slow-done" ] || fail "expected slow-done after --network-idle, got $SLOW_OUT"
[ "$ELAPSED" -ge 800 ] || fail "expected --network-idle elapsed >= 800ms, got ${ELAPSED}ms"
pass "wait --network-idle waited ${ELAPSED}ms for slow XHR + quiet window"

echo "=== 19. Clean SIGTERM shutdown & 0 orphan helpers ==="
CHILD_PIDS_BEFORE="$(pgrep -P "$HOST_PID" || true)"
kill -TERM "$HOST_PID"
for _ in $(seq 1 40); do kill -0 "$HOST_PID" 2>/dev/null || break; sleep 0.1; done
if kill -0 "$HOST_PID" 2>/dev/null; then fail "RexChrome host $HOST_PID did not exit on SIGTERM"; fi
sleep 0.5
ORPHANS=0
for cp in $CHILD_PIDS_BEFORE; do
  if kill -0 "$cp" 2>/dev/null; then ORPHANS=$((ORPHANS + 1)); fi
done
HOST_PID=""
[ "$ORPHANS" = "0" ] || fail "$ORPHANS orphan child process(es) survived SIGTERM"
pass "Clean SIGTERM shutdown with 0 orphan helpers"

echo "=== 20. Lua plugin syntax check ==="
rex config check >/dev/null
pass "rex config check passed"

echo ""
echo "ALL 20 E2E INTEGRATION CHECKS PASSED!"
