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
local PROBE_TIMEOUT_MS = 250
local MAX_RASTER_BYTES = 16 * 1024 * 1024
local DEFAULT_CELL_W = 10
local DEFAULT_CELL_H = 20
local MIN_CELL_W, MAX_CELL_W = 4, 128
local MIN_CELL_H, MAX_CELL_H = 6, 256
local unpack_tbl = table.unpack or unpack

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
---just above the gap, or `[0, gap_px]` at BOF (`y == 0`), keeping true
---negative coordinates when off-screen above row 0.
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
---seamless touching-edge compositing.
---@param ribbons diffview.RibbonSpan[]
---@param cols integer
---@param rows integer
---@param cell_w integer
---@param cell_h integer
---@param palette diffview.RibbonPalette
---@return diffview.KittyRasterResult
function M.rasterize_rgba(ribbons, cols, rows, cell_w, cell_h, palette)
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
  bezier_lut_cache = {}
  bezier_lut_cache_count = 0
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
M.MAX_RASTER_BYTES = MAX_RASTER_BYTES
M.DEFAULT_CELL_W = DEFAULT_CELL_W
M.DEFAULT_CELL_H = DEFAULT_CELL_H

return M
