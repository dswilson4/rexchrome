# rexchrome for coding agents

`rexchrome` opens native Chromium (CEF Alloy) or WebKit browser panes inside Rex. Print this guide at any time with `rexchrome skill`.

## Check health

```sh
rexchrome doctor
```

## Open and drive panes

Always capture the pane ID returned by `open` and pass `-b "$id"` on every follow-up command so you don't act on another session's pane.

```sh
id=$(rexchrome open --focus=false http://localhost:3000/)
rexchrome ls
rexchrome info -b "$id" --json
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
rexchrome console -b "$id" --errors
rexchrome network -b "$id" --errors
rexchrome close -b "$id"
```

### Engine, profile, and lifecycle policy

- `--engine chromium` (default): Blink/V8 via CEF, in-process CDP, works even when the pane is off-screen or on another macOS Space, supports `console`, `network`, and `cdp`.
- `--engine webkit`: system `WKWebView`; never loads CEF if no Chromium panes are opened. `click`/`type`/`press` require the pane to be visible on screen.
- `--profile <name>`: isolated cookies and `localStorage` per profile (e.g. `--profile tenant-a` vs `--profile tenant-b`).
- `--automate` / `--lock`: explicitly allow or lock CLI/agent automation for a pane. When the user sets `"default_automate": false` in `~/.rexchrome/config.json`, locked panes return HTTP `403` on automation commands until unlocked via the toolbar lock button; pass `--automate` on `rexchrome open` to open a separate automatable pane (isolated under `agent` or `agent-<name>` instead of human profiles).
- `--policy keep-alive|throttle|suspend`: control hidden-pane background work (`keep-alive` default for live automation, `throttle` freezes Blink page lifecycle via CDP `Page.setWebLifecycleState` while hidden and unfreezes automatically on visibility/commands, `suspend` unloads hidden panes to `about:blank` after `suspend_after` seconds and restores on visibility or `rexchrome resume`). You can also switch at runtime with `rexchrome policy -b "$id" throttle`, `rexchrome suspend -b "$id"`, and `rexchrome resume -b "$id"`.

### Inspecting JS errors and failed HTTP calls

Every Chromium pane buffers the last 200 console messages/exceptions and HTTP requests via in-process CDP without needing Playwright or an open TCP debugging port:

```sh
rexchrome console -b "$id" --errors --json
rexchrome network -b "$id" --errors --json
rexchrome console -b "$id" --clear >/dev/null
```

### Attaching Playwright or `chrome-devtools` MCP

When `"cdp_port"` is set in `~/.rexchrome/config.json` (or `REXCHROME_CDP_PORT=9229` on launch), Chromium exposes CDP on `127.0.0.1` only:

```sh
rexchrome cdp -b "$id"   # prints deterministic target_id, http_url, and ws_url
```

Connect Playwright with `chromium.connectOverCDP("http://127.0.0.1:9229")` and call `await browser.close()` when done (this detaches without closing the Rex pane). For `chrome-devtools-mcp`, pass `--browserUrl http://127.0.0.1:9229`.

## Control API

`RexChrome.app` listens on `127.0.0.1:18803`. Requests are `POST` JSON with `x-rexchrome-token` set to `~/.rexchrome/token` (mode 600). Requests carrying browser `Origin` or `Sec-Fetch-*` headers are rejected.
