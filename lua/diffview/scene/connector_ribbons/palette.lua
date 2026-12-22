-- Highlight resolution and cached highlight-group creation for
-- `connector_ribbons.lua`. The highlight-group cache lives here so the
-- `:ColorScheme` autocmd and the `_test.clear_hl_cache` helper reset it via
-- `M.clear_cache()`.

local api = vim.api

local M = {}

local hl_cache = {}

---Resolve a highlight group name after applying window-local `'winhighlight'`
---remaps (since `nvim_get_hl(0, ...)` ignores `'winhighlight'`).
---@param win integer
---@param group string
---@return string
local function resolve_winhl_group(win, group)
  local ok, winhl = pcall(function()
    return vim.wo[win].winhighlight
  end)
  if not ok or not winhl or winhl == "" then
    return group
  end
  for _, entry in ipairs(vim.split(winhl, ",", { trimempty = true })) do
    local src, dst = entry:match("^([^:]+):(.+)$")
    if src == group and dst ~= "" then
      return dst
    end
  end
  return group
end

---Extract a colour specification from `hl` (an `nvim_get_hl` table), preferring
---`bg` / `ctermbg` over `fg` / `ctermfg`.
---@param hl table?
---@return diffview.RibbonColor?
local function hl_to_color(hl)
  if not hl then
    return nil
  end
  local gui = hl.bg
  local cterm = hl.ctermbg
  if gui == nil then
    gui = hl.fg
  end
  if cterm == nil then
    cterm = hl.ctermfg
  end
  if gui == nil and cterm == nil then
    return nil
  end
  return { gui = gui, cterm = cterm }
end

---Extract a colour specification from `group` as displayed in `win`.
---@param win integer
---@param group string
---@return diffview.RibbonColor?
local function window_hl_color(win, group)
  local target = resolve_winhl_group(win, group)
  return hl_to_color(api.nvim_get_hl(0, { name = target, link = false }))
end

---Extract a colour specification from a globally defined highlight group,
---bypassing any window-local `'winhighlight'` remaps.
---@param group string
---@return diffview.RibbonColor?
local function global_hl_color(group)
  return hl_to_color(api.nvim_get_hl(0, { name = group, link = false }))
end

---Merge `override` on top of `fallback`, independently per `gui` / `cterm`
---channel so a GUI-only or cterm-only override keeps the other channel's
---fallback colour instead of nulling it. Returns `nil` only when both inputs
---are `nil`.
---@param override? diffview.RibbonColor
---@param fallback? diffview.RibbonColor
---@return diffview.RibbonColor?
local function merge_colors(override, fallback)
  if not override then
    return fallback
  end
  if not fallback then
    return override
  end
  return {
    gui = override.gui or fallback.gui,
    cterm = override.cterm or fallback.cterm,
  }
end

---Resolve add/delete/change ribbon colours for one pair of windows.
---
---`DiffviewRibbonAdd` / `DiffviewRibbonChange` / `DiffviewRibbonDelete` act as
---opt-in overrides: a colorscheme (or the user) can define any of them to pin
---the ribbon colour independently of the line body. Each group is read
---globally (`winhighlight` does not apply), and merges on top of the
---window-local fallback per channel: a GUI-only or cterm-only override keeps
---the opposite channel's fallback intact so terminals without
---`'termguicolors'` still see a `ctermbg` and Kitty ribbons still see a
---`gui` colour. An unset or empty group lets the fallback carry both
---channels, so `enhanced_diff_hl` and per-window `winhighlight` remaps still
---drive the ribbon colour out of the box.
---@param left_win integer
---@param right_win integer
---@return diffview.RibbonPalette
local function resolve_palette(left_win, right_win)
  return {
    delete = merge_colors(
      global_hl_color("DiffviewRibbonDelete"),
      window_hl_color(left_win, "DiffAdd")
    ),
    add = merge_colors(global_hl_color("DiffviewRibbonAdd"), window_hl_color(right_win, "DiffAdd")),
    change = merge_colors(
      global_hl_color("DiffviewRibbonChange"),
      window_hl_color(right_win, "DiffChange")
    ),
  }
end

---GUI underline-style keys read from `DiffviewRibbonGap`. Any other attribute
---(including `bg`, `fg`, `sp`, `bold`, etc.) is ignored so themes cannot
---accidentally repaint the gap through the style group.
local GAP_STYLE_KEYS = {
  "underline",
  "underdouble",
  "underdashed",
  "underdotted",
  "undercurl",
}

---Resolve underline style attributes for 0-line gap markers. Reads
---`DiffviewRibbonGap` globally for the underline-style keys (`underline`,
---`underdouble`, `underdashed`, `underdotted`, `undercurl`) on both the
---GUI channel and the `cterm` map. Non-underline attributes are stripped
---so themes cannot repaint the gap through the style group, including
---the cterm mirror `nvim_set_hl` adds when `cterm` is omitted. GUI and
---`cterm` fall back independently to `underdouble` + `underline` when
---neither channel contains any underline-style key.
---@return { gui: table, cterm: table }
local function resolve_gap_style()
  local hl = api.nvim_get_hl(0, { name = "DiffviewRibbonGap", link = false })
  local gui, cterm
  if hl then
    local user_gui = {}
    local has_gui_style = false
    for _, key in ipairs(GAP_STYLE_KEYS) do
      if hl[key] then
        user_gui[key] = true
        has_gui_style = true
      end
    end
    if has_gui_style then
      gui = user_gui
    end
    if type(hl.cterm) == "table" then
      local user_cterm = {}
      local has_cterm_style = false
      for _, key in ipairs(GAP_STYLE_KEYS) do
        if hl.cterm[key] then
          user_cterm[key] = true
          has_cterm_style = true
        end
      end
      if has_cterm_style then
        cterm = user_cterm
      end
    end
  end
  return {
    gui = gui or { underdouble = true },
    cterm = cterm or { underline = true },
  }
end

---Encode a resolved gap style as a stable string, so cache keys invalidate
---when any of its attributes change. Both channels are included even though
---no two keys collide, to keep `g*`/`c*` origins visible in debug dumps.
---@param style { gui: table, cterm: table }
---@return string
local function gap_style_token(style)
  local parts = {}
  for _, key in ipairs(GAP_STYLE_KEYS) do
    if style.gui[key] then
      parts[#parts + 1] = "g" .. key
    end
  end
  for _, key in ipairs(GAP_STYLE_KEYS) do
    if style.cterm[key] then
      parts[#parts + 1] = "c" .. key
    end
  end
  return table.concat(parts, "_")
end

---Convenience for callers that only need the token for the currently
---resolved style (e.g., the gutter-render cache key in `connector_ribbons.lua`).
---@return string
local function current_gap_style_token()
  return gap_style_token(resolve_gap_style())
end

---@param c? diffview.RibbonColor
---@return string
local function color_token(c)
  if not c then
    return "N"
  end
  local g = c.gui and string.format("%06x", c.gui) or "N"
  local t = c.cterm and tostring(c.cterm) or "N"
  return g .. "_" .. t
end

---Get or define a highlight group for foreground `fg` and optional background `bg`.
---@param fg? diffview.RibbonColor
---@param bg? diffview.RibbonColor
---@return string
local function get_hl_group(fg, bg)
  local key = color_token(fg) .. "__" .. color_token(bg)
  local cached = hl_cache[key]
  if cached then
    return cached
  end
  local name = "DiffviewRibbon_" .. key
  local spec = {}
  if fg then
    spec.fg = fg.gui
    spec.ctermfg = fg.cterm
  end
  if bg then
    spec.bg = bg.gui
    spec.ctermbg = bg.cterm
  end
  api.nvim_set_hl(0, name, spec)
  hl_cache[key] = name
  return name
end

---Get or define a highlight group for `number_hl_group` combining optional
---background gutter tinting (`bg`) and an optional 0-line gap underline (`gap`).
---@param bg? diffview.RibbonColor
---@param gap? diffview.RibbonColor
---@return string?
local function get_gutter_hl_group(bg, gap)
  if not bg and not gap then
    return nil
  end
  local bg_tok = color_token(bg)
  local gap_tok = color_token(gap)
  local style, style_tok
  local key = "gutter__" .. bg_tok .. "__gap__" .. gap_tok
  if gap then
    style = resolve_gap_style()
    style_tok = gap_style_token(style)
    key = key .. "__s__" .. style_tok
  end
  local cached = hl_cache[key]
  if cached then
    return cached
  end
  -- The generated Neovim highlight group name must also carry `style_tok`
  -- so that reverting to a previously used style (A -> B -> A) does not hit
  -- a cached group whose spec was overwritten by style B.
  local name = "DiffviewRibbonGutter_"
    .. bg_tok
    .. (gap and ("_G_" .. gap_tok .. "_S_" .. style_tok) or "")
  local spec = {}
  if bg then
    if bg.gui ~= nil then
      spec.bg = bg.gui
    end
    if bg.cterm ~= nil then
      spec.ctermbg = bg.cterm
    end
  end
  if gap then
    for style_key, val in pairs(style.gui) do
      spec[style_key] = val
    end
    spec.cterm = style.cterm
    if gap.gui ~= nil then
      spec.sp = gap.gui
    end
  end
  api.nvim_set_hl(0, name, spec)
  hl_cache[key] = name
  return name
end

---Get or define an underline-only highlight group for `line_hl_group` marking
---0-line insertion/deletion anchor boundaries with a thin coloured line.
---@param gap? diffview.RibbonColor
---@return string?
local function get_gap_line_hl_group(gap)
  if not gap then
    return nil
  end
  local token = color_token(gap)
  local style = resolve_gap_style()
  local style_tok = gap_style_token(style)
  local key = "gapline__" .. token .. "__s__" .. style_tok
  local cached = hl_cache[key]
  if cached then
    return cached
  end
  -- The generated Neovim highlight group name must also carry `style_tok`
  -- so that reverting to a previously used style (A -> B -> A) does not hit
  -- a cached group whose spec was overwritten by style B.
  local name = "DiffviewRibbonGap_" .. token .. "_S_" .. style_tok
  local spec = { cterm = style.cterm }
  for style_key, val in pairs(style.gui) do
    spec[style_key] = val
  end
  if gap.gui ~= nil then
    spec.sp = gap.gui
  end
  api.nvim_set_hl(0, name, spec)
  hl_cache[key] = name
  return name
end

---Resolve the 24-bit GUI foreground (and optional distinct background, e.g.,
---for colorschemes with inverted `WinSeparator` bars) of `WinSeparator` for
---drawing continuous Kitty divider strokes.
---@return { fg?: integer, bg?: integer }?
local function resolve_separator_gui_color()
  local normal = api.nvim_get_hl(0, { name = "Normal", link = false })
  local normal_bg = normal and normal.bg or nil
  for _, group in ipairs({ "WinSeparator", "VertSplit" }) do
    local hl = api.nvim_get_hl(0, { name = group, link = false })
    if hl and (hl.fg ~= nil or hl.bg ~= nil) then
      local distinct_bg = (hl.bg ~= nil and hl.bg ~= normal_bg) and hl.bg or nil
      if hl.fg ~= nil or distinct_bg ~= nil then
        return { fg = hl.fg, bg = distinct_bg }
      end
    end
  end
  if normal and normal.fg ~= nil then
    return { fg = normal.fg }
  end
  return nil
end

---Get or define a highlight combining `WinSeparator`'s foreground with
---`WinBarNC`'s background (falling back to `WinSeparator`'s own background when
---`WinBarNC` is transparent) so the centred winbar divider blends seamlessly.
---@return string
local function get_winbar_sep_hl_group()
  local cached = hl_cache["winbar_sep"]
  if cached then
    return cached
  end
  local sep_hl = api.nvim_get_hl(0, { name = "WinSeparator", link = false })
  if
    not sep_hl
    or (sep_hl.fg == nil and sep_hl.ctermfg == nil and sep_hl.bg == nil and sep_hl.ctermbg == nil)
  then
    sep_hl = api.nvim_get_hl(0, { name = "VertSplit", link = false })
  end
  local wb_hl = api.nvim_get_hl(0, { name = "WinBarNC", link = false })
  if not wb_hl or (wb_hl.bg == nil and wb_hl.ctermbg == nil) then
    wb_hl = api.nvim_get_hl(0, { name = "WinBar", link = false })
  end
  local name = "DiffviewRibbonWinbarSep"
  local spec = {}
  if sep_hl then
    spec.fg = sep_hl.fg
    spec.ctermfg = sep_hl.ctermfg
  end
  if wb_hl and (wb_hl.bg ~= nil or wb_hl.ctermbg ~= nil) then
    spec.bg = wb_hl.bg
    spec.ctermbg = wb_hl.ctermbg
  elseif sep_hl then
    spec.bg = sep_hl.bg
    spec.ctermbg = sep_hl.ctermbg
  end
  api.nvim_set_hl(0, name, spec)
  hl_cache["winbar_sep"] = name
  return name
end

function M.clear_cache()
  hl_cache = {}
end

M.resolve_winhl_group = resolve_winhl_group
M.window_hl_color = window_hl_color
M.resolve_palette = resolve_palette
M.resolve_gap_style = resolve_gap_style
M.current_gap_style_token = current_gap_style_token
M.color_token = color_token
M.get_hl_group = get_hl_group
M.get_gutter_hl_group = get_gutter_hl_group
M.get_gap_line_hl_group = get_gap_line_hl_group
M.resolve_separator_gui_color = resolve_separator_gui_color
M.get_winbar_sep_hl_group = get_winbar_sep_hl_group

return M
