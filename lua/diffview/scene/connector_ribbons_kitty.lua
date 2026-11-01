-- Kitty Graphics Protocol (`U=1` Unicode placeholders) capability probe and
-- cell pixel geometry helpers for connector ribbons.

local api = vim.api
local bit = require("bit")
local uv = vim.uv or vim.loop

local M = {}

-- Dedicated image ID namespace (`"DV\0"` = `0x445600`) to avoid colliding with
-- other Kitty-graphics plugins (e.g., `image.nvim`, `snacks.nvim`) that start
-- allocating IDs from `1`.
local PROBE_IMAGE_ID = 0x445600
local ID_POOL_START = 0x445601
local ID_POOL_END = 0x44FFFE
local CHUNK_SIZE = 4096
local PROBE_TIMEOUT_MS = 250
local MAX_RASTER_BYTES = 16 * 1024 * 1024
local DEFAULT_CELL_W = 10
local DEFAULT_CELL_H = 20
local MIN_CELL_W, MAX_CELL_W = 4, 128
local MIN_CELL_H, MAX_CELL_H = 6, 256
-- Visibility of the centred vertical divider stroke showing through solid
-- Kitty ribbons (`0` = fully hidden behind ribbon, `1` = fully opaque over it).
local SEP_RIBBON_ALPHA = 0.35
local unpack_tbl = table.unpack or unpack

---Encode a Unicode codepoint as UTF-8.
---@param cp integer
---@return string
local function utf8_char(cp)
  if cp < 0x80 then
    return string.char(cp)
  elseif cp < 0x800 then
    return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
  elseif cp < 0x10000 then
    return string.char(
      0xE0 + math.floor(cp / 0x1000),
      0x80 + math.floor(cp / 0x40) % 0x40,
      0x80 + cp % 0x40
    )
  end
  return string.char(
    0xF0 + math.floor(cp / 0x40000),
    0x80 + math.floor(cp / 0x1000) % 0x40,
    0x80 + math.floor(cp / 0x40) % 0x40,
    0x80 + cp % 0x40
  )
end

-- Kitty Graphics Protocol Unicode placeholder character (`U+10EEEE`) and the
-- official 297-entry row/column diacritic table (`rowcolumn-diacritics.txt`).
local PLACEHOLDER_CHAR = utf8_char(0x10EEEE)
local DIACRITIC_HEX = vim.split(
  "0305,030D,030E,0310,0312,033D,033E,033F,0346,034A,034B,034C,0350,0351,0352,0357,035B,0363,0364,0365,0366,0367,0368,0369,036A,036B,036C,036D,036E,036F,0483,0484,0485,0486,0487,0592,0593,0594,0595,0597,0598,0599,059C,059D,059E,059F,05A0,05A1,05A8,05A9,05AB,05AC,05AF,05C4,0610,0611,0612,0613,0614,0615,0616,0617,0657,0658,0659,065A,065B,065D,065E,06D6,06D7,06D8,06D9,06DA,06DB,06DC,06DF,06E0,06E1,06E2,06E4,06E7,06E8,06EB,06EC,0730,0732,0733,0735,0736,073A,073D,073F,0740,0741,0743,0745,0747,0749,074A,07EB,07EC,07ED,07EE,07EF,07F0,07F1,07F3,0816,0817,0818,0819,081B,081C,081D,081E,081F,0820,0821,0822,0823,0825,0826,0827,0829,082A,082B,082C,082D,0951,0953,0954,0F82,0F83,0F86,0F87,135D,135E,135F,17DD,193A,1A17,1A75,1A76,1A77,1A78,1A79,1A7A,1A7B,1A7C,1B6B,1B6D,1B6E,1B6F,1B70,1B71,1B72,1B73,1CD0,1CD1,1CD2,1CDA,1CDB,1CE0,1DC0,1DC1,1DC3,1DC4,1DC5,1DC6,1DC7,1DC8,1DC9,1DCB,1DCC,1DD1,1DD2,1DD3,1DD4,1DD5,1DD6,1DD7,1DD8,1DD9,1DDA,1DDB,1DDC,1DDD,1DDE,1DDF,1DE0,1DE1,1DE2,1DE3,1DE4,1DE5,1DE6,1DFE,20D0,20D1,20D4,20D5,20D6,20D7,20DB,20DC,20E1,20E7,20E9,20F0,2CEF,2CF0,2CF1,2DE0,2DE1,2DE2,2DE3,2DE4,2DE5,2DE6,2DE7,2DE8,2DE9,2DEA,2DEB,2DEC,2DED,2DEE,2DEF,2DF0,2DF1,2DF2,2DF3,2DF4,2DF5,2DF6,2DF7,2DF8,2DF9,2DFA,2DFB,2DFC,2DFD,2DFE,2DFF,A66F,A67C,A67D,A6F0,A6F1,A8E0,A8E1,A8E2,A8E3,A8E4,A8E5,A8E6,A8E7,A8E8,A8E9,A8EA,A8EB,A8EC,A8ED,A8EE,A8EF,A8F0,A8F1,AAB0,AAB2,AAB3,AAB7,AAB8,AABE,AABF,AAC1,FE20,FE21,FE22,FE23,FE24,FE25,FE26,10A0F,10A38,1D185,1D186,1D187,1D188,1D189,1D1AA,1D1AB,1D1AC,1D1AD,1D242,1D243,1D244",
  ","
)
local DIACRITICS = {}
for i, hex in ipairs(DIACRITIC_HEX) do
  DIACRITICS[i - 1] = utf8_char(tonumber(hex, 16) --[[@as integer]])
end
local MAX_DIACRITIC_INDEX = #DIACRITIC_HEX - 1

local next_image_id = ID_POOL_START
---@type integer[]
local free_image_ids = {}
---@type table<integer, string>
local id_hl_cache = {}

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
---@type (fun(data: string))?
local active_ui_send = nil
---@type (fun())?
local refresh_callback = nil

-- In-flight probe accumulator.
local inflight = {
  kitty_ok = false,
  kitty_rejected = nil, ---@type string?
  xtversion = nil, ---@type string?
}

local ffi_loaded, ffi_ioctl_ok = false, false
local ok_ffi_mod, ffi_mod = pcall(require, "ffi")
local has_ffi = ok_ffi_mod and ffi_mod ~= nil

-- Cache of 4x horizontally supersampled cubic Bézier easing tables keyed by
-- pixel width (`px_w`), so scrolling does not recompute Newton inversions.
---@type table<integer, number[]>
local bezier_lut_cache = {}
local BEZIER_LUT_CACHE_LIMIT = 16
local bezier_lut_cache_count = 0

---@class diffview.KittyRasterResult
---@field rgba string Raw RGBA bytes (`px_w * px_h * 4`, row-major top-to-bottom).
---@field px_w integer Image width in pixels (`cols * cell_w`).
---@field px_h integer Image height in pixels (`rows * cell_h`).
---@field occupied table<integer, boolean> 0-based `row * cols + col` cells with non-zero alpha.
---@field has_pixels boolean True when at least one pixel has non-zero alpha.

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

---Check whether Neovim renders Kitty `U+10EEEE` Unicode placeholders (with
---row/column diacritics) as single-column cells. Under `'ambiwidth'` = `"double"`,
---placeholders take two columns and clip/misalign the fixed-width overlay.
---@return boolean
function M.placeholder_is_single_width()
  return vim.fn.strdisplaywidth(PLACEHOLDER_CHAR) == 1
    and vim.fn.strdisplaywidth(PLACEHOLDER_CHAR .. DIACRITICS[0] .. DIACRITICS[0]) == 1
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

  if not M.placeholder_is_single_width() then
    return false, "Kitty U=1 placeholders require single-column display width"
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

---Register a callback invoked whenever session eligibility changes (e.g., UI
---attach/detach, `'termguicolors'`, or `'ambiwidth'`) require active ribbon
---instances to re-evaluate their renderer backend.
---@param cb? fun()
function M.set_refresh_callback(cb)
  refresh_callback = cb
end

---Reset cached probe state and cell metrics, notifying any in-flight callers
---that their pending probe was cancelled and triggering any registered refresh
---callback so active ribbons downgrade or re-probe immediately.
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
  active_ui_send = nil
  for _, cb in ipairs(pending) do
    pcall(cb, false, reason)
  end
  if refresh_callback then
    pcall(refresh_callback)
  end
end

---Install session lifecycle listeners that invalidate cached cell pixel metrics
---on `VimResized` and reset cached probe state whenever attached UIs,
---`'termguicolors'`, or `'ambiwidth'` change.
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
    pattern = { "termguicolors", "ambiwidth" },
    callback = function(ev)
      invalidate_session_probe(
        string.format("Kitty probe cancelled: %s changed", ev.match or "option")
      )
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
  active_ui_send = ui_send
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

---Evaluate the horizontal-tangent cubic Bézier S-curve matching `meld`
---(`P0=(0,0), P1=(0.5,0), P2=(0.5,1), P3=(1,1)`) at horizontal fraction
---`x in [0, 1]`. Because `x'(u) = 1.5*(1 - 2u + 2u^2) >= 0.5` everywhere on
---`[0, 1]`, Newton-Raphson converges to machine precision in 6 iterations.
---@param x number
---@return number
function M.cubic_bezier_y(x)
  if x <= 0 then
    return 0
  elseif x >= 1 then
    return 1
  end
  local u = x
  for _ = 1, 6 do
    local om = 1 - u
    local xu = 1.5 * u * om + u * u * u
    local dx = 1.5 * (1 - 2 * u + 2 * u * u)
    u = u - (xu - x) / dx
    if u < 0 then
      u = 0
    elseif u > 1 then
      u = 1
    end
  end
  return u * u * (3 - 2 * u)
end

---Return a cached 4x horizontally supersampled cubic Bézier LUT of length
---`4 * px_w` for pixel columns `0 .. px_w - 1`.
---@param px_w integer
---@return number[]
local function get_bezier_lut(px_w)
  local lut = bezier_lut_cache[px_w]
  if lut then
    return lut
  end
  if bezier_lut_cache_count >= BEZIER_LUT_CACHE_LIMIT then
    bezier_lut_cache = {}
    bezier_lut_cache_count = 0
  end
  lut = {}
  local inv_w = 1 / px_w
  local idx = 1
  for px = 0, px_w - 1 do
    lut[idx] = M.cubic_bezier_y((px + 0.125) * inv_w)
    lut[idx + 1] = M.cubic_bezier_y((px + 0.375) * inv_w)
    lut[idx + 2] = M.cubic_bezier_y((px + 0.625) * inv_w)
    lut[idx + 3] = M.cubic_bezier_y((px + 0.875) * inv_w)
    idx = idx + 4
  end
  bezier_lut_cache[px_w] = lut
  bezier_lut_cache_count = bezier_lut_cache_count + 1
  return lut
end

---Unpack a 24-bit RGB integer (`0xRRGGBB`) into `r, g, b` bytes (`0..255`).
---@param gui integer
---@return integer r, integer g, integer b
local function unpack_rgb(gui)
  return bit.band(bit.rshift(gui, 16), 0xFF),
    bit.band(bit.rshift(gui, 8), 0xFF),
    bit.band(gui, 0xFF)
end

---Convert one side's `[top, bottom]` row bounds to pixel-row coordinates.
---Empty 0-line insertion/deletion gaps get a thin crisp tip (`gap_px` tall)
---flush against the cell-row boundary, or `[0, gap_px]` at BOF (`y == 0`),
---keeping true negative coordinates when off-screen above row 0.
---@param top number
---@param bottom number
---@param cell_h integer
---@param gap_px number
---@return number, number
local function side_pixel_bounds(top, bottom, cell_h, gap_px)
  if bottom > top then
    return top * cell_h, bottom * cell_h
  end
  local y = top * cell_h
  if y == 0 then
    return 0, gap_px
  end
  return y - gap_px, y
end

---Rasterise `ribbons` into an anti-aliased RGBA pixel buffer (`cols * cell_w`
---by `rows * cell_h`) using horizontal-tangent cubic Bézier S-curves with 4x
---horizontal supersampling, exact analytical vertical edge coverage, and
---seamless touching-edge compositing. When `sep_color` (a 24-bit RGB integer
---or `{ fg?: integer, bg?: integer }`) is provided, draws a centred vertical
---divider through occupied centre cells: opaque outside ribbons right up to
---the anti-aliased curve edge, and softly semi-visible (`SEP_RIBBON_ALPHA`)
---through solid ribbons so the divider stays visually contiguous without
---breaking (supporting both thin `fg` lines and inverted `bg` separator bars).
---@param ribbons diffview.RibbonSpan[]
---@param cols integer
---@param rows integer
---@param cell_w integer
---@param cell_h integer
---@param palette diffview.RibbonPalette
---@param sep_color? integer|{ fg?: integer, bg?: integer }
---@return diffview.KittyRasterResult
function M.rasterize_rgba(ribbons, cols, rows, cell_w, cell_h, palette, sep_color)
  local px_w = cols * cell_w
  local px_h = rows * cell_h
  local byte_len = px_w * px_h * 4
  local occupied = {}

  if px_w <= 0 or px_h <= 0 or #ribbons == 0 then
    return {
      rgba = (byte_len > 0 and byte_len <= MAX_RASTER_BYTES) and string.rep("\0", byte_len) or "",
      px_w = math.max(0, px_w),
      px_h = math.max(0, px_h),
      occupied = occupied,
      has_pixels = false,
    }
  end

  local gap_px = math.max(2, math.floor(cell_h * 0.2 + 0.5))
  local min_thick = math.max(1.5, cell_h * 0.12)
  local half_min = min_thick * 0.5
  local stride = px_w * 4
  local has_pixels = false
  local floor, ceil, min, max = math.floor, math.ceil, math.min, math.max

  -- Precompute coloured ribbon geometry before allocating the pixel buffer so
  -- empty or uncoloured ribbon lists never allocate large RGBA arrays.
  local items = {}
  for _, r in ipairs(ribbons) do
    local color = palette and palette[r.kind]
    if color and color.gui ~= nil then
      local sr, sg, sb = unpack_rgb(color.gui)
      local lt, lb = side_pixel_bounds(r.left_top, r.left_bottom, cell_h, gap_px)
      local rt, rb = side_pixel_bounds(r.right_top, r.right_bottom, cell_h, gap_px)
      items[#items + 1] = {
        sr = sr,
        sg = sg,
        sb = sb,
        lt = lt,
        lb = lb,
        dt = rt - lt,
        db = rb - lb,
      }
    end
  end

  if #items == 0 or byte_len > MAX_RASTER_BYTES then
    return {
      rgba = (#items == 0 and byte_len <= MAX_RASTER_BYTES) and string.rep("\0", byte_len) or "",
      px_w = px_w,
      px_h = px_h,
      occupied = occupied,
      has_pixels = false,
    }
  end

  local use_ffi = has_ffi
  local buf
  if use_ffi then
    local ok_alloc, allocated = pcall(ffi_mod.new, "uint8_t[?]", byte_len)
    if not ok_alloc or not allocated then
      return {
        rgba = "",
        px_w = px_w,
        px_h = px_h,
        occupied = occupied,
        has_pixels = false,
      }
    end
    buf = allocated
  else
    buf = {}
    for i = 0, byte_len - 1 do
      buf[i] = 0
    end
  end

  local bez = get_bezier_lut(px_w)

  local function write_single(it, py, off, cell_col)
    local py_next = py + 1
    local c0 = max(0, min(it.k0, py_next) - max(it.t0, py))
    local c1 = max(0, min(it.k1, py_next) - max(it.t1, py))
    local c2 = max(0, min(it.k2, py_next) - max(it.t2, py))
    local c3 = max(0, min(it.k3, py_next) - max(it.t3, py))
    local a = min(255, floor((c0 + c1 + c2 + c3) * 0.25 * 255 + 0.5))
    if a > 0 then
      buf[off] = it.sr
      buf[off + 1] = it.sg
      buf[off + 2] = it.sb
      buf[off + 3] = a
      has_pixels = true
      occupied[floor(py / cell_h) * cols + cell_col] = true
    end
  end

  local function add_two_subsample(py, py_next, t1, k1, t2, k2)
    local a2, b2 = max(t2, py), min(k2, py_next)
    local l2 = b2 > a2 and (b2 - a2) or 0
    local a1, b1 = max(t1, py), min(k1, py_next)
    local l1 = b1 > a1 and (b1 - a1) or 0
    if l1 > 0 and l2 > 0 then
      local ov = min(b1, b2) - max(a1, a2)
      if ov > 0 then
        l1 = l1 - ov
      end
    end
    return l1, l2
  end

  local col_items = {}
  local hit_list = {}

  for px = 0, px_w - 1 do
    local bidx = px * 4 + 1
    local b0, b1, b2, b3 = bez[bidx], bez[bidx + 1], bez[bidx + 2], bez[bidx + 3]

    local n_col = 0
    local col_py_min = px_h
    local col_py_max = -1

    for i = 1, #items do
      local it = items[i]
      local lt, lb, dt, db = it.lt, it.lb, it.dt, it.db

      local t0, k0 = lt + dt * b0, lb + db * b0
      if k0 - t0 < min_thick then
        local m = (t0 + k0) * 0.5
        t0, k0 = m - half_min, m + half_min
      end
      local t1, k1 = lt + dt * b1, lb + db * b1
      if k1 - t1 < min_thick then
        local m = (t1 + k1) * 0.5
        t1, k1 = m - half_min, m + half_min
      end
      local t2, k2 = lt + dt * b2, lb + db * b2
      if k2 - t2 < min_thick then
        local m = (t2 + k2) * 0.5
        t2, k2 = m - half_min, m + half_min
      end
      local t3, k3 = lt + dt * b3, lb + db * b3
      if k3 - t3 < min_thick then
        local m = (t3 + k3) * 0.5
        t3, k3 = m - half_min, m + half_min
      end

      local py0 = max(0, floor(min(t0, t1, t2, t3)))
      local py1 = min(px_h - 1, ceil(max(k0, k1, k2, k3)) - 1)
      if py1 >= py0 then
        n_col = n_col + 1
        local entry = col_items[n_col]
        if not entry then
          entry = {}
          col_items[n_col] = entry
        end
        entry.sr, entry.sg, entry.sb = it.sr, it.sg, it.sb
        entry.t0, entry.k0 = t0, k0
        entry.t1, entry.k1 = t1, k1
        entry.t2, entry.k2 = t2, k2
        entry.t3, entry.k3 = t3, k3
        entry.py0, entry.py1 = py0, py1
        if py0 < col_py_min then
          col_py_min = py0
        end
        if py1 > col_py_max then
          col_py_max = py1
        end
      end
    end

    if n_col == 1 then
      local cell_col = floor(px / cell_w)
      local px_off = px * 4
      local it = col_items[1]
      for py = it.py0, it.py1 do
        write_single(it, py, py * stride + px_off, cell_col)
      end
    elseif n_col >= 2 then
      local cell_col = floor(px / cell_w)
      local px_off = px * 4
      for py = col_py_min, col_py_max do
        local n_hits = 0
        for ci = 1, n_col do
          local it = col_items[ci]
          if py >= it.py0 and py <= it.py1 then
            n_hits = n_hits + 1
            hit_list[n_hits] = it
          end
        end

        if n_hits == 1 then
          write_single(hit_list[1], py, py * stride + px_off, cell_col)
        elseif n_hits == 2 then
          local h1, h2 = hit_list[1], hit_list[2]
          local py_next = py + 1
          local l1a, l2a = add_two_subsample(py, py_next, h1.t0, h1.k0, h2.t0, h2.k0)
          local l1b, l2b = add_two_subsample(py, py_next, h1.t1, h1.k1, h2.t1, h2.k1)
          local l1c, l2c = add_two_subsample(py, py_next, h1.t2, h1.k2, h2.t2, h2.k2)
          local l1d, l2d = add_two_subsample(py, py_next, h1.t3, h1.k3, h2.t3, h2.k3)
          local cov1 = l1a + l1b + l1c + l1d
          local cov2 = l2a + l2b + l2c + l2d
          local sum_cov = cov1 + cov2
          local a = min(255, floor(sum_cov * 0.25 * 255 + 0.5))
          if a > 0 then
            local off = py * stride + px_off
            local inv = 1 / sum_cov
            buf[off] = floor((h1.sr * cov1 + h2.sr * cov2) * inv + 0.5)
            buf[off + 1] = floor((h1.sg * cov1 + h2.sg * cov2) * inv + 0.5)
            buf[off + 2] = floor((h1.sb * cov1 + h2.sb * cov2) * inv + 0.5)
            buf[off + 3] = a
            has_pixels = true
            occupied[floor(py / cell_h) * cols + cell_col] = true
          end
        elseif n_hits >= 3 then
          local py_next = py + 1
          local sum_r, sum_g, sum_b, sum_cov = 0, 0, 0, 0
          for s = 0, 3 do
            local uncov = { py, py_next }
            local n_uncov = 2
            for hi = n_hits, 1, -1 do
              if n_uncov == 0 then
                break
              end
              local it = hit_list[hi]
              local ta, tb
              if s == 0 then
                ta, tb = it.t0, it.k0
              elseif s == 1 then
                ta, tb = it.t1, it.k1
              elseif s == 2 then
                ta, tb = it.t2, it.k2
              else
                ta, tb = it.t3, it.k3
              end
              if tb > py and ta < py_next then
                local next_uncov = {}
                local nn = 0
                for ui = 1, n_uncov, 2 do
                  local u0, u1 = uncov[ui], uncov[ui + 1]
                  local c0 = max(ta, u0)
                  local c1 = min(tb, u1)
                  if c1 > c0 then
                    local len = c1 - c0
                    sum_r = sum_r + it.sr * len
                    sum_g = sum_g + it.sg * len
                    sum_b = sum_b + it.sb * len
                    sum_cov = sum_cov + len
                    if c0 > u0 then
                      nn = nn + 2
                      next_uncov[nn - 1] = u0
                      next_uncov[nn] = c0
                    end
                    if c1 < u1 then
                      nn = nn + 2
                      next_uncov[nn - 1] = c1
                      next_uncov[nn] = u1
                    end
                  else
                    nn = nn + 2
                    next_uncov[nn - 1] = u0
                    next_uncov[nn] = u1
                  end
                end
                uncov = next_uncov
                n_uncov = nn
              end
            end
          end
          local a = min(255, floor(sum_cov * 0.25 * 255 + 0.5))
          if a > 0 then
            local off = py * stride + px_off
            local inv = 1 / sum_cov
            buf[off] = floor(sum_r * inv + 0.5)
            buf[off + 1] = floor(sum_g * inv + 0.5)
            buf[off + 2] = floor(sum_b * inv + 0.5)
            buf[off + 3] = a
            has_pixels = true
            occupied[floor(py / cell_h) * cols + cell_col] = true
          end
        end
      end
    end
  end

  -- Draw a contiguous centred vertical divider across occupied centre cells:
  -- 100% opaque outside ribbons right up to the anti-aliased edge, and softly
  -- semi-visible (`SEP_RIBBON_ALPHA`) through solid ribbons.
  if sep_color ~= nil and has_pixels then
    local sep_fg, sep_bg
    if type(sep_color) == "number" then
      sep_fg = sep_color
    elseif type(sep_color) == "table" then
      sep_fg = sep_color.fg
      sep_bg = sep_color.bg
    end

    if sep_fg ~= nil or sep_bg ~= nil then
      local sep_col = floor(cols / 2)
      local cell_px0 = sep_col * cell_w
      local cell_px1 = min(px_w - 1, cell_px0 + cell_w - 1)
      local stroke_w = max(1, floor(cell_w / 10 + 0.5))
      local sep_px0 = cell_px0 + floor((cell_w - stroke_w) / 2)
      local sep_px1 = min(px_w - 1, sep_px0 + stroke_w - 1)
      local fr, fg_c, fb
      if sep_fg ~= nil then
        fr, fg_c, fb = unpack_rgb(sep_fg)
      end
      local br, bg_c, bb
      if sep_bg ~= nil then
        br, bg_c, bb = unpack_rgb(sep_bg)
      end
      local ribbon_keep = 1 - SEP_RIBBON_ALPHA

      for row = 0, rows - 1 do
        if occupied[row * cols + sep_col] then
          local py_start = row * cell_h
          local py_end = py_start + cell_h - 1
          for py = py_start, py_end do
            local row_off = py * stride
            local px_lo = sep_bg ~= nil and cell_px0 or sep_px0
            local px_hi = sep_bg ~= nil and cell_px1 or sep_px1
            for px = px_lo, px_hi do
              local is_stroke = sep_fg ~= nil and px >= sep_px0 and px <= sep_px1
              local dr, dg, db
              if is_stroke then
                dr, dg, db = fr, fg_c, fb
              else
                dr, dg, db = br, bg_c, bb
              end
              local off = row_off + px * 4
              local da_byte = buf[off + 3]
              if da_byte == 0 then
                buf[off] = dr
                buf[off + 1] = dg
                buf[off + 2] = db
                buf[off + 3] = 255
              else
                local rw = da_byte * (1 / 255) * ribbon_keep
                local dw = 1 - rw
                buf[off] = floor(buf[off] * rw + dr * dw + 0.5)
                buf[off + 1] = floor(buf[off + 1] * rw + dg * dw + 0.5)
                buf[off + 2] = floor(buf[off + 2] * rw + db * dw + 0.5)
                buf[off + 3] = 255
              end
            end
          end
        end
      end
    end
  end

  local rgba
  if use_ffi then
    rgba = ffi_mod.string(buf, byte_len)
  else
    local chunks = {}
    local chunk_size = 200
    for start = 0, byte_len - 1, chunk_size do
      local stop = min(byte_len - 1, start + chunk_size - 1)
      chunks[#chunks + 1] = string.char(unpack_tbl(buf, start, stop))
    end
    rgba = table.concat(chunks)
  end

  return {
    rgba = rgba,
    px_w = px_w,
    px_h = px_h,
    occupied = occupied,
    has_pixels = has_pixels,
  }
end

---Allocate the next unique 24-bit Kitty image ID within Diffview's dedicated
---`"DV"` namespace (`0x445601..0x44FFFE`), recycling released IDs first so
---global highlight groups stay bounded by concurrently live slots.
---@return integer
local function alloc_image_id()
  local recycled = table.remove(free_image_ids)
  if recycled then
    return recycled
  end
  local id = next_image_id
  next_image_id = next_image_id + 1
  if next_image_id > ID_POOL_END then
    next_image_id = ID_POOL_START
  end
  return id
end

---Return a released Kitty image ID to the free pool for reuse.
---@param id? integer
local function release_image_id(id)
  if id then
    free_image_ids[#free_image_ids + 1] = id
  end
end

---Get or define the foreground highlight group carrying a 24-bit Kitty image ID.
---Sets `blend = 0` so window transparency (`'winblend'`) cannot alter the RGB
---foreground encoding the image ID.
---@param id integer
---@return string
local function get_id_hl_group(id)
  local name = id_hl_cache[id]
  if name then
    return name
  end
  name = string.format("DiffviewRibbonKitty_%06x", id)
  api.nvim_set_hl(0, name, { fg = id, blend = 0 })
  id_hl_cache[id] = name
  return name
end

---Clear cached Kitty image-ID highlight groups (called on `ColorScheme`).
function M.clear_hl_cache()
  id_hl_cache = {}
end

local B64_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

---Base64-encode binary `data`, preferring Neovim's built-in `vim.base64.encode`.
---@param data string
---@return string
function M.base64_encode(data)
  if vim.base64 and vim.base64.encode then
    return vim.base64.encode(data)
  end
  local out = {}
  local len = #data
  local i = 1
  while i <= len do
    local a = data:byte(i) or 0
    local b = i + 1 <= len and data:byte(i + 1) or 0
    local c = i + 2 <= len and data:byte(i + 2) or 0
    local n = bit.lshift(a, 16) + bit.lshift(b, 8) + c
    local c1 = bit.band(bit.rshift(n, 18), 63) + 1
    local c2 = bit.band(bit.rshift(n, 12), 63) + 1
    local c3 = bit.band(bit.rshift(n, 6), 63) + 1
    local c4 = bit.band(n, 63) + 1
    out[#out + 1] = B64_ALPHABET:sub(c1, c1)
      .. B64_ALPHABET:sub(c2, c2)
      .. (i + 1 <= len and B64_ALPHABET:sub(c3, c3) or "=")
      .. (i + 2 <= len and B64_ALPHABET:sub(c4, c4) or "=")
    i = i + 3
  end
  return table.concat(out)
end

---Encode a chunked Kitty Graphics Protocol `a=T,f=32,U=1,C=1,q=2` RGBA
---transmission and virtual placement sequence for `id`.
---@param id integer
---@param rgba string
---@param px_w integer
---@param px_h integer
---@param cols integer
---@param rows integer
---@return string
function M.encode_transmit(id, rgba, px_w, px_h, cols, rows)
  local encoded = M.base64_encode(rgba)
  local total = #encoded
  if total <= CHUNK_SIZE then
    return string.format(
      "\027_Ga=T,f=32,s=%d,v=%d,c=%d,r=%d,U=1,C=1,q=2,i=%d,m=0;%s\027\\",
      px_w,
      px_h,
      cols,
      rows,
      id,
      encoded
    )
  end

  local parts = {}
  local pos = 1
  local first = true
  while pos <= total do
    local stop = math.min(total, pos + CHUNK_SIZE - 1)
    local more = stop < total and 1 or 0
    local chunk = encoded:sub(pos, stop)
    if first then
      parts[#parts + 1] = string.format(
        "\027_Ga=T,f=32,s=%d,v=%d,c=%d,r=%d,U=1,C=1,q=2,i=%d,m=%d;%s\027\\",
        px_w,
        px_h,
        cols,
        rows,
        id,
        more,
        chunk
      )
      first = false
    else
      parts[#parts + 1] = string.format("\027_Gm=%d;%s\027\\", more, chunk)
    end
    pos = stop + 1
  end
  return table.concat(parts)
end

---Encode a Kitty Graphics Protocol image deletion command (`d=I,q=2`) that
---frees stored pixel data for `id`.
---@param id integer
---@return string
function M.encode_delete(id)
  return string.format("\027_Ga=d,d=I,i=%d,q=2\027\\", id)
end

---Build plain divider lines showing only the optional centre separator.
---@param cols integer
---@param rows integer
---@param sep_char? string
---@return string[] lines
---@return { [1]: integer, [2]: integer, [3]: integer, [4]: string }[] hls
local function build_blank_grid(cols, rows, sep_char)
  local lines = {}
  local hls = {}
  local sep_col = math.floor(cols / 2)
  if sep_char then
    local sep_len = #sep_char
    local line = string.rep(" ", sep_col) .. sep_char .. string.rep(" ", cols - sep_col - 1)
    for row = 0, rows - 1 do
      lines[row + 1] = line
      hls[#hls + 1] = { row, sep_col, sep_col + sep_len, "WinSeparator" }
    end
  else
    local blank = string.rep(" ", cols)
    for row = 0, rows - 1 do
      lines[row + 1] = blank
    end
  end
  return lines, hls
end

---Build buffer lines and extmark highlights placing Kitty `U+10EEEE` Unicode
---placeholder cells only on cells touched by non-transparent ribbon pixels,
---leaving empty cells as native text (with `sep_char` on the centre column).
---@param id integer
---@param cols integer
---@param rows integer
---@param occupied table<integer, boolean>
---@param sep_char? string
---@return string[] lines
---@return { [1]: integer, [2]: integer, [3]: integer, [4]: string }[] hls
function M.build_placeholder_grid(id, cols, rows, occupied, sep_char)
  local id_hl = get_id_hl_group(id)
  local sep_col = math.floor(cols / 2)
  local lines = {}
  local hls = {}

  for row = 0, rows - 1 do
    local row_diac = row <= MAX_DIACRITIC_INDEX and DIACRITICS[row] or nil
    local parts = {}
    local byte_col = 0
    local run_start = 0
    local run_hl = nil

    local function flush_run()
      if run_hl and byte_col > run_start then
        hls[#hls + 1] = { row, run_start, byte_col, run_hl }
      end
      run_hl = nil
    end

    local row_base = row * cols
    for col = 0, cols - 1 do
      local ch = " "
      local hl = nil
      if row_diac and col <= MAX_DIACRITIC_INDEX and occupied[row_base + col] then
        ch = PLACEHOLDER_CHAR .. row_diac .. DIACRITICS[col]
        hl = id_hl
      elseif sep_char and col == sep_col then
        ch = sep_char
        hl = "WinSeparator"
      end

      if hl ~= run_hl then
        flush_run()
        if hl then
          run_start = byte_col
          run_hl = hl
        end
      end
      parts[#parts + 1] = ch
      byte_col = byte_col + #ch
    end

    flush_run()
    lines[row + 1] = table.concat(parts)
  end

  return lines, hls
end

---Send raw escape data through the active `nvim_ui_send` (or mocked sender).
---@param data string
---@param ui_send? fun(data: string)
local function send_ui(data, ui_send)
  local fn = ui_send or active_ui_send
  if not fn then
    ---@diagnostic disable-next-line: undefined-field -- Neovim 0.12 API.
    fn = api.nvim_ui_send
  end
  if type(fn) == "function" then
    pcall(fn, data)
  end
end

---Free any Kitty image IDs held by `slot.backend_state`.
---@param slot diffview.RibbonSlot
---@param ui_send? fun(data: string)
function M.clear_slot_images(slot, ui_send)
  local st = slot.backend_state
  if not st then
    return
  end
  if st.ids then
    if st.uploaded then
      for _, id in ipairs(st.ids) do
        if st.uploaded[id] then
          send_ui(M.encode_delete(id), ui_send)
        end
      end
      st.uploaded = {}
    elseif st.active_idx and st.active_idx > 0 then
      local active_id = st.ids[st.active_idx]
      if active_id then
        send_ui(M.encode_delete(active_id), ui_send)
      end
    end
  end
  st.active_idx = 0
end

---@class diffview.KittyRendererDeps
---@field write_divider fun(buf: integer, win: integer, lines: string[], hls: table[], winbar_opts?: { width: integer, sep_char: string })
---@field close_slot_float fun(slot: diffview.RibbonSlot)
---@field build_render_key fun(render_style: string, ctx: diffview.RibbonRenderCtx): string
---@field fallback_render_slot? fun(ctx: diffview.RibbonRenderCtx)
---@field ui_send? fun(data: string)
---@field cell_px_opts? diffview.KittyCellPxOpts

---Create a `diffview.RibbonRenderer` backed by double-buffered Kitty Graphics
---Protocol Unicode placeholders (`U=1`).
---@param deps diffview.KittyRendererDeps
---@return diffview.RibbonRenderer
function M.create_renderer(deps)
  return {
    name = "kitty",
    render_slot = function(ctx)
      local slot = ctx.slot
      if not (slot.buf and slot.float_win) then
        return
      end

      local metrics = M.get_cell_px(deps.cell_px_opts)
      -- Fall back to Unicode when cell pixel metrics are unverified guesses
      -- (aspect ratio mismatch shifts/shrinks Kitty placements) or when the
      -- divider exceeds the 297-row/col Unicode placeholder diacritic table.
      if
        metrics.source == "fallback"
        or ctx.height > MAX_DIACRITIC_INDEX + 1
        or ctx.width > MAX_DIACRITIC_INDEX + 1
      then
        M.clear_slot_images(slot, deps.ui_send)
        if deps.fallback_render_slot then
          deps.fallback_render_slot(ctx)
        else
          local lines, hls = build_blank_grid(ctx.width, ctx.height, ctx.sep_char)
          deps.write_divider(slot.buf, slot.float_win, lines, hls)
        end
        return
      end

      -- Ensure the overlay float never blends placeholder foreground colours
      -- (which carry the 24-bit Kitty image ID).
      pcall(api.nvim_set_option_value, "winblend", 0, { win = slot.float_win })

      local cell_w, cell_h = metrics.width, metrics.height
      local grid_key = string.format("%d:%d:%d:%d", ctx.width, ctx.height, cell_w, cell_h)
      local render_key = deps.build_render_key("kitty:" .. grid_key, ctx)

      local st = slot.backend_state
      if not st then
        st = {
          ids = { alloc_image_id(), alloc_image_id() },
          active_idx = 0,
          uploaded = {},
          grid_key = nil,
        }
        slot.backend_state = st
      end

      if slot.render_key == render_key then
        return
      end

      -- Ghostty requires deleting existing virtual-placement image IDs when
      -- the `cols x rows` or pixel grid changes before re-transmitting.
      if st.grid_key ~= nil and st.grid_key ~= grid_key then
        M.clear_slot_images(slot, deps.ui_send)
      end
      st.grid_key = grid_key

      local wb_opts = ctx.has_winbar and { width = ctx.width, sep_char = ctx.sep_char } or nil

      if ctx.is_empty or #ctx.ribbons == 0 then
        M.clear_slot_images(slot, deps.ui_send)
        slot.render_key = render_key
        local lines, hls = build_blank_grid(ctx.width, ctx.height, ctx.sep_char)
        deps.write_divider(slot.buf, slot.float_win, lines, hls, wb_opts)
        return
      end

      local ras = M.rasterize_rgba(
        ctx.ribbons,
        ctx.width,
        ctx.height,
        cell_w,
        cell_h,
        ctx.palette,
        ctx.sep_char and ctx.sep_color or nil
      )
      if not ras.has_pixels then
        M.clear_slot_images(slot, deps.ui_send)
        slot.render_key = render_key
        local lines, hls = build_blank_grid(ctx.width, ctx.height, ctx.sep_char)
        deps.write_divider(slot.buf, slot.float_win, lines, hls, wb_opts)
        return
      end

      local next_idx = st.active_idx == 1 and 2 or 1
      local next_id = st.ids[next_idx]

      -- Transmit to the inactive buffer ID without synchronously deleting the
      -- previous ID: `nvim_ui_send` flushes before Neovim's TUI redraws the
      -- replacement placeholder cells, so keeping both IDs resident across
      -- same-grid swaps prevents a blank-frame flash. Both IDs are bounded
      -- (two per slot) and deleted together on grid resize, empty frame, or
      -- slot destruction.
      send_ui(M.encode_transmit(next_id, ras.rgba, ras.px_w, ras.px_h, ctx.width, ctx.height), deps.ui_send)
      st.uploaded = st.uploaded or {}
      st.uploaded[next_id] = true
      local lines, hls = M.build_placeholder_grid(next_id, ctx.width, ctx.height, ras.occupied, ctx.sep_char)
      deps.write_divider(slot.buf, slot.float_win, lines, hls, wb_opts)

      st.active_idx = next_idx
      slot.render_key = render_key
    end,
    destroy_slot = function(slot)
      local st = slot.backend_state
      M.clear_slot_images(slot, deps.ui_send)
      if st and st.ids then
        release_image_id(st.ids[2])
        release_image_id(st.ids[1])
      end
      slot.backend_state = nil
      deps.close_slot_float(slot)
    end,
  }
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
  active_ui_send = nil
  bezier_lut_cache = {}
  bezier_lut_cache_count = 0
  id_hl_cache = {}
  free_image_ids = {}
  next_image_id = ID_POOL_START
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
M.ID_POOL_START = ID_POOL_START
M.MAX_RASTER_BYTES = MAX_RASTER_BYTES
M.PLACEHOLDER_CHAR = PLACEHOLDER_CHAR
M.DIACRITICS = DIACRITICS
M.DEFAULT_CELL_W = DEFAULT_CELL_W
M.DEFAULT_CELL_H = DEFAULT_CELL_H
M.MAX_PLACEHOLDER_ROWS = MAX_DIACRITIC_INDEX + 1
M.SEP_RIBBON_ALPHA = SEP_RIBBON_ALPHA

return M
