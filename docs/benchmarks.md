# Multi-Pane Scaling Benchmarks

Reproducible memory, CPU, latency, and lifecycle measurements for `rexchrome` (`v0.4.0`) compared against its built-in WebKit mode (`--engine webkit`), unmodified `rexweb`, and standalone Google Chrome.

## Test environment & methodology

- **Hardware / OS:** Apple M3 Pro (18 GB unified memory), macOS 27.2 (`26B123`)
- **Versions:** `rexchrome 0.4.0`, CEF `158.0.7+g8900448+chromium-158.0.8127.108`, `rex 1.0.1`, Google Chrome `158.0.8127.37`
- **Memory metric:** macOS `/usr/bin/footprint --noCategories -f bytes` deduplicated physical footprint across the full process tree (`RexChrome`, all CEF helper subprocesses, `rex events`, or `com.apple.WebKit.*` XPC processes attributed by PID delta).
- **CPU metric:** `ps` cumulative CPU-time deltas over a 3–5 s steady-state window (`Benchmarks/Scripts/measure_tree.py`).
- **Fixtures:** Five self-contained local pages under `Benchmarks/Fixtures/` served over loopback (`static.html`, 500-row `table.html`, 20 Hz Canvas 2D `chart.html`, 10 Hz RFC 6455 `websocket.html`, and animated fragment-shader `webgl.html`).
- **Isolation:** Each `rexchrome` run uses a dedicated `REXCHROME_DIR`, dedicated HTTP port, and temporary Rex session. Google Chrome runs in an isolated `--user-data-dir` with `--headless=new` and tabs opened via `/json/new`.
- **Reproduce:**
  ```sh
  python3 Benchmarks/Scripts/run_suite.py --include-20 --cpu-window 3.0 --out /tmp/bench.json
  ```

## 1. Version-over-version steady idle CPU (1 visible Chromium pane)

Same local web app, 5 s steady-state idle window:

| Build | Total tree CPU | Host process CPU | CEF helpers CPU | `rex events` CPU | Physical footprint |
| --- | ---: | ---: | ---: | ---: | ---: |
| `rexweb` (WebKit baseline, 1 pane) | 6.5% | 5.3% | — | — | 131.6 MB |
| `rexchrome v0.1.0` (initial PoC, 60 Hz polling + `--all`) | 16.7% | 13.9% | ~0.4% | ~2.4% | 314.5 MB |
| `rexchrome v0.2.1` (adaptive 60 Hz → 2 Hz tracker + event filter) | 5.5% | 2.6% | 0.6% | 2.4% | 232.8 MB |
| `rexchrome v0.4.0` (merged window learn, `rex events --json`, 250 ms CEF heartbeat) | **2.73%** | **1.56%** | **0.20%** | **0.98%** | **230.0 MB** |

Steady-state idle CPU dropped **6.1×** from `v0.1.0` to `v0.4.0` and sits below the WebKit baseline (`rexweb`) while keeping full Chromium sandboxing and site isolation enabled.

## 2. Static document scaling (`1 / 5 / 10 / 20` panes)

Workload: `Benchmarks/Fixtures/static.html` across hidden Rex tabs (or isolated Chrome tabs):

| Panes / Tabs | `rexchrome` Chromium (`keep-alive`) | `rexchrome` WebKit | Google Chrome (`--headless=new`) |
| ---: | ---: | ---: | ---: |
| **1** | 245.6 MB · 2.53% CPU · 8 procs | 76.1 MB · 3.18% CPU · 5 procs | 214.0 MB · 0.61% CPU · 10 procs |
| **5** | 400.3 MB · 3.93% CPU · 12 procs | 137.5 MB · 2.56% CPU · 9 procs | 301.9 MB · 1.26% CPU · 14 procs |
| **10** | 788.8 MB · 3.48% CPU · 17 procs | 241.2 MB · 3.83% CPU · 14 procs | 408.9 MB · 0.00% CPU · 19 procs |
| **20** | 1020.2 MB · 5.57% CPU · 26 procs | 344.7 MB · 5.56% CPU · 24 procs | 617.3 MB · 7.64% CPU · 29 procs |

Key takeaways:
- **Marginal cost per static pane:** `rexchrome` Chromium scales at ~40 MB/pane from 1 → 20 panes (one shared browser, GPU, network, and storage process; ~1 renderer per pane). `rexchrome` WebKit scales at ~14 MB/pane.
- **Why Chrome is lower at 10–20 static same-origin tabs:** Chrome's background-tab memory saver and process-sharing heuristics aggressively discard/coalesce hidden tabs; `rexchrome`'s default `keep-alive` policy keeps all panes warm so off-screen CDP automation responds immediately.

## 3. Mixed active workload scaling (`1 / 5 / 10` panes)

Workload cycles through `static.html`, 500-row `table.html`, 20 Hz Canvas `chart.html`, 10 Hz `websocket.html`, and animated `webgl.html`:

| Panes / Tabs | `rexchrome` Chromium (`keep-alive`) | `rexchrome` Chromium (`--policy throttle`) | `rexchrome` WebKit | Google Chrome (`--headless=new`) |
| ---: | ---: | ---: | ---: | ---: |
| **1** | 243.2 MB · 6.06% CPU (8 procs) | 233.3 MB · 3.10% CPU (8 procs) | 75.1 MB · 3.13% CPU (5 procs) | 214.4 MB · 0.32% CPU (10 procs) |
| **5** | 647.9 MB · 17.24% CPU (12 procs) | **411.0 MB · 3.72% CPU** (12 procs) | 281.2 MB · 4.73% CPU (9 procs) | 437.9 MB · 5.63% CPU (14 procs) |
| **10** | 889.1 MB · 30.78% CPU (17 procs) | **618.5 MB · 4.63% CPU** (17 procs) | 375.3 MB · 7.22% CPU (14 procs) | 560.3 MB · 5.88% CPU (19 procs) |

With `--policy throttle`, hidden Chromium panes are frozen via in-process CDP `Page.setWebLifecycleState({ state: "frozen" })` and automatically unfrozen on focus or CLI automation commands. At 10 mixed active panes this reduces CPU by **6.6×** (`30.78%` → `4.63%`) and memory by **30%** (`889 MB` → `619 MB`).

## 4. Background lifecycle policies (5 hidden 20 Hz animated charts)

Five hidden panes each running `Benchmarks/Fixtures/chart.html` (20 Hz Canvas 2D redraw):

| Policy | Physical footprint | Total CPU | Processes | Behavior |
| --- | ---: | ---: | ---: | --- |
| `keep-alive` (default) | 623.7 MB | 27.74% | 12 | Full timers & animations in background for live automation |
| `throttle` | **454.3 MB** | **3.52%** | 12 | Blink page lifecycle frozen while hidden (**7.9× lower CPU**); auto-unfreezes on show or command |
| `suspend` | 533.7 MB | 3.57% | 17 | Navigates hidden panes to `about:blank` while preserving URL; reloads cleanly on show or `rexchrome resume` |

## 5. Pane open latency & post-close memory recovery

Measured with `rexchrome open --tab --focus=false` (local HTTP fixture) and closing 10 static panes via `rexchrome close`:

| Engine | Cold launch + first pane | Warm pane open (median) | 10 static panes | Post-close (0 panes, +4 s) |
| --- | ---: | ---: | ---: | ---: |
| `rexchrome` Chromium | 2.1–6.3 s (includes lazy CEF init) | **456–753 ms** | 601.4 MB (17 procs) | **223.9 MB · 1.90% CPU · 7 procs** (-377.5 MB reclaimed) |
| `rexchrome` WebKit | 1.7–2.1 s (CEF never loaded) | **373–613 ms** | 212.0 MB (14 procs) | 210.3 MB · 1.57% CPU · 14 procs* |

\*macOS keeps closed `com.apple.WebKit.WebContent` XPC processes warm in its system process pool for several seconds after `WKWebView` teardown before `launchd` reaps them. In Chromium mode, all 10 renderer processes exit immediately on `rexchrome close`, reclaiming 377.5 MB (63%) back to base host + GPU/network/storage overhead.
