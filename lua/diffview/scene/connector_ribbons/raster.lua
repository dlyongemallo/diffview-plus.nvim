-- Sub-cell Unicode rasterisation for `connector_ribbons.lua`. Renders ribbon
-- bands onto a cell grid using half-blocks (`▀`/`▄`/`█`), Unicode 13 sextants
-- (`U+1FB00..U+1FB3B`), or smooth-mosaic wedges (`U+1FB3C..U+1FB67` plus
-- `◢◣◤◥`). Terminal detection for the Legacy Computing style auto-fallback
-- lives here because `effective_raster_style` depends on it.

local bit = require("bit")
local palette_mod = require("diffview.scene.connector_ribbons.palette")

local api = vim.api

local M = {}

local get_hl_group = palette_mod.get_hl_group

---@alias diffview.RibbonKind "add"|"delete"|"change"

---@class diffview.RibbonColor
---@field gui? integer
---@field cterm? integer

---@alias diffview.RibbonPalette table<diffview.RibbonKind, diffview.RibbonColor?>

---@class diffview.RibbonHunk
---@field kind diffview.RibbonKind
---@field left_start integer
---@field left_count integer
---@field right_start integer
---@field right_count integer

---@class diffview.RibbonSpan
---@field kind diffview.RibbonKind
---@field left_top number
---@field left_bottom number
---@field right_top number
---@field right_bottom number

---@class diffview.RibbonViewport
---@field win integer
---@field topline integer
---@field botline integer
---@field text_row integer
---@field height integer
---@field skip_rows integer
---@field topfill_delta integer
---@field line_count integer

---@class diffview.RibbonSlot
---@field left_sym string
---@field right_sym string
---@field left Window
---@field right Window
---@field uses_split boolean
---@field target_width integer
---@field win? integer Backing divider split window (for `width >= 3`).
---@field split_buf? integer Scratch buffer inside `win`.
---@field float_win? integer Exact-span overlay float covering `[left_sep .. right_sep]`.
---@field float_cfg_key? string Last `{ row, col, width, height }` applied to `float_win`.
---@field buf? integer Scratch buffer displayed in `float_win` with rendered ribbons.
---@field render_key? string
---@field backend_state? table Optional backend-private per-slot state (e.g., Kitty image IDs).

---@class diffview.RibbonRenderCtx
---@field slot diffview.RibbonSlot
---@field ribbons diffview.RibbonSpan[]
---@field width integer
---@field height integer
---@field palette diffview.RibbonPalette
---@field style DiffviewConnectorRibbonStyle
---@field sep_char string
---@field sep_color? integer|{ fg?: integer, bg?: integer } `WinSeparator` 24-bit RGB colour(s) for Kitty divider strokes.
---@field has_winbar? boolean True when the overlay float covers a 1-row winbar cap above row 0.
---@field is_empty boolean

---@class diffview.RibbonRenderer
---@field name string
---@field render_slot fun(ctx: diffview.RibbonRenderCtx)
---@field destroy_slot fun(slot: diffview.RibbonSlot)
---@field check_warnings? fun(ribbons: ConnectorRibbons, style: DiffviewConnectorRibbonStyle)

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

local CHAR_UPPER_HALF = utf8_char(0x2580) -- ▀
local CHAR_LOWER_HALF = utf8_char(0x2584) -- ▄
local CHAR_FULL_BLOCK = utf8_char(0x2588) -- █
local CHAR_LOWER_ONE_EIGHTH = utf8_char(0x2581) -- ▁
local CHAR_UPPER_ONE_EIGHTH = utf8_char(0x2594) -- ▔
local WEDGE_GAP_HEIGHT = 0.125

---Map a 6-bit sextant mask (bits 0..5 = TL, TR, ML, MR, BL, BR) to its Unicode
---character (`U+1FB00..U+1FB3B`, with `▌`, `▐`, `█`, and `" "` at masks 21, 42,
---63, and 0).
---@param mask integer
---@return string
local function sextant_char(mask)
  if mask <= 0 then
    return " "
  elseif mask == 21 then
    return utf8_char(0x258C)
  elseif mask == 42 then
    return utf8_char(0x2590)
  elseif mask >= 63 then
    return CHAR_FULL_BLOCK
  end
  local offset = 1
  if mask > 21 then
    offset = offset + 1
  end
  if mask > 42 then
    offset = offset + 1
  end
  return utf8_char(0x1FB00 + mask - offset)
end

local SEXTANT_LUT = {}
for m = 0, 63 do
  SEXTANT_LUT[m] = sextant_char(m)
end

local WEDGE_BELOW = {
  [0] = {
    [1] = utf8_char(0x1FB4D),
    [2] = utf8_char(0x1FB4F),
    [3] = utf8_char(0x25E3), -- ◣
  },
  [1] = {
    [0] = utf8_char(0x1FB42),
    [2] = utf8_char(0x1FB51),
    [3] = utf8_char(0x1FB3F),
  },
  [2] = {
    [0] = utf8_char(0x1FB44),
    [1] = utf8_char(0x1FB46),
    [3] = utf8_char(0x1FB3D),
  },
  [3] = {
    [0] = utf8_char(0x25E2), -- ◢
    [1] = utf8_char(0x1FB4A),
    [2] = utf8_char(0x1FB48),
  },
}

local WEDGE_ABOVE = {
  [0] = {
    [1] = utf8_char(0x1FB63),
    [2] = utf8_char(0x1FB65),
    [3] = utf8_char(0x25E5), -- ◥
  },
  [1] = {
    [0] = utf8_char(0x1FB58),
    [2] = utf8_char(0x1FB67),
    [3] = utf8_char(0x1FB55),
  },
  [2] = {
    [0] = utf8_char(0x1FB5A),
    [1] = utf8_char(0x1FB5C),
    [3] = utf8_char(0x1FB53),
  },
  [3] = {
    [0] = utf8_char(0x25E4), -- ◤
    [1] = utf8_char(0x1FB60),
    [2] = utf8_char(0x1FB5E),
  },
}
local STEEP_BELOW = {
  rise_top = { [1] = utf8_char(0x1FB41), [2] = utf8_char(0x1FB43), [3] = utf8_char(0x1FB45) },
  rise_bot = { [0] = utf8_char(0x1FB4B), [1] = utf8_char(0x1FB49), [2] = utf8_char(0x1FB47) },
  fall_bot = { [0] = utf8_char(0x1FB40), [1] = utf8_char(0x1FB3E), [2] = utf8_char(0x1FB3C) },
  fall_top = { [1] = utf8_char(0x1FB4C), [2] = utf8_char(0x1FB4E), [3] = utf8_char(0x1FB50) },
}

local STEEP_ABOVE = {
  rise_top = { [1] = utf8_char(0x1FB57), [2] = utf8_char(0x1FB59), [3] = utf8_char(0x1FB5B) },
  rise_bot = { [0] = utf8_char(0x1FB61), [1] = utf8_char(0x1FB5F), [2] = utf8_char(0x1FB5D) },
  fall_bot = { [0] = utf8_char(0x1FB56), [1] = utf8_char(0x1FB54), [2] = utf8_char(0x1FB52) },
  fall_top = { [1] = utf8_char(0x1FB62), [2] = utf8_char(0x1FB64), [3] = utf8_char(0x1FB66) },
}

local FLAT_BELOW = { [1] = SEXTANT_LUT[60], [2] = SEXTANT_LUT[48] }
local FLAT_ABOVE = { [1] = SEXTANT_LUT[3], [2] = SEXTANT_LUT[15] }

---Check whether a terminal `TERM` identifier alone unambiguously identifies a
---terminal with built-in geometric Legacy Computing (`U+1FB00..U+1FB6F`)
---rendering (used for multi-UI and `--remote-ui` validation where server
---environment variables may not match the displaying client).
---@param term_name? string
---@return boolean
local function term_name_supports_legacy_computing(term_name)
  if type(term_name) ~= "string" or term_name == "" then
    return false
  end
  return term_name == "xterm-kitty"
    or term_name == "xterm-ghostty"
    or term_name == "wezterm"
    or term_name == "foot"
    or term_name == "foot-extra"
    or term_name == "foot-direct"
    or term_name == "contour"
end

---Detect whether the active terminal natively renders Unicode 13.0 Symbols for
---Legacy Computing (`U+1FB00..U+1FB6F`, including smooth mosaic wedges).
---
---No terminal escape sequence can probe glyph rendering reliably (width queries
---only report column width, not missing-glyph tofu). Detection is therefore
---conservative: it checks direct-TTY sessions against known terminals with
---built-in geometric Legacy Computing renderers and verifies single-column
---display width. Multiplexers (`tmux`/`screen`/`zellij`), SSH without
---forwarded vars, remote UIs whose `term_name` does not match, and GUIs return
---`false` unless `style = "wedge"` is set explicitly.
---@param env? table<string, string?>
---@param uis? table[]
---@return boolean
local function supports_legacy_computing(env, uis)
  if
    vim.fn.strdisplaywidth(CHAR_FULL_BLOCK) ~= 1
    or vim.fn.strdisplaywidth(SEXTANT_LUT[1]) ~= 1
    or vim.fn.strdisplaywidth(SEXTANT_LUT[21]) ~= 1
    or vim.fn.strdisplaywidth(SEXTANT_LUT[42]) ~= 1
    or vim.fn.strdisplaywidth(WEDGE_BELOW[1][0]) ~= 1
    or vim.fn.strdisplaywidth(WEDGE_ABOVE[1][2]) ~= 1
    or vim.fn.strdisplaywidth(WEDGE_BELOW[3][0]) ~= 1
  then
    return false
  end

  local e = env or vim.env
  if
    (e.TMUX and e.TMUX ~= "")
    or (e.STY and e.STY ~= "")
    or (e.ZELLIJ and e.ZELLIJ ~= "")
    or (e.ZELLIJ_SESSION_NAME and e.ZELLIJ_SESSION_NAME ~= "")
  then
    return false
  end

  if not env and vim.g.neovide ~= nil then
    return false
  end
  local term = e.TERM or ""
  local prog = e.TERM_PROGRAM or ""

  local ui_list = uis or api.nvim_list_uis()
  if #ui_list > 0 then
    -- Every attached UI receiving rendered buffers must be a TTY; reject mixed
    -- GUI/TUI sessions so GUIs without Legacy Computing font coverage stay safe.
    for _, ui in ipairs(ui_list) do
      if not ui.stdout_tty then
        return false
      end
    end
    -- When multiple TTY UIs are attached, or a single UI reports a `term_name`
    -- that differs from the server's `TERM` (e.g., `--remote-ui`), validate
    -- every UI directly from its own `term_name` instead of trusting server env.
    if #ui_list > 1 then
      for _, ui in ipairs(ui_list) do
        if not term_name_supports_legacy_computing(ui.term_name) then
          return false
        end
      end
      return true
    end
    local ui_term = ui_list[1].term_name
    if type(ui_term) == "string" and ui_term ~= "" and ui_term ~= term then
      return term_name_supports_legacy_computing(ui_term)
    end
  end

  if (e.KITTY_WINDOW_ID and e.KITTY_WINDOW_ID ~= "") or term == "xterm-kitty" then
    return true
  end
  if
    (e.GHOSTTY_RESOURCES_DIR and e.GHOSTTY_RESOURCES_DIR ~= "")
    or term == "xterm-ghostty"
    or prog == "ghostty"
  then
    return true
  end
  if
    (e.WEZTERM_EXECUTABLE and e.WEZTERM_EXECUTABLE ~= "")
    or (e.WEZTERM_PANE and e.WEZTERM_PANE ~= "")
    or prog == "WezTerm"
  then
    return true
  end
  if term == "foot" or term == "foot-extra" or term == "foot-direct" then
    return true
  end
  if e.WT_SESSION and e.WT_SESSION ~= "" then
    return true
  end
  if (e.CONTOUR_PROFILE and e.CONTOUR_PROFILE ~= "") or prog == "contour" then
    return true
  end
  local konsole_ver = tonumber(e.KONSOLE_VERSION or "")
  if konsole_ver and konsole_ver >= 240000 then
    return true
  end

  return false
end

---Smooth S-curve easing (Ken Perlin's smootherstep: zero first and second
---derivatives at `t = 0` and `t = 1`).
---@param t number
---@return number
local function ease(t)
  return t * t * t * (t * (t * 6 - 15) + 10)
end

---Convert one side's `[top, bottom]` row bounds to sub-row coordinates. Empty
---insertion/deletion gaps occupy 1 sub-row just above the gap (`[y - 1, y]`),
---except a gap sitting right at the top boundary (`y == 0`, e.g., BOF) which
---occupies `[0, 1]` so the tip stays visible. Negative off-screen gaps keep
---their true negative coordinates so interpolation slopes off the top edge
---before clipping instead of snapping onto row 0.
---@param top number
---@param bottom number
---@param sub_y integer
---@return number, number
local function side_sub_bounds(top, bottom, sub_y)
  if bottom > top then
    return top * sub_y, bottom * sub_y
  end
  local y = top * sub_y
  if y == 0 then
    return 0, 1
  end
  return y - 1, y
end

---Ensure a band spans at least 1 sub-row so steep thin ribbons stay unbroken.
---@param top number
---@param bottom number
---@return number, number
local function ensure_min_thickness(top, bottom)
  if bottom - top >= 1 then
    return top, bottom
  end
  local mid = (top + bottom) * 0.5
  return mid - 0.5, mid + 0.5
end

---Resolve the effective rasterisation style after checking terminal capability
---(for `"auto"`) and glyph display widths. Under `'ambiwidth'` = `"double"`,
---block and Legacy Computing glyphs occupy two columns and would clip inside a
---narrow divider; fall back to single-column space cells (`"block"`) with
---background highlights.
---@param style DiffviewConnectorRibbonStyle
---@return "halfblock"|"sextant"|"wedge"|"block"
local function effective_raster_style(style)
  local target = style
  if target == "auto" or target == "kitty" then
    target = supports_legacy_computing() and "wedge" or "halfblock"
  end

  if target == "wedge" then
    if
      vim.fn.strdisplaywidth(CHAR_FULL_BLOCK) == 1
      and vim.fn.strdisplaywidth(CHAR_LOWER_ONE_EIGHTH) == 1
      and vim.fn.strdisplaywidth(CHAR_UPPER_ONE_EIGHTH) == 1
      and vim.fn.strdisplaywidth(SEXTANT_LUT[1]) == 1
      and vim.fn.strdisplaywidth(SEXTANT_LUT[21]) == 1
      and vim.fn.strdisplaywidth(SEXTANT_LUT[42]) == 1
      and vim.fn.strdisplaywidth(WEDGE_BELOW[1][0]) == 1
      and vim.fn.strdisplaywidth(WEDGE_ABOVE[1][2]) == 1
      and vim.fn.strdisplaywidth(WEDGE_BELOW[3][0]) == 1
    then
      return "wedge"
    end
    return "block"
  end

  if target == "sextant" then
    if
      vim.fn.strdisplaywidth(CHAR_FULL_BLOCK) == 1
      and vim.fn.strdisplaywidth(SEXTANT_LUT[1]) == 1
      and vim.fn.strdisplaywidth(SEXTANT_LUT[21]) == 1
      and vim.fn.strdisplaywidth(SEXTANT_LUT[42]) == 1
    then
      return "sextant"
    end
    return "block"
  end

  if
    vim.fn.strdisplaywidth(CHAR_FULL_BLOCK) == 1
    and vim.fn.strdisplaywidth(CHAR_UPPER_HALF) == 1
    and vim.fn.strdisplaywidth(CHAR_LOWER_HALF) == 1
  then
    return "halfblock"
  end
  return "block"
end

---Map a continuous line segment crossing a unit cell from `(0, yL)` to
---`(1, yR)` to the nearest smooth mosaic wedge glyph (filling below the line
---when `fill_below` is true, or above it when false), plus a canonical edge
---signature so touching complementary ribbons merge seamlessly into one cell.
---@param yL number
---@param yR number
---@param fill_below boolean
---@return string? glyph `nil` when the cell is empty.
---@return string state `"full"`, `"empty"`, or an edge signature.
local function edge_to_wedge(yL, yR, fill_below)
  if yL <= 0 and yR <= 0 then
    if fill_below then
      return CHAR_FULL_BLOCK, "full"
    end
    return nil, "empty"
  end
  if yL >= 1 and yR >= 1 then
    if fill_below then
      return nil, "empty"
    end
    return CHAR_FULL_BLOCK, "full"
  end

  -- Steep edges crossing BOTH horizontal boundaries (`y = 0` and `y = 1`)
  -- inside a single cell must be handled symmetrically by their midpoint
  -- `x_mid` rather than clamping one endpoint to a single-boundary wedge.
  if yL > 1 and yR < 0 then
    local x_mid = (yL - 0.5) / (yL - yR)
    if x_mid <= 0.25 then
      return fill_below and CHAR_FULL_BLOCK or nil, fill_below and "full" or "empty"
    elseif x_mid >= 0.75 then
      return fill_below and nil or CHAR_FULL_BLOCK, fill_below and "empty" or "full"
    end
    return fill_below and SEXTANT_LUT[42] or SEXTANT_LUT[21], "vsplit_r"
  elseif yL < 0 and yR > 1 then
    local x_mid = (0.5 - yL) / (yR - yL)
    if x_mid <= 0.25 then
      return fill_below and nil or CHAR_FULL_BLOCK, fill_below and "empty" or "full"
    elseif x_mid >= 0.75 then
      return fill_below and CHAR_FULL_BLOCK or nil, fill_below and "full" or "empty"
    end
    return fill_below and SEXTANT_LUT[21] or SEXTANT_LUT[42], "vsplit_f"
  end

  local thin_thresh = WEDGE_GAP_HEIGHT * 0.5
  local steep_tbl = fill_below and STEEP_BELOW or STEEP_ABOVE
  if yL > yR then
    -- Rising left-to-right.
    if yR < 0 and yL > 0 then
      local x_top = yL / (yL - yR)
      if x_top < 0.25 then
        if fill_below then
          return CHAR_FULL_BLOCK, "full"
        end
        if yL >= thin_thresh then
          return steep_tbl.rise_top[1], "sr_top:1"
        end
        return nil, "empty"
      elseif x_top <= 0.75 then
        local ql = math.max(1, math.min(3, math.floor(yL * 3 + 0.5)))
        return steep_tbl.rise_top[ql], "sr_top:" .. ql
      end
    elseif yL > 1 and yR < 1 then
      local x_bot = (yL - 1) / (yL - yR)
      if x_bot > 0.75 then
        if not fill_below then
          return CHAR_FULL_BLOCK, "full"
        end
        if yR <= 1 - thin_thresh then
          return steep_tbl.rise_bot[2], "sr_bot:2"
        end
        return nil, "empty"
      elseif x_bot >= 0.25 then
        local qr = math.max(0, math.min(2, math.floor(yR * 3 + 0.5)))
        return steep_tbl.rise_bot[qr], "sr_bot:" .. qr
      end
    end
  elseif yL < yR then
    -- Falling left-to-right.
    if yR > 1 and yL < 1 then
      local x_bot = (1 - yL) / (yR - yL)
      if x_bot < 0.25 then
        if not fill_below then
          return CHAR_FULL_BLOCK, "full"
        end
        if yL <= 1 - thin_thresh then
          return steep_tbl.fall_bot[2], "sf_bot:2"
        end
        return nil, "empty"
      elseif x_bot <= 0.75 then
        local ql = math.max(0, math.min(2, math.floor(yL * 3 + 0.5)))
        return steep_tbl.fall_bot[ql], "sf_bot:" .. ql
      end
    elseif yL < 0 and yR > 0 then
      local x_top = -yL / (yR - yL)
      if x_top > 0.75 then
        if fill_below then
          return CHAR_FULL_BLOCK, "full"
        end
        if yR >= thin_thresh then
          return steep_tbl.fall_top[1], "sf_top:1"
        end
        return nil, "empty"
      elseif x_top >= 0.25 then
        local qr = math.max(1, math.min(3, math.floor(yR * 3 + 0.5)))
        return steep_tbl.fall_top[qr], "sf_top:" .. qr
      end
    end
  end

  local cl = math.max(0, math.min(1, yL))
  local cr = math.max(0, math.min(1, yR))
  local ql = math.floor(cl * 3 + 0.5)
  local qr = math.floor(cr * 3 + 0.5)
  if ql == qr then
    if ql == 0 then
      if fill_below then
        return CHAR_FULL_BLOCK, "full"
      end
      if math.max(yL, yR) >= thin_thresh then
        return CHAR_UPPER_ONE_EIGHTH, "thin_top"
      end
      return nil, "empty"
    elseif ql == 3 then
      if not fill_below then
        return CHAR_FULL_BLOCK, "full"
      end
      if math.min(yL, yR) <= 1 - thin_thresh then
        return CHAR_LOWER_ONE_EIGHTH, "thin_bot"
      end
      return nil, "empty"
    end
    local flat_tbl = fill_below and FLAT_BELOW or FLAT_ABOVE
    return flat_tbl[ql], "flat:" .. ql
  end

  local diag_tbl = fill_below and WEDGE_BELOW or WEDGE_ABOVE
  return diag_tbl[ql][qr], "e:" .. ql .. ":" .. qr
end

---Read the user's vertical window separator character, guaranteed single-column.
---@return string
local function vertical_sep_char()
  local ok, fc = pcall(function()
    return vim.opt_global.fillchars:get()
  end)
  local ch = ok and fc and fc.vert or nil
  if not ch or ch == "" then
    ch = utf8_char(0x2502) -- │
  end
  if vim.fn.strdisplaywidth(ch) ~= 1 then
    return "|"
  end
  return ch
end

---Rasterise `ribbons` onto a `width x height` terminal cell grid using
---Unicode Legacy Computing smooth mosaic wedges (`U+1FB3C..U+1FB67` + `◢◣◤◥`),
---falling back per-cell to 2x3 sextants only when both top and bottom edges of
---a thin ribbon cross inside the same cell.
---@param ribbons diffview.RibbonSpan[]
---@param width integer
---@param height integer
---@param palette diffview.RibbonPalette
---@param sep_char? string
---@return string[] lines
---@return { [1]: integer, [2]: integer, [3]: integer, [4]: string }[] hls
local function rasterize_wedge(ribbons, width, height, palette, sep_char)
  local sep_col = math.floor(width / 2)
  if #ribbons == 0 then
    local lines = {}
    local hls = {}
    if sep_char then
      local sep_len = #sep_char
      local line = string.rep(" ", sep_col) .. sep_char .. string.rep(" ", width - sep_col - 1)
      for row = 0, height - 1 do
        lines[row + 1] = line
        hls[#hls + 1] = { row, sep_col, sep_col + sep_len, "WinSeparator" }
      end
    else
      local blank = string.rep(" ", width)
      for row = 0, height - 1 do
        lines[row + 1] = blank
      end
    end
    return lines, hls
  end

  -- Precompute per-ribbon, per-column continuous row bounds `[top_L, top_R]`
  -- and `[bot_L, bot_R]` in cell-row coordinates. Zero-line tips taper down to
  -- `WEDGE_GAP_HEIGHT` (`1/8` cell, matching `▁`/`▔` and the anchor underline)
  -- instead of clamping to a thick `1/3`-cell block.
  local curves = {}
  local half_min = WEDGE_GAP_HEIGHT * 0.5
  for _, r in ipairs(ribbons) do
    if palette[r.kind] then
      local lt, lb
      if r.left_bottom > r.left_top then
        lt, lb = r.left_top, r.left_bottom
      elseif r.left_top == 0 then
        lt, lb = 0, WEDGE_GAP_HEIGHT
      else
        lt, lb = r.left_top - WEDGE_GAP_HEIGHT, r.left_top
      end

      local rt, rb
      if r.right_bottom > r.right_top then
        rt, rb = r.right_top, r.right_bottom
      elseif r.right_top == 0 then
        rt, rb = 0, WEDGE_GAP_HEIGHT
      else
        rt, rb = r.right_top - WEDGE_GAP_HEIGHT, r.right_top
      end

      local cols = {}
      for col = 0, width - 1 do
        local e0 = ease(col / width)
        local e1 = ease((col + 1) / width)
        local tl, bl = lt + (rt - lt) * e0, lb + (rb - lb) * e0
        if bl - tl < WEDGE_GAP_HEIGHT then
          local m = (tl + bl) * 0.5
          tl, bl = m - half_min, m + half_min
        end
        local tr, br = lt + (rt - lt) * e1, lb + (rb - lb) * e1
        if br - tr < WEDGE_GAP_HEIGHT then
          local m = (tr + br) * 0.5
          tr, br = m - half_min, m + half_min
        end
        cols[col] = {
          tl = tl,
          tr = tr,
          bl = bl,
          br = br,
        }
      end
      curves[#curves + 1] = { kind = r.kind, lt = lt, lb = lb, rt = rt, rb = rb, cols = cols }
    end
  end

  -- Helper: evaluate a single thin/complex cell using 2x3 sextant sampling.
  local function sextant_fallback_cell(row, col)
    local k1, m1, n1 = nil, 0, 0
    local k2, m2, n2 = nil, 0, 0
    local total_mask = 0
    local mask_bit = 1
    local grid_w = width * 2
    local sy0 = row * 3
    local sx0 = col * 2
    for dy = 0, 2 do
      local sy = sy0 + dy
      for dx = 0, 1 do
        local sx = sx0 + dx
        local step = ease((sx + 0.5) / grid_w)
        local hit = nil
        local cy = sy + 0.5
        for _, c in ipairs(curves) do
          local top, bot = ensure_min_thickness(
            (c.lt + (c.rt - c.lt) * step) * 3,
            (c.lb + (c.rb - c.lb) * step) * 3
          )
          if cy >= top and cy < bot then
            hit = c.kind
          end
        end
        if hit then
          total_mask = total_mask + mask_bit
          if not k1 or hit == k1 then
            k1 = hit
            m1 = m1 + mask_bit
            n1 = n1 + 1
          elseif not k2 or hit == k2 then
            k2 = hit
            m2 = m2 + mask_bit
            n2 = n2 + 1
          else
            m2 = m2 + mask_bit
            n2 = n2 + 1
          end
        end
        mask_bit = mask_bit * 2
      end
    end
    if k1 and not k2 then
      local c1 = palette[k1]
      if m1 == 63 then
        return CHAR_FULL_BLOCK, get_hl_group(c1, c1)
      end
      return SEXTANT_LUT[m1], get_hl_group(c1, nil)
    elseif k1 and k2 then
      if total_mask == 63 then
        return SEXTANT_LUT[m1], get_hl_group(palette[k1], palette[k2])
      elseif n1 >= n2 then
        return SEXTANT_LUT[total_mask], get_hl_group(palette[k1], nil)
      else
        return SEXTANT_LUT[total_mask], get_hl_group(palette[k2], nil)
      end
    end
    return nil, nil
  end

  local lines = {}
  local hls = {}
  for row = 0, height - 1 do
    local chars = {}
    local byte_pos = 0
    local run_hl = nil
    local run_start = 0

    local function flush_run()
      if run_hl and byte_pos > run_start then
        hls[#hls + 1] = { row, run_start, byte_pos, run_hl }
      end
    end

    for col = 0, width - 1 do
      local state = nil
      local use_sextant = false

      for _, c in ipairs(curves) do
        local seg = c.cols[col]
        local tl = seg.tl - row
        local tr = seg.tr - row
        local bl = seg.bl - row
        local br = seg.br - row

        if not ((bl <= 0 and br <= 0) or (tl >= 1 and tr >= 1)) then
          local top_above = tl <= 0 and tr <= 0
          local bot_below = bl >= 1 and br >= 1

          if top_above and bot_below then
            state = { mode = "full", kind = c.kind }
            use_sextant = false
          elseif bot_below then
            local ch, sig = edge_to_wedge(tl, tr, true)
            if sig == "full" then
              state = { mode = "full", kind = c.kind }
              use_sextant = false
            elseif sig ~= "empty" and ch then
              if not use_sextant then
                if not state then
                  state = { mode = "edge", fill_below = true, ch = ch, sig = sig, kind = c.kind }
                elseif
                  state.mode == "full"
                  or (state.mode == "edge" and not state.fill_below and state.sig == sig)
                then
                  state = { mode = "dual", ch = ch, fg_kind = c.kind, bg_kind = state.kind }
                else
                  use_sextant = true
                end
              end
            end
          elseif top_above then
            local ch, sig = edge_to_wedge(bl, br, false)
            if sig == "full" then
              state = { mode = "full", kind = c.kind }
              use_sextant = false
            elseif sig ~= "empty" and ch then
              if not use_sextant then
                if not state then
                  state = { mode = "edge", fill_below = false, ch = ch, sig = sig, kind = c.kind }
                elseif
                  state.mode == "full"
                  or (state.mode == "edge" and state.fill_below and state.sig == sig)
                then
                  state = { mode = "dual", ch = ch, fg_kind = c.kind, bg_kind = state.kind }
                else
                  use_sextant = true
                end
              end
            end
          else
            use_sextant = true
          end
        end
      end

      local ch, hl
      if use_sextant then
        ch, hl = sextant_fallback_cell(row, col)
      elseif state then
        if state.mode == "full" then
          local col_c = palette[state.kind]
          ch = CHAR_FULL_BLOCK
          hl = get_hl_group(col_c, col_c)
        elseif state.mode == "dual" then
          ch = state.ch
          hl = get_hl_group(palette[state.fg_kind], palette[state.bg_kind])
        else
          ch = state.ch
          hl = get_hl_group(palette[state.kind], nil)
        end
      end

      if not ch then
        if sep_char and col == sep_col then
          ch = sep_char
          hl = "WinSeparator"
        else
          ch = " "
          hl = nil
        end
      end

      if hl ~= run_hl then
        flush_run()
        run_hl = hl
        run_start = byte_pos
      end
      chars[#chars + 1] = ch
      byte_pos = byte_pos + #ch
    end

    flush_run()
    lines[row + 1] = table.concat(chars)
  end

  return lines, hls
end

---Rasterise `ribbons` onto a `width x height` terminal cell grid using
---`"halfblock"` (1x2 sub-cells), `"sextant"` (2x3 sub-cells), `"wedge"`
---(smooth Legacy Computing diagonals), or single-column `"block"` fallback
---when `'ambiwidth'` makes block glyphs double-width.
---When `sep_char` is provided, empty centre cells draw a single `WinSeparator`
---line so unchanged regions keep one crisp divider instead of double borders.
---@param ribbons diffview.RibbonSpan[]
---@param width integer
---@param height integer
---@param palette diffview.RibbonPalette
---@param style DiffviewConnectorRibbonStyle
---@param sep_char? string
---@return string[] lines
---@return { [1]: integer, [2]: integer, [3]: integer, [4]: string }[] hls -- 0-based { row, byte_start, byte_end, hl_group }
local function rasterize(ribbons, width, height, palette, style, sep_char)
  if width < 1 or height < 1 then
    return {}, {}
  end

  local render_style = effective_raster_style(style)
  if render_style == "wedge" then
    return rasterize_wedge(ribbons, width, height, palette, sep_char)
  end
  local sub_x = render_style == "sextant" and 2 or 1
  local sub_y = render_style == "sextant" and 3 or (render_style == "halfblock" and 2 or 1)
  local grid_w = width * sub_x
  local grid_h = height * sub_y
  local center_col = math.floor(width / 2)

  -- Sparse sub-pixel grid: `grid[sy][sx] = kind` (0-based `sy`, `sx`).
  ---@type table<integer, table<integer, diffview.RibbonKind>>
  local grid = {}

  for _, r in ipairs(ribbons) do
    if palette[r.kind] then
      local lt, lb = side_sub_bounds(r.left_top, r.left_bottom, sub_y)
      local rt, rb = side_sub_bounds(r.right_top, r.right_bottom, sub_y)
      for sx = 0, grid_w - 1 do
        local step = ease((sx + 0.5) / grid_w)
        local top = lt + (rt - lt) * step
        local bot = lb + (rb - lb) * step
        top, bot = ensure_min_thickness(top, bot)

        -- Paint sub-rows whose vertical centre `(sy + 0.5)` falls within `[top, bot]`.
        local y0 = math.max(0, math.floor(top + 0.5))
        local y1 = math.min(grid_h - 1, math.ceil(bot - 0.5) - 1)
        if y1 < y0 then
          -- Guarantee at least one sub-row when the band straddles a boundary inside the viewport.
          local mid_y = math.floor((top + bot) * 0.5)
          if mid_y >= 0 and mid_y < grid_h then
            y0, y1 = mid_y, mid_y
          end
        end
        for sy = y0, y1 do
          local row_tbl = grid[sy]
          if not row_tbl then
            row_tbl = {}
            grid[sy] = row_tbl
          end
          row_tbl[sx] = r.kind
        end
      end
    end
  end

  local lines = {}
  local hls = {}

  for row = 0, height - 1 do
    local parts = {}
    local byte_col = 0
    local run_start = nil
    local run_hl = nil

    local function flush_run()
      if run_hl and run_start and byte_col > run_start then
        hls[#hls + 1] = { row, run_start, byte_col, run_hl }
      end
      run_start = nil
      run_hl = nil
    end

    for col = 0, width - 1 do
      local ch = " "
      local hl = nil

      if render_style == "block" then
        local r0 = grid[row]
        local k = r0 and r0[col] or nil
        if k then
          ch = " "
          hl = get_hl_group(nil, palette[k])
        end
      elseif render_style == "halfblock" then
        local r0 = grid[row * 2]
        local r1 = grid[row * 2 + 1]
        local top_k = r0 and r0[col] or nil
        local bot_k = r1 and r1[col] or nil
        if top_k and bot_k then
          if top_k == bot_k then
            local c = palette[top_k]
            ch = CHAR_FULL_BLOCK
            hl = get_hl_group(c, c)
          else
            ch = CHAR_UPPER_HALF
            hl = get_hl_group(palette[top_k], palette[bot_k])
          end
        elseif top_k then
          ch = CHAR_UPPER_HALF
          hl = get_hl_group(palette[top_k], nil)
        elseif bot_k then
          ch = CHAR_LOWER_HALF
          hl = get_hl_group(palette[bot_k], nil)
        end
      else
        -- Sextant (2x3): collect bitmasks and counts per distinct kind in this cell.
        local k1, m1, n1 = nil, 0, 0
        local k2, m2, n2 = nil, 0, 0
        local total_mask = 0
        local mask_bit = 1
        local sy0 = row * 3
        local sx0 = col * 2
        for dy = 0, 2 do
          local r_tbl = grid[sy0 + dy]
          for dx = 0, 1 do
            local k = r_tbl and r_tbl[sx0 + dx] or nil
            if k then
              total_mask = total_mask + mask_bit
              if not k1 or k == k1 then
                k1 = k
                m1 = m1 + mask_bit
                n1 = n1 + 1
              elseif not k2 or k == k2 then
                k2 = k
                m2 = m2 + mask_bit
                n2 = n2 + 1
              else
                -- Third colour in one cell: fold into the second colour.
                m2 = m2 + mask_bit
                n2 = n2 + 1
              end
            end
            mask_bit = mask_bit * 2
          end
        end

        if k1 and not k2 then
          local c1 = palette[k1]
          if m1 == 63 then
            ch = CHAR_FULL_BLOCK
            hl = get_hl_group(c1, c1)
          else
            ch = SEXTANT_LUT[m1]
            hl = get_hl_group(c1, nil)
          end
        elseif k1 and k2 then
          if total_mask == 63 then
            -- Full cell split across two touching ribbons: seamless `fg`/`bg`.
            ch = SEXTANT_LUT[m1]
            hl = get_hl_group(palette[k1], palette[k2])
          else
            -- Partially empty cell: keep background transparent to preserve
            -- transparent terminals, using the dominant colour for the mask.
            local c = n1 >= n2 and palette[k1] or palette[k2]
            ch = SEXTANT_LUT[total_mask]
            hl = get_hl_group(c, nil)
          end
        end
      end

      if not hl and sep_char and col == center_col then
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

M.utf8_char = utf8_char
M.sextant_char = sextant_char
M.term_name_supports_legacy_computing = term_name_supports_legacy_computing
M.supports_legacy_computing = supports_legacy_computing
M.ease = ease
M.side_sub_bounds = side_sub_bounds
M.ensure_min_thickness = ensure_min_thickness
M.effective_raster_style = effective_raster_style
M.edge_to_wedge = edge_to_wedge
M.vertical_sep_char = vertical_sep_char
M.rasterize_wedge = rasterize_wedge
M.rasterize = rasterize

M.CHAR_UPPER_HALF = CHAR_UPPER_HALF
M.CHAR_LOWER_HALF = CHAR_LOWER_HALF
M.CHAR_FULL_BLOCK = CHAR_FULL_BLOCK
M.CHAR_LOWER_ONE_EIGHTH = CHAR_LOWER_ONE_EIGHTH
M.CHAR_UPPER_ONE_EIGHTH = CHAR_UPPER_ONE_EIGHTH
M.WEDGE_GAP_HEIGHT = WEDGE_GAP_HEIGHT

return M
