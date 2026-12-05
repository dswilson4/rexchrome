#!/usr/bin/env python3
"""
Multi-pane scaling and lifecycle benchmark suite for rexchrome (Issue #1).

Measures deduplicated macOS physical footprint (`footprint`) and process-tree
CPU% across:
  - Cold start & warm pane latency (Chromium vs WebKit)
  - Static workload scaling (1, 5, 10, 20 panes)
  - Mixed realistic workload scaling (1, 5, 10 panes: static, 500-row table,
    animated 20 Hz chart, live 10 Hz WebSocket stream, WebGL fragment shader)
  - Background lifecycle policy impact on 5 active chart panes
    (keep-alive vs throttle vs suspend)
  - Post-close memory recovery (10 panes -> 0 panes)
  - Comparison baselines: rexchrome (chromium & webkit), Google Chrome,
    and optionally unmodified rexweb (when installed and idle).

Uses an isolated REXCHROME_DIR, dedicated HTTP port, and temporary Rex session
so it never interferes with a running RexChrome session.
"""
import argparse
import base64
import hashlib
import http.server
import json
import os
import shutil
import signal
import socket
import socketserver
import statistics
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import urllib.request
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent.parent
FIXTURES_DIR = REPO_ROOT / "Benchmarks" / "Fixtures"

sys.path.insert(0, str(SCRIPT_DIR))
import measure_tree  # noqa: E402


# ---------------------------------------------------------------------------
# Minimal stdlib RFC 6455 WebSocket tick server (10 Hz JSON messages)
# ---------------------------------------------------------------------------

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


class WSTickServer:
    def __init__(self):
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.port = self.sock.getsockname()[1]
        self.sock.listen(64)
        self.sock.settimeout(0.5)
        self.stop_ev = threading.Event()
        self.clients = []
        self.lock = threading.Lock()
        self.accept_thread = threading.Thread(target=self._accept_loop, daemon=True)
        self.tick_thread = threading.Thread(target=self._tick_loop, daemon=True)

    def start(self):
        self.accept_thread.start()
        self.tick_thread.start()

    def stop(self):
        self.stop_ev.set()
        try:
            self.sock.close()
        except OSError:
            pass
        with self.lock:
            for c in self.clients:
                try:
                    c.close()
                except OSError:
                    pass
            self.clients.clear()

    def _accept_loop(self):
        while not self.stop_ev.is_set():
            try:
                conn, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=self._handshake, args=(conn,), daemon=True).start()

    def _handshake(self, conn):
        try:
            conn.settimeout(2.0)
            req = conn.recv(4096).decode("utf-8", errors="ignore")
            key = ""
            for line in req.splitlines():
                if line.lower().startswith("sec-websocket-key:"):
                    key = line.split(":", 1)[1].strip()
                    break
            if not key:
                conn.close()
                return
            accept = base64.b64encode(hashlib.sha1((key + WS_GUID).encode()).digest()).decode()
            resp = (
                "HTTP/1.1 101 Switching Protocols\r\n"
                "Upgrade: websocket\r\n"
                "Connection: Upgrade\r\n"
                f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
            )
            conn.sendall(resp.encode())
            conn.settimeout(1.0)
            with self.lock:
                self.clients.append(conn)
        except OSError:
            try:
                conn.close()
            except OSError:
                pass

    @staticmethod
    def _encode_text(msg: str) -> bytes:
        data = msg.encode("utf-8")
        n = len(data)
        if n < 126:
            return bytes([0x81, n]) + data
        return bytes([0x81, 126]) + struct.pack("!H", n) + data

    def _tick_loop(self):
        seq = 0
        while not self.stop_ev.is_set():
            seq += 1
            payload = self._encode_text(json.dumps({"seq": seq, "ts": round(time.time(), 3), "load": (seq % 100) / 100.0}))
            dead = []
            with self.lock:
                for c in self.clients:
                    try:
                        c.sendall(payload)
                    except OSError:
                        dead.append(c)
                for c in dead:
                    self.clients.remove(c)
                    try:
                        c.close()
                    except OSError:
                        pass
            time.sleep(0.1)


# ---------------------------------------------------------------------------
# Multi-threaded local fixture HTTP server
# ---------------------------------------------------------------------------

class FixtureHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def do_GET(self):
        path = self.path.split("?", 1)[0].lstrip("/")
        if not path:
            path = "static.html"
        fpath = FIXTURES_DIR / path
        if not fpath.is_file() or fpath.parent != FIXTURES_DIR:
            self.send_response(404)
            self.send_header("Connection", "close")
            self.end_headers()
            return
        body = fpath.read_bytes()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)


class ThreadingHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


# ---------------------------------------------------------------------------
# Subprocess & measurement helpers
# ---------------------------------------------------------------------------

def run(cmd, env=None, check=True, timeout=60):
    p = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=timeout)
    if check and p.returncode != 0:
        raise RuntimeError(f"Command failed ({p.returncode}): {' '.join(cmd)}\nSTDOUT: {p.stdout}\nSTDERR: {p.stderr}")
    return p


def current_webkit_pids():
    p = subprocess.run(["pgrep", "-f", r"com\.apple\.WebKit\.(WebContent|GPU|Networking)"],
                       capture_output=True, text=True)
    return {int(tok) for tok in p.stdout.split() if tok.isdigit()}


def measure_root_pid(root_pid: int, cpu_window: float, extra_pids=None):
    pids = set(measure_tree.find_tree_from_root_pid(root_pid))
    if extra_pids:
        pids.update(extra_pids)
    pids = sorted(pids)
    if not pids:
        return {"process_count": 0, "footprint_mb": 0.0, "cpu_pct": 0.0, "host_cpu_pct": 0.0}
    fp = measure_tree.measure_footprint(pids)
    cpu_per_pid, total_cpu = measure_tree.sample_cpu(pids, cpu_window)
    return {
        "process_count": len(fp["processes"]),
        "footprint_mb": round(fp["summary_bytes"] / (1024 * 1024), 2),
        "cpu_pct": total_cpu,
        "host_cpu_pct": cpu_per_pid.get(root_pid, 0.0),
    }


def make_workload_urls(http_port: int, ws_port: int, count: int, kind: str):
    if kind == "static":
        return [f"http://127.0.0.1:{http_port}/static.html?pane={i+1}" for i in range(count)]
    fixtures = ["static.html", "table.html", "chart.html", "websocket.html", "webgl.html"]
    urls = []
    for i in range(count):
        f = fixtures[i % len(fixtures)]
        extra = f"&ws_port={ws_port}" if f == "websocket.html" else ""
        urls.append(f"http://127.0.0.1:{http_port}/{f}?pane={i+1}{extra}")
    return urls


class IsolatedRexChrome:
    def __init__(self, app_path: Path, cli_path: Path, port: int):
        self.app_path = app_path
        self.cli_path = cli_path
        self.port = port
        self.state_dir = Path(tempfile.mkdtemp(prefix="rexchrome-bench-"))
        self.env = os.environ.copy()
        self.env["REXCHROME_DIR"] = str(self.state_dir)
        self.env["REXCHROME_PORT"] = str(self.port)
        self.env["REXCHROME_APP"] = str(self.app_path)
        self.env["REXCHROME_CDP_PORT"] = "0"
        self.root_pid = 0
        self.session_id = ""
        self.open_blocks = []

    def start_session(self):
        p = run(["rex", "session", "new", "rexchrome-bench", "--json"])
        obj = json.loads(p.stdout)
        self.session_id = obj.get("session_id") or obj.get("id") or ""
        if not self.session_id:
            raise RuntimeError(f"Could not parse session_id from: {p.stdout}")

    def cli(self, *args, check=True, timeout=60):
        return run([str(self.cli_path), *args], env=self.env, check=check, timeout=timeout)

    def fetch_health(self):
        token = (self.state_dir / "token").read_text().strip()
        p = run([
            "curl", "-s", "-m", "3", "-X", "POST", f"http://127.0.0.1:{self.port}/health",
            "-H", "content-type: application/json", "-H", f"x-rexchrome-token: {token}", "-d", "{}"
        ])
        return json.loads(p.stdout)

    def open_pane(self, url: str, engine: str, policy: str = "keep-alive"):
        t0 = time.monotonic()
        p = self.cli(
            "open", "--tab", "--focus=false", "-s", self.session_id,
            "--engine", engine, "--policy", policy, url, timeout=45
        )
        elapsed_ms = round((time.monotonic() - t0) * 1000.0, 1)
        bid = p.stdout.strip().splitlines()[-1].strip()
        self.open_blocks.append(bid)
        if not self.root_pid:
            self.root_pid = int(self.fetch_health()["pid"])
        return bid, elapsed_ms

    def close_all_panes(self):
        for bid in list(self.open_blocks):
            self.cli("close", "-b", bid, check=False)
        self.open_blocks.clear()

    def stop_app(self):
        if self.root_pid:
            try:
                os.kill(self.root_pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            for _ in range(40):
                try:
                    os.kill(self.root_pid, 0)
                    time.sleep(0.1)
                except ProcessLookupError:
                    break
            self.root_pid = 0

    def cleanup(self):
        self.close_all_panes()
        self.stop_app()
        if self.session_id:
            run(["rex", "session", "kill", self.session_id], check=False)
            self.session_id = ""
        shutil.rmtree(self.state_dir, ignore_errors=True)


def benchmark_rexchrome_scaling(app_path: Path, cli_path: Path, engine: str, policy: str,
                                counts, workload: str, http_port: int, ws_port: int,
                                cpu_window: float, base_port: int, measure_recovery: bool = False):
    inst = IsolatedRexChrome(app_path, cli_path, base_port)
    results = {"engine": engine, "policy": policy, "workload": workload, "counts": {}, "latencies_ms": {}}
    baseline_wk = current_webkit_pids() if engine == "webkit" else set()
    try:
        inst.start_session()
        max_n = max(counts)
        urls = make_workload_urls(http_port, ws_port, max_n, workload)
        warm_latencies = []
        opened = 0
        for target in sorted(counts):
            while opened < target:
                _, ms = inst.open_pane(urls[opened], engine=engine, policy=policy)
                if opened == 0:
                    results["latencies_ms"]["cold_first_pane_ms"] = ms
                elif opened <= 5:
                    warm_latencies.append(ms)
                opened += 1
            time.sleep(2.5)
            extra = (current_webkit_pids() - baseline_wk) if engine == "webkit" else None
            m = measure_root_pid(inst.root_pid, cpu_window, extra_pids=extra)
            results["counts"][str(target)] = m
            print(f"  [{engine}/{policy}/{workload}] {target:2d} panes: {m['footprint_mb']:7.1f} MB, {m['cpu_pct']:5.2f}% CPU, {m['process_count']} procs", flush=True)
        if warm_latencies:
            results["latencies_ms"]["warm_median_ms"] = round(statistics.median(warm_latencies), 1)
            results["latencies_ms"]["warm_max_ms"] = round(max(warm_latencies), 1)
        if measure_recovery:
            inst.close_all_panes()
            for _ in range(30):
                if inst.fetch_health().get("panels", -1) == 0:
                    break
                time.sleep(0.2)
            time.sleep(4.0)
            extra = (current_webkit_pids() - baseline_wk) if engine == "webkit" else None
            m_after = measure_root_pid(inst.root_pid, cpu_window, extra_pids=extra)
            m_after["panels"] = inst.fetch_health().get("panels", -1)
            results["post_close_recovery"] = m_after
            print(f"  [{engine}/{policy}/{workload}] post-close ({m_after['panels']} panes): {m_after['footprint_mb']:7.1f} MB, {m_after['cpu_pct']:5.2f}% CPU, {m_after['process_count']} procs", flush=True)
    finally:
        inst.cleanup()
    return results


def benchmark_chrome_scaling(counts, workload: str, http_port: int, ws_port: int, cpu_window: float):
    chrome_bin = Path("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
    if not chrome_bin.exists():
        return None
    results = {"engine": "google-chrome-headless-new", "workload": workload, "counts": {}}
    cdp_port = 9298
    for n in sorted(counts):
        urls = make_workload_urls(http_port, ws_port, n, workload)
        prof_dir = tempfile.mkdtemp(prefix="rexchrome-chrome-bench-")
        proc = None
        try:
            cmd = [
                str(chrome_bin),
                f"--user-data-dir={prof_dir}",
                "--use-mock-keychain",
                "--no-first-run",
                "--no-default-browser-check",
                "--disable-background-networking",
                "--disable-sync",
                "--headless=new",
                f"--remote-debugging-port={cdp_port}",
                "about:blank",
            ]
            proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            ready = False
            for _ in range(60):
                try:
                    with urllib.request.urlopen(f"http://127.0.0.1:{cdp_port}/json/version", timeout=1) as r:
                        if r.status == 200:
                            ready = True
                            break
                except Exception:
                    time.sleep(0.1)
            if not ready:
                raise RuntimeError("Google Chrome headless CDP did not become ready")
            with urllib.request.urlopen(f"http://127.0.0.1:{cdp_port}/json/list", timeout=2) as r:
                initial_targets = json.load(r)
            for u in urls:
                req = urllib.request.Request(
                    f"http://127.0.0.1:{cdp_port}/json/new?{urllib.parse.quote(u, safe=':/?&=%')}",
                    method="PUT",
                )
                with urllib.request.urlopen(req, timeout=5) as r:
                    _ = r.read()
            # Close the placeholder about:blank tab so tab count equals exactly N.
            for t in initial_targets:
                if t.get("type") == "page" and t.get("url") == "about:blank":
                    try:
                        with urllib.request.urlopen(f"http://127.0.0.1:{cdp_port}/json/close/{t['id']}", timeout=2) as r:
                            _ = r.read()
                    except Exception:
                        pass
            time.sleep(max(4.0, 2.0 + 0.3 * n))
            m = measure_root_pid(proc.pid, cpu_window)
            results["counts"][str(n)] = m
            print(f"  [google-chrome/{workload}] {n:2d} tabs : {m['footprint_mb']:7.1f} MB, {m['cpu_pct']:5.2f}% CPU, {m['process_count']} procs", flush=True)
        finally:
            if proc:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
            shutil.rmtree(prof_dir, ignore_errors=True)
            time.sleep(0.5)
    return results


def benchmark_lifecycle_policies(app_path: Path, cli_path: Path, http_port: int, cpu_window: float, base_port: int):
    """Compare keep-alive, throttle, and suspend on 5 hidden animated chart panes."""
    out = {}
    urls = [f"http://127.0.0.1:{http_port}/chart.html?pane={i+1}" for i in range(5)]
    for idx, mode in enumerate(["keep-alive", "throttle", "suspend"]):
        inst = IsolatedRexChrome(app_path, cli_path, base_port + idx)
        try:
            inst.start_session()
            pol = "keep-alive" if mode == "suspend" else mode
            blocks = []
            for u in urls:
                bid, _ = inst.open_pane(u, engine="chromium", policy=pol)
                blocks.append(bid)
            if mode == "suspend":
                for bid in blocks:
                    inst.cli("suspend", "-b", bid)
            time.sleep(3.0)
            m = measure_root_pid(inst.root_pid, cpu_window)
            out[mode] = m
            print(f"  [policy/{mode:10s}] 5 chart panes: {m['footprint_mb']:7.1f} MB, {m['cpu_pct']:5.2f}% CPU, {m['process_count']} procs", flush=True)
        finally:
            inst.cleanup()
    return out


def benchmark_rexweb_if_idle(counts, workload: str, http_port: int, ws_port: int, cpu_window: float):
    rexweb_bin = shutil.which("rexweb")
    if not rexweb_bin:
        return None
    ls = run([rexweb_bin, "ls", "--json"], check=False)
    if ls.returncode == 0:
        try:
            existing = json.loads(ls.stdout).get("panels", [])
            if existing:
                print(f"  [rexweb] skipping: {len(existing)} existing pane(s) open", flush=True)
                return None
        except json.JSONDecodeError:
            pass
    sess_out = run(["rex", "session", "new", "rexweb-bench", "--json"])
    sess_id = json.loads(sess_out.stdout).get("session_id", "")
    results = {"engine": "rexweb-webkit", "workload": workload, "counts": {}}
    opened_blocks = []
    try:
        max_n = max(counts)
        urls = make_workload_urls(http_port, ws_port, max_n, workload)
        for target in sorted(counts):
            while len(opened_blocks) < target:
                u = urls[len(opened_blocks)]
                p = run([rexweb_bin, "open", "--tab", "--focus=false", "-s", sess_id, u], timeout=45)
                bid = p.stdout.strip().splitlines()[-1].strip()
                opened_blocks.append(bid)
            time.sleep(2.5)
            pids = measure_tree.find_webkit_pids()
            fp = measure_tree.measure_footprint(pids)
            _, total_cpu = measure_tree.sample_cpu(pids, cpu_window)
            m = {
                "process_count": len(fp["processes"]),
                "footprint_mb": round(fp["summary_bytes"] / (1024 * 1024), 2),
                "cpu_pct": total_cpu,
            }
            results["counts"][str(target)] = m
            print(f"  [rexweb/{workload}] {target:2d} panes: {m['footprint_mb']:7.1f} MB, {m['cpu_pct']:5.2f}% CPU, {m['process_count']} procs", flush=True)
    finally:
        for bid in opened_blocks:
            run(["rex", "block", "close", bid], check=False)
        if sess_id:
            run(["rex", "session", "kill", sess_id], check=False)
    return results


def main():
    ap = argparse.ArgumentParser(description="Multi-pane scaling benchmark suite for rexchrome")
    ap.add_argument("--app", default=str(REPO_ROOT / "build" / "RexChrome.app"))
    ap.add_argument("--cli", default=str(REPO_ROOT / "bin" / "rexchrome"))
    ap.add_argument("--cpu-window", type=float, default=4.0)
    ap.add_argument("--include-20", action="store_true", help="Include 20-pane static tier")
    ap.add_argument("--skip-chrome", action="store_true")
    ap.add_argument("--skip-rexweb", action="store_true")
    ap.add_argument("--out", default="", help="Write JSON results to path")
    args = ap.parse_args()

    app_path = Path(args.app)
    cli_path = Path(args.cli)
    if not app_path.exists():
        print(f"Error: {app_path} not found. Run `make build` first.", file=sys.stderr)
        sys.exit(1)

    http_srv = ThreadingHTTPServer(("127.0.0.1", 0), FixtureHandler)
    http_port = http_srv.server_address[1]
    threading.Thread(target=http_srv.serve_forever, daemon=True).start()

    ws_srv = WSTickServer()
    ws_srv.start()

    static_counts = [1, 5, 10, 20] if args.include_20 else [1, 5, 10]
    mixed_counts = [1, 5, 10]

    report = {
        "system": measure_tree.system_metadata(),
        "cpu_window_sec": args.cpu_window,
        "static_scaling": {},
        "mixed_scaling": {},
        "lifecycle_policies_5_charts": {},
    }

    try:
        print("=== 1. Static scaling (rexchrome chromium, webkit, rexweb, Google Chrome) ===", flush=True)
        report["static_scaling"]["rexchrome_chromium"] = benchmark_rexchrome_scaling(
            app_path, cli_path, "chromium", "keep-alive", static_counts, "static",
            http_port, ws_srv.port, args.cpu_window, 18851, measure_recovery=True
        )
        report["static_scaling"]["rexchrome_webkit"] = benchmark_rexchrome_scaling(
            app_path, cli_path, "webkit", "keep-alive", static_counts, "static",
            http_port, ws_srv.port, args.cpu_window, 18852, measure_recovery=True
        )
        if not args.skip_rexweb:
            rw = benchmark_rexweb_if_idle([1, 5, 10], "static", http_port, ws_srv.port, args.cpu_window)
            if rw:
                report["static_scaling"]["rexweb"] = rw
        if not args.skip_chrome:
            ch = benchmark_chrome_scaling(static_counts, "static", http_port, ws_srv.port, args.cpu_window)
            if ch:
                report["static_scaling"]["google_chrome"] = ch

        print("\n=== 2. Mixed realistic workload (static, 500-row table, 20Hz chart, 10Hz WS, WebGL) ===", flush=True)
        report["mixed_scaling"]["rexchrome_chromium_keep_alive"] = benchmark_rexchrome_scaling(
            app_path, cli_path, "chromium", "keep-alive", mixed_counts, "mixed",
            http_port, ws_srv.port, args.cpu_window, 18853
        )
        report["mixed_scaling"]["rexchrome_chromium_throttle"] = benchmark_rexchrome_scaling(
            app_path, cli_path, "chromium", "throttle", mixed_counts, "mixed",
            http_port, ws_srv.port, args.cpu_window, 18854
        )
        report["mixed_scaling"]["rexchrome_webkit"] = benchmark_rexchrome_scaling(
            app_path, cli_path, "webkit", "keep-alive", mixed_counts, "mixed",
            http_port, ws_srv.port, args.cpu_window, 18855
        )
        if not args.skip_chrome:
            ch_m = benchmark_chrome_scaling(mixed_counts, "mixed", http_port, ws_srv.port, args.cpu_window)
            if ch_m:
                report["mixed_scaling"]["google_chrome"] = ch_m

        print("\n=== 3. Background lifecycle policies (5 hidden 20 Hz animated charts) ===", flush=True)
        report["lifecycle_policies_5_charts"] = benchmark_lifecycle_policies(
            app_path, cli_path, http_port, args.cpu_window, 18860
        )

        out_json = json.dumps(report, indent=2)
        if args.out:
            Path(args.out).write_text(out_json + "\n")
            print(f"\nWrote benchmark report to {args.out}", flush=True)
        else:
            print("\n" + out_json)
    finally:
        ws_srv.stop()
        http_srv.shutdown()


if __name__ == "__main__":
    main()
