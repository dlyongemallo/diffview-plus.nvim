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
---@field source "override"|"ioctl"|"fallback"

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
---@type boolean
local probe_from_eligibility = false
---@type integer
local probe_generation = 0
---@type fun(supported: boolean, reason?: string)[]
local probe_callbacks = {}
---@type integer?
local probe_augroup = nil
---@type uv_timer_t?
local probe_timer = nil

---@type diffview.KittyCellMetrics?
local cached_cell_px = nil
---@type integer?
local session_augroup = nil

-- In-flight probe accumulator.
local inflight = {
  kitty_ok = false,
  kitty_rejected = nil, ---@type string?
  xtversion = nil, ---@type string?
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
  if #uis > 1 then
    return false, "multiple attached UIs are not supported for Kitty graphics"
  end
  if not uis[1].stdout_tty then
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
---@return boolean supported
---@return string? reason
function M.supports_unicode_placeholders(xtversion)
  if xtversion and xtversion ~= "" then
    local lower = xtversion:lower()
    if lower:match("^ghostty%f[%W]") then
      return true, nil
    end
    if lower:match("^kitty%f[%W]") then
      local maj, min = lower:match("^kitty[%s%(]+(%d+)%.(%d+)")
      if maj and min then
        local m1, m2 = tonumber(maj), tonumber(min)
        if m1 > 0 or m2 >= 28 then
          return true, nil
        end
        return false, string.format("kitty %d.%d is older than 0.28 (required for U=1)", m1, m2)
      end
      return false, string.format("unable to parse Kitty version from XTVERSION `%s`", xtversion)
    end
    return false, string.format("terminal `%s` is not known to support Kitty U=1 placeholders", xtversion)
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
  for _, fd in ipairs({ 1, 2, 0 }) do
    local ok_call, rc = pcall(ffi.C.ioctl, fd, req, ws)
    if
      ok_call
      and rc == 0
      and ws.ws_col > 0
      and ws.ws_row > 0
      and ws.ws_xpixel > 0
      and ws.ws_ypixel > 0
    then
      local cw = sanitize_px(ws.ws_xpixel / ws.ws_col, MIN_CELL_W, MAX_CELL_W)
      local ch = sanitize_px(ws.ws_ypixel / ws.ws_row, MIN_CELL_H, MAX_CELL_H)
      if cw and ch then
        return cw, ch
      end
    end
  end
  return nil, nil
end

---Clear cached terminal cell pixel dimensions (called on `VimResized`).
function M.invalidate_cell_px()
  cached_cell_px = nil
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

---Reset cached probe state and cell metrics, notifying any in-flight callers
---that their pending probe was cancelled.
---@param reason string
local function invalidate_session_probe(reason)
  probe_generation = probe_generation + 1
  cleanup_probe_handles()
  local pending = probe_callbacks
  probe_callbacks = {}
  probe_state = "idle"
  probe_reason = nil
  probe_from_eligibility = false
  cached_cell_px = nil
  for _, cb in ipairs(pending) do
    pcall(cb, false, reason)
  end
end

---Install session lifecycle listeners that invalidate cached cell pixel metrics
---on `VimResized` and reset cached probe state whenever attached UIs or
---`'termguicolors'` change.
local function ensure_session_watchers()
  if session_augroup then
    return
  end
  session_augroup = api.nvim_create_augroup("diffview_connector_ribbons_kitty_session", {
    clear = true,
  })
  api.nvim_create_autocmd("VimResized", {
    group = session_augroup,
    callback = function()
      cached_cell_px = nil
    end,
  })
  api.nvim_create_autocmd({ "UIEnter", "UILeave" }, {
    group = session_augroup,
    callback = function()
      invalidate_session_probe("Kitty probe cancelled: attached UI changed")
    end,
  })
  api.nvim_create_autocmd("OptionSet", {
    group = session_augroup,
    pattern = "termguicolors",
    callback = function()
      invalidate_session_probe("Kitty probe cancelled: termguicolors changed")
    end,
  })
end

---Return the best known terminal cell pixel dimensions, checking in order:
---1. Explicit `opts.cell_px` override.
---2. Cached `TIOCGWINSZ` measurement.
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
    ensure_session_watchers()
    return cached_cell_px
  end

  return { width = DEFAULT_CELL_W, height = DEFAULT_CELL_H, source = "fallback" }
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
  probe_from_eligibility = false

  if supported then
    ensure_session_watchers()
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
    if parsed.id == PROBE_IMAGE_ID then
      if parsed.ok then
        inflight.kitty_ok = true
      else
        inflight.kitty_rejected = (parsed.status and parsed.status ~= "") and parsed.status
          or "rejected"
      end
    end
  elseif parsed.kind == "xtversion" then
    inflight.xtversion = parsed.value
  elseif parsed.kind == "da1" then
    if inflight.kitty_ok then
      local ok_u1, reason = M.supports_unicode_placeholders(inflight.xtversion)
      finish_probe(ok_u1, reason)
    elseif inflight.kitty_rejected then
      finish_probe(false, "terminal rejected Kitty graphics query: " .. inflight.kitty_rejected)
    end
    -- Otherwise ignore uncorrelated `DA1` replies (e.g., from Neovim's startup
    -- probe or another plugin) and let subsequent replies or the timeout settle.
  end
end

---Build the single-round-trip probe escape sequence: Kitty `a=q,U=1` query,
---`XTVERSION`, and `DA1` completion sentinel.
---@return string
function M.build_probe_sequence()
  return string.format(
    "\027_Ga=q,i=%d,f=24,s=1,v=1,U=1;AAAA\027\\\027[>q\027[c",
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
  ensure_session_watchers()

  local eligible, elig_reason = M.can_probe(opts)
  if not eligible then
    probe_generation = probe_generation + 1
    if probe_state == "probing" then
      cleanup_probe_handles()
      local pending = probe_callbacks
      probe_callbacks = {}
      probe_state = "unsupported"
      probe_reason = elig_reason
      probe_from_eligibility = true
      cached_cell_px = nil
      for _, cb in ipairs(pending) do
        pcall(cb, false, elig_reason)
      end
    else
      probe_state = "unsupported"
      probe_reason = elig_reason
      probe_from_eligibility = true
      cached_cell_px = nil
    end
    if callback then
      pcall(callback, false, elig_reason)
    end
    return probe_state, elig_reason
  end

  if probe_state == "supported" then
    if callback then
      pcall(callback, true, nil)
    end
    return probe_state, nil
  end

  if probe_state == "unsupported" and not probe_from_eligibility then
    if callback then
      pcall(callback, false, probe_reason)
    end
    return probe_state, probe_reason
  end

  if probe_state == "probing" then
    if callback then
      probe_callbacks[#probe_callbacks + 1] = callback
    end
    return probe_state, nil
  end

  local ui_send = assert(resolve_ui_send(opts))
  probe_generation = probe_generation + 1
  local gen = probe_generation
  probe_state = "probing"
  probe_reason = nil
  probe_from_eligibility = false
  inflight = {
    kitty_ok = false,
    kitty_rejected = nil,
    xtversion = nil,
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
      if gen ~= probe_generation then
        return
      end
      local seq = ev.data and ev.data.sequence or vim.v.termresponse
      if seq then
        M._handle_term_response(seq)
      end
    end,
  })

  local timeout_ms = (opts and opts.timeout_ms) or PROBE_TIMEOUT_MS
  local ok_timer, timer = pcall(uv.new_timer)
  if not ok_timer or not timer then
    finish_probe(false, "failed to allocate Kitty probe timer")
    return probe_state, probe_reason
  end
  probe_timer = timer
  probe_timer:start(
    timeout_ms,
    0,
    vim.schedule_wrap(function()
      if gen == probe_generation and probe_state == "probing" then
        if inflight.kitty_ok then
          local ok_u1, u1_reason = M.supports_unicode_placeholders(inflight.xtversion)
          finish_probe(ok_u1, u1_reason)
        elseif inflight.kitty_rejected then
          finish_probe(false, "terminal rejected Kitty graphics query: " .. inflight.kitty_rejected)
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
  probe_generation = probe_generation + 1
  cleanup_probe_handles()
  if session_augroup then
    pcall(api.nvim_del_augroup_by_id, session_augroup)
    session_augroup = nil
  end
  local pending = probe_callbacks
  probe_callbacks = {}
  probe_state = "idle"
  probe_reason = nil
  probe_from_eligibility = false
  cached_cell_px = nil
  inflight = {
    kitty_ok = false,
    kitty_rejected = nil,
    xtversion = nil,
  }
  for _, cb in ipairs(pending) do
    pcall(cb, false, "Kitty probe reset")
  end
end

M.PROBE_IMAGE_ID = PROBE_IMAGE_ID
M.DEFAULT_CELL_W = DEFAULT_CELL_W
M.DEFAULT_CELL_H = DEFAULT_CELL_H

return M
