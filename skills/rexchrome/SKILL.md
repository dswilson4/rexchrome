---
name: rexchrome
description: Open, render, and automate native Chromium or WebKit browser panes inside Rex on macOS. Use when previewing or testing web apps in Rex, inspecting console/network errors, attaching Playwright or chrome-devtools MCP via CDP, or rendering custom interactive HTML/JS UIs (eval viewers, dashboards, diff tours, charts, reports) directly inside a Rex split pane or tab.
---

# rexchrome

`rexchrome` embeds native Chromium (CEF Alloy) or WebKit (`WKWebView`) browser panes inside [Rex](https://www.superlogical.com/rex) on macOS. Chromium panes speak in-process Chrome DevTools Protocol (CDP), so automation, screenshots, and console/network capture keep working even when the pane is hidden, in another tab, or on another macOS Space.

## Quick health check

```sh
rexchrome doctor
```

If `rexchrome` is not running yet, `rexchrome open` starts `RexChrome.app` automatically.

## Core rule: capture and reuse the pane ID

Always capture the pane ID printed by `rexchrome open` and pass `-b "$id"` on every subsequent command so you never act on another session's pane or spawn duplicate panes:

```sh
id=$(rexchrome open --split=right --no-focus http://localhost:3000/)
rexchrome info -b "$id" --json
```

Useful `open` flags:
- `--split=right|left|below|above` and `--ratio 0.5` — place beside the current Rex pane (default: `right`).
- `--tab` — open in a new Rex tab instead of splitting.
- `--no-focus` (or `--focus=false`) — keep keyboard focus in your terminal pane.
- `--engine chromium|webkit` — `chromium` (default) supports off-screen CDP, `console`, `network`, and `cdp`; `webkit` uses system `WKWebView` without loading CEF.
- `--profile <name>` — isolated cookies and `localStorage` (e.g., `--profile tenant-a` vs `--profile tenant-b`).
- `--policy keep-alive|throttle|suspend` — control background CPU/memory when hidden (`keep-alive` default for live automation, `throttle` freezes Blink while hidden and unfreezes automatically on visibility/commands, `suspend` unloads to `about:blank` after `suspend_after` seconds).

## Building and showing custom interactive UIs in Rex

Use `rexchrome` whenever a task benefits from a real interactive UI inside the user's Rex terminal — for example, eval result viewers, comparison dashboards, trace explorers, charts, or structured reports.

### Pattern 1: Self-contained HTML file (fastest, no server)

Write a single HTML file (inline CSS/JS, dark-mode friendly so it matches the terminal) and open it directly:

```sh
id=$(rexchrome open --split=right --no-focus "file:///tmp/eval-viewer.html")
```

After regenerating the file, refresh the same pane instead of opening a new one:

```sh
rexchrome reload -b "$id"
```

### Pattern 2: Local HTTP server (for `fetch()`, JSON data, ES modules, or live polling)

When the UI loads local JSON/JSONL artifacts or uses ES modules, serve a directory on `127.0.0.1` and open it:

```sh
python3 -m http.server 8765 --bind 127.0.0.1 --directory /tmp/eval-ui >/dev/null 2>&1 &
server_pid=$!
id=$(rexchrome open --split=right --no-focus http://127.0.0.1:8765/)
```

You can also push live state updates into an open UI without a full reload:

```sh
rexchrome eval -b "$id" 'window.updateData && window.updateData({ status: "done" })'
```

### UI quality tips for Rex panes
- Prefer dark backgrounds and compact typography so the pane blends cleanly beside a terminal.
- Check `rexchrome console -b "$id" --errors` after opening to verify zero runtime JS errors.
- Take a quick screenshot (`rexchrome screenshot -b "$id" /tmp/ui-check.png`) if you want to visually verify layout.
- Reuse `-b "$id"` across updates and close temporary panes with `rexchrome close -b "$id"` when no longer needed.

## Driving and testing web apps

```sh
rexchrome ls
rexchrome nav -b "$id" http://localhost:3000/settings
rexchrome back -b "$id" && rexchrome forward -b "$id"
rexchrome reload -b "$id" --hard
rexchrome snapshot -b "$id"
rexchrome click -b "$id" e3
rexchrome type -b "$id" --clear --submit e1 'search query'
rexchrome press -b "$id" escape
rexchrome eval -b "$id" 'document.title'
rexchrome wait -b "$id" --text 'Ready' --network-idle 500 --timeout 15
rexchrome screenshot -b "$id" --full-page /tmp/pane.png
rexchrome pdf -b "$id" /tmp/pane.pdf
rexchrome find -b "$id" 'search term'
rexchrome mute -b "$id"
rexchrome devtools -b "$id"            # or --close
rexchrome close -b "$id"
```

Note: `rexchrome open` also accepts shorthand URLs like `localhost:3000` or just a port number (`3000`).

### Inspecting JS errors and failed HTTP requests

Every Chromium pane buffers the last 200 console messages/exceptions and HTTP requests via in-process CDP without opening a TCP port:

```sh
rexchrome console -b "$id" --errors --json
rexchrome network -b "$id" --errors --json
rexchrome console -b "$id" --clear >/dev/null
```

### Managing background panes

```sh
rexchrome policy -b "$id" throttle     # keep-alive | throttle | suspend
rexchrome suspend -b "$id"             # unload to about:blank, preserving URL
rexchrome resume -b "$id"              # reload saved URL
```

## Attaching Playwright or `chrome-devtools` MCP (opt-in CDP)

When `"cdp_port": 9229` is set in `~/.rexchrome/config.json` (or launched with `REXCHROME_CDP_PORT=9229` / `--cdp-port 9229`), Chromium exposes CDP strictly on `127.0.0.1`:

```sh
REXCHROME_CDP_PORT=9229 rexchrome open http://localhost:3000/
rexchrome cdp -b "$id"   # prints deterministic target_id, http_url, and ws_url
```

- **Playwright:** `chromium.connectOverCDP("http://127.0.0.1:9229")` and call `await browser.close()` when done (detaches without closing the Rex pane).
- **`chrome-devtools` MCP:** pass `--browserUrl http://127.0.0.1:9229`.
