-- Kitty Graphics Protocol (`U=1` Unicode placeholders) capability probe and
-- cell pixel geometry helpers for connector ribbons.

local api = vim.api
local uv = vim.uv or vim.loop

local M = {}

-- Dedicated image ID namespace (`"DV\0"` = `0x445600`) to avoid colliding with
-- other Kitty-graphics plugins (e.g., `image.nvim`, `snacks.nvim`) that start
-- allocating IDs from `1`.
local PROBE_IMAGE_ID = 0x445600
local PROBE_TIMEOUT_MS = 250
local DEFAULT_CELL_W = 10
local DEFAULT_CELL_H = 20
local MIN_CELL_W, MAX_CELL_W = 4, 128
local MIN_CELL_H, MAX_CELL_H = 6, 256

---@alias diffview.KittyProbeState "idle"|"probing"|"supported"|"unsupported"

---@class diffview.KittyCellMetrics
---@field width integer Cell width in pixels.
---@field height integer Cell height in pixels.
---@field source "override"|"csi16t"|"ioctl"|"fallback"

---@class diffview.KittyProbeOpts
---@field ui_send? fun(data: string)
---@field env? table<string, string?>
---@field uis? table[]
---@field termguicolors? boolean
---@field neovide? boolean
---@field timeout_ms? integer

---@class diffview.KittyCellPxOpts
---@field cell_px? { width?: integer, height?: integer }
---@field ioctl_fn? fun(): integer?, integer?

---@type diffview.KittyProbeState
local probe_state = "idle"
---@type string?
local probe_reason = nil
---@type fun(supported: boolean, reason?: string)[]
local probe_callbacks = {}
---@type integer?
local probe_augroup = nil
---@type uv_timer_t?
local probe_timer = nil

---@type diffview.KittyCellMetrics?
local cached_cell_px = nil
---@type integer?
local resize_augroup = nil
---@type fun(data: string)?
local active_ui_send = nil

-- In-flight probe accumulator.
local inflight = {
  kitty_ok = false,
  xtversion = nil, ---@type string?
  csi16t_w = nil, ---@type integer?
  csi16t_h = nil, ---@type integer?
  env = nil, ---@type table<string, string?>?
}

local ffi_loaded, ffi_ioctl_ok = false, false

---Clamp a positive cell pixel dimension into sane bounds, returning `nil` if
---non-positive or non-numeric.
---@param v any
---@param lo integer
---@param hi integer
---@return integer?
local function sanitize_px(v, lo, hi)
  local n = tonumber(v)
  if not n or n <= 0 or n ~= n then
    return nil
  end
  n = math.floor(n + 0.5)
  if n < lo then
    return lo
  elseif n > hi then
    return hi
  end
  return n
end

---Resolve the current `nvim_ui_send` function (Neovim 0.12+).
---@param opts? diffview.KittyProbeOpts
---@return (fun(data: string))?
local function resolve_ui_send(opts)
  if opts and opts.ui_send ~= nil then
    return opts.ui_send
  end
  ---@diagnostic disable-next-line: undefined-field -- Neovim 0.12 API.
  return api.nvim_ui_send
end

---Check whether the current session is eligible to probe and use the Kitty
---Graphics Protocol (`U=1` Unicode placeholders) over a direct TTY.
---@param opts? diffview.KittyProbeOpts
---@return boolean eligible
---@return string? reason
function M.can_probe(opts)
  local ui_send = resolve_ui_send(opts)
  if type(ui_send) ~= "function" then
    return false, "requires Neovim 0.12+ (`nvim_ui_send`)"
  end

  local tgc = opts and opts.termguicolors
  if tgc == nil then
    tgc = vim.o.termguicolors
  end
  if not tgc then
    return false, "requires `'termguicolors'` for 24-bit placeholder image IDs"
  end

  local env = (opts and opts.env) or vim.env
  if (env.TMUX and env.TMUX ~= "") or (env.STY and env.STY ~= "") or (env.ZELLIJ and env.ZELLIJ ~= "") then
    return false, "terminal multiplexers are not supported by the direct-TTY Kitty probe"
  end

  local is_neovide = opts and opts.neovide
  if is_neovide == nil then
    is_neovide = vim.g.neovide ~= nil
  end
  if is_neovide then
    return false, "GUI frontends do not support TTY Kitty graphics escapes"
  end

  local uis = (opts and opts.uis) or api.nvim_list_uis()
  if #uis == 0 then
    return false, "no attached TTY UI"
  end
  local has_tty = false
  for _, ui in ipairs(uis) do
    if ui.stdout_tty then
      has_tty = true
      break
    end
  end
  if not has_tty then
    return false, "no attached TTY UI"
  end

  return true, nil
end

---Parse a single `TermResponse` payload into structured probe signals.
---@param seq string
---@return table? parsed
function M.parse_term_response(seq)
  if type(seq) ~= "string" or seq == "" then
    return nil
  end

  -- Kitty graphics APC reply: `\027_Gi=<id>;OK\027\\` (or error text).
  local apc_params, apc_status = seq:match("\027_G([^;]*);([^\027]*)")
  if apc_params ~= nil then
    local id_str = apc_params:match("i=(%d+)")
    return {
      kind = "kitty",
      id = id_str and tonumber(id_str) or nil,
      ok = apc_status == "OK",
      status = apc_status,
    }
  end

  -- `XTVERSION` DCS reply: `\027P>|<terminal version>\027\\`.
  local xtver = seq:match("\027P>|([^\027]+)")
  if xtver then
    return {
      kind = "xtversion",
      value = vim.trim(xtver),
    }
  end

  -- `CSI 16t` cell pixel size reply: `\027[6;<height>;<width>t`.
  local ch, cw = seq:match("\027%[6;(%d+);(%d+)t")
  if ch and cw then
    return {
      kind = "csi16t",
      width = tonumber(cw),
      height = tonumber(ch),
    }
  end

  -- `DA1` primary device attributes reply: `\027[?<attrs>c`.
  if seq:match("\027%[%?[%d;]*c") then
    return {
      kind = "da1",
    }
  end

  return nil
end

---Decide whether a terminal that acknowledged `a=q` also implements Kitty
---Unicode placeholders (`U=1`), guarding against terminals (e.g., Konsole,
---older WezTerm) that answer `OK` to `a=q` yet print raw `U+10EEEE` boxes.
---@param xtversion? string
---@param env? table<string, string?>
---@return boolean supported
---@return string? reason
function M.supports_unicode_placeholders(xtversion, env)
  if xtversion and xtversion ~= "" then
    local lower = xtversion:lower()
    if lower:find("ghostty", 1, true) then
      return true, nil
    end
    if lower:find("kitty", 1, true) then
      local maj, min = lower:match("kitty[%s%(]+(%d+)%.(%d+)")
      if maj and min then
        local m1, m2 = tonumber(maj), tonumber(min)
        if m1 > 0 or m2 >= 28 then
          return true, nil
        end
        return false, string.format("kitty %d.%d is older than 0.28 (required for U=1)", m1, m2)
      end
      return true, nil
    end
    return false, string.format("terminal `%s` is not known to support Kitty U=1 placeholders", xtversion)
  end

  -- Fallback when `XTVERSION` was not echoed: require direct Kitty or Ghostty
  -- environment signals so unknown terminals cannot print raw `U+10EEEE` glyphs.
  local e = env or vim.env
  local term = e.TERM or ""
  local prog = e.TERM_PROGRAM or ""
  if (e.KITTY_WINDOW_ID and e.KITTY_WINDOW_ID ~= "") or term == "xterm-kitty" then
    return true, nil
  end
  if
    (e.GHOSTTY_RESOURCES_DIR and e.GHOSTTY_RESOURCES_DIR ~= "")
    or term == "xterm-ghostty"
    or prog == "ghostty"
  then
    return true, nil
  end

  return false, "could not verify Kitty U=1 placeholder support"
end

---Query terminal cell pixel dimensions synchronously via POSIX `TIOCGWINSZ`
---ioctl using LuaJIT FFI. Returns `nil, nil` when unavailable (e.g., Windows,
---headless, or terminals reporting zero pixel dimensions).
---@return integer? width
---@return integer? height
function M.query_tiocgwinsz()
  if not ffi_loaded then
    ffi_loaded = true
    local ok_ffi, ffi = pcall(require, "ffi")
    if ok_ffi and ffi and ffi.os and ffi.os ~= "Windows" then
      local ok_t = pcall(
        ffi.cdef,
        "typedef struct { unsigned short ws_row; unsigned short ws_col; unsigned short ws_xpixel; unsigned short ws_ypixel; } diffview_winsize_t;"
      )
      -- `ioctl` may already be declared by another plugin; ignore redeclaration errors.
      pcall(ffi.cdef, "int ioctl(int fd, unsigned long request, ...);")
      ffi_ioctl_ok = ok_t and pcall(function()
        return ffi.C.ioctl
      end)
    end
  end

  if not ffi_ioctl_ok then
    return nil, nil
  end

  local ffi = require("ffi")
  local req
  if ffi.os == "Linux" then
    req = 0x5413
  elseif ffi.os == "OSX" or ffi.os == "BSD" then
    req = 0x40087468
  else
    return nil, nil
  end

  ---@type { ws_row: integer, ws_col: integer, ws_xpixel: integer, ws_ypixel: integer }
  local ws = ffi.new("diffview_winsize_t") --[[@as any]]
  local ok_call, rc = pcall(ffi.C.ioctl, 1, req, ws)
  if not ok_call or rc ~= 0 then
    return nil, nil
  end
  if ws.ws_col == 0 or ws.ws_row == 0 or ws.ws_xpixel == 0 or ws.ws_ypixel == 0 then
    return nil, nil
  end
  local cw = sanitize_px(ws.ws_xpixel / ws.ws_col, MIN_CELL_W, MAX_CELL_W)
  local ch = sanitize_px(ws.ws_ypixel / ws.ws_row, MIN_CELL_H, MAX_CELL_H)
  if not (cw and ch) then
    return nil, nil
  end
  return cw, ch
end

---Clear cached terminal cell pixel dimensions (called on `VimResized`).
function M.invalidate_cell_px()
  cached_cell_px = nil
end

---Install a `VimResized` listener that invalidates cached cell metrics and
---re-queries `CSI 16t` when Kitty support is active.
local function ensure_resize_watcher()
  if resize_augroup then
    return
  end
  resize_augroup = api.nvim_create_augroup("diffview_connector_ribbons_kitty_resize", {
    clear = true,
  })
  api.nvim_create_autocmd("VimResized", {
    group = resize_augroup,
    callback = function()
      cached_cell_px = nil
      if probe_state == "supported" and active_ui_send then
        pcall(active_ui_send, "\027[16t")
      end
    end,
  })
  api.nvim_create_autocmd("TermResponse", {
    group = resize_augroup,
    callback = function(ev)
      if probe_state ~= "supported" then
        return
      end
      local seq = ev.data and ev.data.sequence or vim.v.termresponse
      local parsed = M.parse_term_response(seq)
      if parsed and parsed.kind == "csi16t" then
        local cw = sanitize_px(parsed.width, MIN_CELL_W, MAX_CELL_W)
        local ch = sanitize_px(parsed.height, MIN_CELL_H, MAX_CELL_H)
        if cw and ch then
          cached_cell_px = { width = cw, height = ch, source = "csi16t" }
        end
      end
    end,
  })
end

---Return the best known terminal cell pixel dimensions, checking in order:
---1. Explicit `opts.cell_px` override.
---2. Cached `CSI 16t` or `TIOCGWINSZ` measurement.
---3. Live `TIOCGWINSZ` ioctl (cached until `VimResized`).
---4. Conservative default (`10x20`).
---@param opts? diffview.KittyCellPxOpts
---@return diffview.KittyCellMetrics
function M.get_cell_px(opts)
  if opts and opts.cell_px then
    local ow = sanitize_px(opts.cell_px.width, MIN_CELL_W, MAX_CELL_W)
    local oh = sanitize_px(opts.cell_px.height, MIN_CELL_H, MAX_CELL_H)
    if ow and oh then
      return { width = ow, height = oh, source = "override" }
    end
  end

  if cached_cell_px then
    return cached_cell_px
  end

  local ioctl_fn = (opts and opts.ioctl_fn) or M.query_tiocgwinsz
  local iw, ih = ioctl_fn()
  local cw = sanitize_px(iw, MIN_CELL_W, MAX_CELL_W)
  local ch = sanitize_px(ih, MIN_CELL_H, MAX_CELL_H)
  if cw and ch then
    cached_cell_px = { width = cw, height = ch, source = "ioctl" }
    ensure_resize_watcher()
    return cached_cell_px
  end

  return { width = DEFAULT_CELL_W, height = DEFAULT_CELL_H, source = "fallback" }
end

---Stop and release in-flight probe listeners and timers.
local function cleanup_probe_handles()
  if probe_timer then
    pcall(probe_timer.stop, probe_timer)
    pcall(probe_timer.close, probe_timer)
    probe_timer = nil
  end
  if probe_augroup then
    pcall(api.nvim_del_augroup_by_id, probe_augroup)
    probe_augroup = nil
  end
end

---Finalise an in-flight probe, updating module state and invoking queued callbacks.
---@param supported boolean
---@param reason? string
local function finish_probe(supported, reason)
  if probe_state ~= "probing" then
    return
  end
  cleanup_probe_handles()
  probe_state = supported and "supported" or "unsupported"
  probe_reason = reason

  if inflight.csi16t_w and inflight.csi16t_h then
    cached_cell_px = {
      width = inflight.csi16t_w,
      height = inflight.csi16t_h,
      source = "csi16t",
    }
  end
  if supported then
    ensure_resize_watcher()
  end

  local cbs = probe_callbacks
  probe_callbacks = {}
  for _, cb in ipairs(cbs) do
    pcall(cb, supported, reason)
  end
end

---Feed a `TermResponse` sequence into the in-flight probe state machine.
---Exposed for direct unit testing alongside the `TermResponse` autocmd.
---@param seq string
function M._handle_term_response(seq)
  if probe_state ~= "probing" then
    return
  end
  local parsed = M.parse_term_response(seq)
  if not parsed then
    return
  end
  if parsed.kind == "kitty" then
    if parsed.id == PROBE_IMAGE_ID and parsed.ok then
      inflight.kitty_ok = true
    end
  elseif parsed.kind == "xtversion" then
    inflight.xtversion = parsed.value
  elseif parsed.kind == "csi16t" then
    inflight.csi16t_w = sanitize_px(parsed.width, MIN_CELL_W, MAX_CELL_W)
    inflight.csi16t_h = sanitize_px(parsed.height, MIN_CELL_H, MAX_CELL_H)
  elseif parsed.kind == "da1" then
    if not inflight.kitty_ok then
      finish_probe(false, "terminal did not acknowledge Kitty graphics query")
      return
    end
    local ok_u1, reason = M.supports_unicode_placeholders(inflight.xtversion, inflight.env)
    finish_probe(ok_u1, reason)
  end
end

---Build the single-round-trip probe escape sequence: Kitty `a=q,U=1` query,
---`XTVERSION`, `CSI 16t` cell-size query, and `DA1` completion sentinel.
---@return string
function M.build_probe_sequence()
  return string.format(
    "\027_Ga=q,i=%d,f=24,s=1,v=1,U=1;AAAA\027\\\027[>q\027[16t\027[c",
    PROBE_IMAGE_ID
  )
end

---Probe whether the active terminal supports Kitty Unicode placeholders (`U=1`).
---Returns the current probe state synchronously; if probing starts or is
---already in flight, `callback(supported, reason)` is invoked once resolved.
---@param callback? fun(supported: boolean, reason?: string)
---@param opts? diffview.KittyProbeOpts
---@return diffview.KittyProbeState state
---@return string? reason
function M.probe(callback, opts)
  if probe_state == "supported" or probe_state == "unsupported" then
    if callback then
      pcall(callback, probe_state == "supported", probe_reason)
    end
    return probe_state, probe_reason
  end

  if probe_state == "probing" then
    if callback then
      probe_callbacks[#probe_callbacks + 1] = callback
    end
    return probe_state, nil
  end

  local eligible, reason = M.can_probe(opts)
  if not eligible then
    probe_state = "unsupported"
    probe_reason = reason
    if callback then
      pcall(callback, false, reason)
    end
    return probe_state, reason
  end

  local ui_send = assert(resolve_ui_send(opts))
  active_ui_send = ui_send
  probe_state = "probing"
  probe_reason = nil
  inflight = {
    kitty_ok = false,
    xtversion = nil,
    csi16t_w = nil,
    csi16t_h = nil,
    env = (opts and opts.env) or vim.env,
  }
  if callback then
    probe_callbacks[#probe_callbacks + 1] = callback
  end

  probe_augroup = api.nvim_create_augroup("diffview_connector_ribbons_kitty_probe", {
    clear = true,
  })
  api.nvim_create_autocmd("TermResponse", {
    group = probe_augroup,
    callback = function(ev)
      local seq = ev.data and ev.data.sequence or vim.v.termresponse
      if seq then
        M._handle_term_response(seq)
      end
    end,
  })

  local timeout_ms = (opts and opts.timeout_ms) or PROBE_TIMEOUT_MS
  probe_timer = assert(uv.new_timer())
  probe_timer:start(
    timeout_ms,
    0,
    vim.schedule_wrap(function()
      if probe_state == "probing" then
        if inflight.kitty_ok then
          local ok_u1, u1_reason = M.supports_unicode_placeholders(inflight.xtversion, inflight.env)
          finish_probe(ok_u1, u1_reason)
        else
          finish_probe(false, "Kitty capability probe timed out")
        end
      end
    end)
  )

  local ok_send, err_send = pcall(ui_send, M.build_probe_sequence())
  if not ok_send then
    finish_probe(false, "failed to send Kitty probe: " .. tostring(err_send))
    return probe_state, probe_reason
  end

  return probe_state, nil
end

---Return the cached probe state and optional diagnostic reason without starting
---a new probe.
---@return diffview.KittyProbeState state
---@return string? reason
function M.get_probe_state()
  return probe_state, probe_reason
end

---Reset all cached probe state, timers, and autocmds (for tests).
function M.reset()
  cleanup_probe_handles()
  if resize_augroup then
    pcall(api.nvim_del_augroup_by_id, resize_augroup)
    resize_augroup = nil
  end
  probe_state = "idle"
  probe_reason = nil
  probe_callbacks = {}
  cached_cell_px = nil
  active_ui_send = nil
  inflight = {
    kitty_ok = false,
    xtversion = nil,
    csi16t_w = nil,
    csi16t_h = nil,
    env = nil,
  }
end

M.PROBE_IMAGE_ID = PROBE_IMAGE_ID
M.DEFAULT_CELL_W = DEFAULT_CELL_W
M.DEFAULT_CELL_H = DEFAULT_CELL_H

return M
