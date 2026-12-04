-- rexchrome: interchangeable Chromium (CEF) & WebKit browser panes for Rex.
--
-- Optional ~/.config/rex/init.lua setup (coexists cleanly with rexweb):
--
--   require("rexchrome").setup{
--     key = "ctrl+shift+cmd+b",  -- open a Chromium pane; false for no shortcut
--     split = "right",           -- right, left, above, or below
--     ratio = 0.5,               -- share of the split the browser pane gets
--     engine = "chromium",       -- "chromium" or "webkit"
--     home = "",                 -- initial URL; empty focuses the address bar
--   }

local M = {}

local SHELL = "com.superlogical.terminal.shell"
local APPDIR = "@APPDIR@"
if APPDIR:sub(1, 1) == "@" then APPDIR = os.getenv("HOME") .. "/Applications" end
local APP = APPDIR .. "/RexChrome.app"
local PANE = APP .. "/Contents/Resources/rexchrome-pane"

local defaults = {
  key = "ctrl+shift+cmd+b",
  split = "right",
  ratio = 0.5,
  engine = "chromium",
  home = "",
}

local placement = {
  right = { direction = "horizontal", side = "after" },
  left = { direction = "horizontal", side = "before" },
  below = { direction = "vertical", side = "after" },
  above = { direction = "vertical", side = "before" },
}

local function pane_block(url, engine)
  local eng = engine or defaults.engine
  return rex.layout.block{
    flavor = SHELL,
    label = eng,
    options = {
      command = { "env", "REXCHROME_FOCUS=true", "REXCHROME_ENGINE=" .. eng, PANE, url or "" },
    },
  }
end

function M.setup(opts)
  opts = opts or {}
  for k, v in pairs(defaults) do
    if opts[k] == nil then opts[k] = v end
  end
  local where = placement[opts.split]
  if where == nil then
    error("rexchrome: split must be right, left, above, or below, not " .. tostring(opts.split), 0)
  end

  rex.action{
    name = "rexchrome_open",
    title = "Open Chromium Pane",
    description = "Open a native Chromium (CEF) browser pane beside this pane.",
    category = "Browser",
    keywords = "browser chrome chromium cef cdp devtools url localhost",
    args = { url = "string?", engine = "string?" },
    run = function(ctx, args)
      local eng = args.engine or opts.engine
      local split, err = rex.session.new_split{
        anchor_id = ctx.block_id,
        direction = where.direction,
        side = where.side,
        ratio = where.side == "after" and (1 - opts.ratio) or opts.ratio,
        focus = true,
        layout = pane_block(args.url or opts.home, eng),
      }
      if err ~= nil then error(err, 0) end
      return split
    end,
  }

  rex.action{
    name = "rexchrome_open_webkit",
    title = "Open WebKit Pane (rexchrome)",
    description = "Open a lightweight WebKit pane via rexchrome without starting Chromium.",
    category = "Browser",
    keywords = "browser web webkit safari url localhost",
    args = { url = "string?" },
    run = function(ctx, args)
      local split, err = rex.session.new_split{
        anchor_id = ctx.block_id,
        direction = where.direction,
        side = where.side,
        ratio = where.side == "after" and (1 - opts.ratio) or opts.ratio,
        focus = true,
        layout = pane_block(args.url or opts.home, "webkit"),
      }
      if err ~= nil then error(err, 0) end
      return split
    end,
  }

  rex.action{
    name = "rexchrome_open_tab",
    title = "Open Chromium Tab",
    description = "Open a native Chromium (CEF) browser pane in a new Rex tab.",
    category = "Browser",
    keywords = "browser chrome chromium cef tab window",
    args = { url = "string?", engine = "string?" },
    run = function(ctx, args)
      local w, err = rex.session.new_window{ layout = pane_block(args.url or opts.home, args.engine or opts.engine) }
      if err ~= nil then error(err, 0) end
      return w
    end,
  }

  if opts.key then
    rex.bind(opts.key, "rexchrome_open")
  end
end

return M
