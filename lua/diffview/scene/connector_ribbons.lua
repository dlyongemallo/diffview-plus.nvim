-- Pure-character sub-cell Unicode connector ribbons for side-by-side diff
-- layouts (`diff2_horizontal*`, `diff3_horizontal`, `diff3_mixed`,
-- `diff4_mixed`). Renders smooth S-curve bands inside dedicated narrow divider
-- split windows using half-blocks (`▀`/`▄`/`█`) or Legacy Computing sextants
-- (`U+1FB00..U+1FB3B`), requiring only standard Neovim 0.10+ APIs.

local bit = require("bit")
local config = require("diffview.config")
local lazy = require("diffview.lazy")
local oop = require("diffview.oop")
local utils = require("diffview.utils")

-- `connector_ribbons_kitty.lua` pulls in LuaJIT FFI, `zlib`, and tmux probing
-- state that is only needed when `style` resolves to `"kitty"` (or `"auto"` on
-- Neovim 0.12+). `lazy.require` defers that load until the first `kitty.*`
-- access inside `resolve_renderer`, so Unicode-only sessions never pay for it.
local kitty = lazy.require("diffview.scene.connector_ribbons_kitty") ---@module "diffview.scene.connector_ribbons_kitty"

local api = vim.api
local uv = vim.uv or vim.loop

-- `vim.text.diff` was added in Nvim 0.12; fall back to `vim.diff` on 0.10 to 0.11.
---@diagnostic disable-next-line: deprecated
local vim_diff = (vim.text and vim.text.diff) or vim.diff

local M = {}

local NS = api.nvim_create_namespace("diffview_connector_ribbons")
local FOLD_NS = api.nvim_create_namespace("diffview_connector_ribbons_fold_watch")
local DEBOUNCE_MS = 16
local INSERT_DEBOUNCE_MS = 100

-- Confine per-instance gutter `number_hl_group` extmarks to this layout's diff
-- windows so they do not leak into other windows displaying the same buffer.
local has_stable_win_ns = api.nvim_win_add_ns ~= nil and api.nvim_win_remove_ns ~= nil
local win_add_ns = has_stable_win_ns and api.nvim_win_add_ns or nil ---@type (fun(win: integer, ns: integer): boolean?)?
local win_remove_ns = has_stable_win_ns and api.nvim_win_remove_ns or nil ---@type (fun(win: integer, ns: integer): boolean?)?
---@diagnostic disable-next-line: undefined-field -- experimental 0.11 API.
local ns_set = api.nvim__ns_set ---@type fun(ns: integer, opts: table): table?
local WIN_SCOPE_SUPPORTED = has_stable_win_ns or ns_set ~= nil

local next_instance_id = 0
local next_buf_id = 0
local syncing_winbar = false
---@type table<string, string>
local hl_cache = {}
---@type table<integer, ConnectorRibbons>
local watched_diff_wins = {}
---@type table<ConnectorRibbons, boolean>
local active_instances = {}
local fold_provider_installed = false

---Unregister the shared fold decoration provider once no ribbon instances
---remain active, leaving zero global redraw hooks behind.
local function uninstall_fold_provider_if_empty()
  if fold_provider_installed and next(watched_diff_wins) == nil then
    api.nvim_set_decoration_provider(FOLD_NS, {})
    fold_provider_installed = false
  end
end

---Install a shared `on_win` decoration provider once while any ribbon instance
---is live. Detects fold opens/closes that alter visible line layout without
---firing `WinScrolled` or `WinResized`.
local function ensure_fold_provider()
  if fold_provider_installed then
    return
  end
  fold_provider_installed = true
  api.nvim_set_decoration_provider(FOLD_NS, {
    on_win = function(_, win, _, top, bot)
      local inst = watched_diff_wins[win]
      if not inst or inst._destroying then
        return false
      end
      local h = 0
      if bot >= top then
        local ok, res = pcall(api.nvim_win_text_height, win, { start_row = top, end_row = bot })
        if ok and res then
          h = res.all
        end
      end
      local fp = top .. ":" .. bot .. ":" .. h
      local prev = inst._win_geom_fp[win]
      inst._win_geom_fp[win] = fp
      if prev ~= nil and prev ~= fp and not inst._pending_fold_render then
        inst._pending_fold_render = true
        vim.schedule(function()
          inst._pending_fold_render = false
          if not inst._destroying then
            inst:render()
          end
        end)
      end
      return false
    end,
  })
end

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

-- Unicode 13.0 Symbols for Legacy Computing smooth mosaic wedges
-- (`U+1FB3C..U+1FB67`) plus Geometric Shapes triangles (`◢ ◣ ◤ ◥`).
-- Coordinates use vertical thirds `0..3` (`0` = top, `1` = 1/3, `2` = 2/3,
-- `3` = bottom) on the left (`yL`) and right (`yR`) cell edges.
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

-- Steep diagonals crossing the horizontal midpoint (`x = 0.5`) of the top or
-- bottom cell edge.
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

---@return boolean
local function diffopt_has_filler()
  return vim.tbl_contains(vim.split(vim.o.diffopt, ",", { trimempty = true }), "filler")
end

---@return string?
local function diffopt_linematch_entry()
  for _, item in ipairs(vim.split(vim.o.diffopt, ",", { trimempty = true })) do
    if item:sub(1, 10) == "linematch:" then
      return item
    end
  end
  return nil
end

---Parse global `'diffopt'` into options accepted by `vim.diff`, plus a boolean
---indicating whether `icase` is active (handled outside `vim.diff`).
---@param diffopt_str? string
---@return table opts
---@return boolean icase
local function parse_diffopt(diffopt_str)
  local opts = { result_type = "indices", indent_heuristic = false }
  local icase = false
  local raw = diffopt_str ~= nil and diffopt_str or vim.o.diffopt
  for _, item in ipairs(vim.split(raw, ",", { trimempty = true })) do
    local key, val = item:match("^([%w_-]+):(.+)$")
    if key == "algorithm" then
      opts.algorithm = val
    elseif key == "linematch" then
      opts.linematch = tonumber(val)
    elseif item == "indent-heuristic" then
      opts.indent_heuristic = true
    elseif item == "iwhite" then
      opts.ignore_whitespace_change = true
    elseif item == "iwhiteall" then
      opts.ignore_whitespace = true
    elseif item == "iwhiteeol" then
      opts.ignore_whitespace_change_at_eol = true
    elseif item == "iblank" then
      opts.ignore_blank_lines = true
    elseif item == "icase" then
      icase = true
    end
  end
  return opts, icase
end

---Lowercase a list of lines using Neovim-compatible case folding for `icase`.
---@param lines string[]
---@return string[]
local function normalize_case(lines)
  local out = {}
  for i, line in ipairs(lines) do
    if line:find("[\128-\255]") then
      out[i] = vim.fn.tolower(line)
    else
      out[i] = line:lower()
    end
  end
  return out
end

---Normalise horizontal whitespace in `line` according to active `'diffopt'`
---whitespace-ignore flags (`iwhiteall`, `iwhite`, `iwhiteeol`), matching `xdiff`.
---@param line string
---@param opts? table
---@return string
local function normalize_line_ws(line, opts)
  if not opts then
    return line
  end
  if opts.ignore_whitespace then
    return (line:gsub("[ \t\r]+", ""))
  elseif opts.ignore_whitespace_change then
    -- `iwhite` collapses runs of spaces/tabs to a single space and strips
    -- trailing whitespace, matching Neovim's `diff_cmp`.
    return (line:gsub("[ \t\r]+$", ""):gsub("[ \t\r]+", " "))
  elseif opts.ignore_whitespace_change_at_eol then
    return (line:gsub("[ \t\r]+$", ""))
  end
  return line
end

---@param opts? table
---@return boolean
local function has_ws_ignore(opts)
  return opts ~= nil
    and (
      opts.ignore_whitespace == true
      or opts.ignore_whitespace_change == true
      or opts.ignore_whitespace_change_at_eol == true
    )
end

---@param lines string[][]
---@param first integer
---@param first_range { start: integer, count: integer }
---@param second integer
---@param second_range { start: integer, count: integer }
---@param opts? table
---@return boolean
local function same_lines(lines, first, first_range, second, second_range, opts)
  if first_range.count ~= second_range.count then
    return false
  end
  local ws = has_ws_ignore(opts)
  for offset = 0, first_range.count - 1 do
    local l1 = lines[first][first_range.start + offset]
    local l2 = lines[second][second_range.start + offset]
    if ws then
      l1 = normalize_line_ws(l1 or "", opts)
      l2 = normalize_line_ws(l2 or "", opts)
    end
    if l1 ~= l2 then
      return false
    end
  end
  return true
end

---Count leading lines in `block[index]` that Neovim highlights as `DiffChange`
---rather than `DiffAdd`.
---@param block table<integer, { start: integer, count: integer }>
---@param index integer
---@param lines string[][]
---@param opts? table
---@return integer
local function changed_count(block, index, lines, opts)
  local longest = 0
  local same = true
  for other, other_range in pairs(block) do
    if other ~= index and other_range.count > 0 then
      if other_range.count > longest then
        longest = other_range.count
      end
      same = same and same_lines(lines, index, block[index], other, other_range, opts)
    end
  end
  return same and 0 or math.min(block[index].count, longest)
end

---Split one merged diff block between buffer indices `left` and `right` into
---hunks matching Neovim's `DiffChange` / `DiffAdd` line highlights.
---@param block table<integer, { start: integer, count: integer }>
---@param left integer
---@param right integer
---@param lines string[][]
---@param opts? table
---@return diffview.RibbonHunk[]
local function hunks_between(block, left, right, lines, opts)
  local lr, rr = block[left], block[right]
  if lr.count == 0 and rr.count == 0 then
    return {}
  end

  local lc = changed_count(block, left, lines, opts)
  local rc = changed_count(block, right, lines, opts)

  -- Both sides hold identical lines that differ only from a third buffer.
  if lc == 0 and rc == 0 and lr.count > 0 and rr.count > 0 then
    return {
      {
        kind = "add",
        left_start = lr.start,
        left_count = lr.count,
        right_start = rr.start,
        right_count = rr.count,
      },
    }
  end

  local out = {}
  if lc > 0 or rc > 0 then
    out[#out + 1] = {
      kind = "change",
      left_start = lc > 0 and lr.start or lr.start - 1,
      left_count = lc,
      right_start = rc > 0 and rr.start or rr.start - 1,
      right_count = rc,
    }
  end

  local la = lr.count - lc
  local ra = rr.count - rc
  if la > 0 then
    out[#out + 1] = {
      kind = "delete",
      left_start = lr.start + lc,
      left_count = la,
      right_start = rr.start + rc - 1,
      right_count = 0,
    }
  end
  if ra > 0 then
    out[#out + 1] = {
      kind = "add",
      left_start = lr.start + lc - 1,
      left_count = 0,
      right_start = rr.start + rc,
      right_count = ra,
    }
  end

  return out
end

---Convert one raw `vim.diff(..., { result_type = "indices" })` entry into ribbon
---hunks while preserving `linematch` sub-hunk alignment boundaries.
---@param sa integer
---@param ca integer
---@param sb integer
---@param cb integer
---@param out diffview.RibbonHunk[]
local function append_two_way_entry(sa, ca, sb, cb, out)
  if ca == 0 and cb > 0 then
    out[#out + 1] = {
      kind = "add",
      left_start = sa,
      left_count = 0,
      right_start = sb,
      right_count = cb,
    }
  elseif ca > 0 and cb == 0 then
    out[#out + 1] = {
      kind = "delete",
      left_start = sa,
      left_count = ca,
      right_start = sb,
      right_count = 0,
    }
  elseif ca > 0 and cb > 0 then
    local common = math.min(ca, cb)
    out[#out + 1] = {
      kind = "change",
      left_start = sa,
      left_count = common,
      right_start = sb,
      right_count = common,
    }
    if ca > common then
      out[#out + 1] = {
        kind = "delete",
        left_start = sa + common,
        left_count = ca - common,
        right_start = sb + common - 1,
        right_count = 0,
      }
    end
    if cb > common then
      out[#out + 1] = {
        kind = "add",
        left_start = sa + common - 1,
        left_count = 0,
        right_start = sb + common,
        right_count = cb - common,
      }
    end
  end
end

---Precompute byte frequency histograms for `lines[range.start .. range.start+range.count-1]`.
---@param lines string[]
---@param range { start: integer, count: integer }
---@return table<integer, integer>[]
local function line_byte_hists(lines, range)
  local hists = {}
  for k = 1, range.count do
    local s = lines[range.start + k - 1] or ""
    local h = {}
    for i = 1, #s do
      local b = s:byte(i)
      h[b] = (h[b] or 0) + 1
    end
    hists[k] = h
  end
  return hists
end

---Count shared bytes between two line histograms (matching Neovim's
---`linematch.c` character-overlap heuristic).
---@param h1 table<integer, integer>
---@param h2 table<integer, integer>
---@return integer
local function matched_char_count(h1, h2)
  local total = 0
  for b, c1 in pairs(h1) do
    local c2 = h2[b]
    if c2 then
      total = total + (c1 < c2 and c1 or c2)
    end
  end
  return total
end

-- Cap DP table size to keep worst-case LuaJIT latency well under one 16 ms
-- frame while covering all 3-way blocks up to `linematch:70` (`24^3 = 13,824`)
-- and 4-way blocks up to 10 lines per pane (`11^4 = 14,641`).
local LINEMATCH_MAX_STATES = 15000

---Refine a 3- or 4-buffer diff block with dynamic-programming line alignment
---when `linematch` is enabled and the block has more than two distinct sides.
---@param cmp_lines string[][]
---@param block { start: integer, count: integer }[]
---@param nbuf integer
---@param opts table
---@return { start: integer, count: integer }[][]?
local function linematch_multi_block(cmp_lines, block, nbuf, opts)
  local total_lines = 0
  local active = 0
  local total_states = 1
  local counts = {}
  local strides = {}
  for j = 1, nbuf do
    local c = block[j].count
    counts[j] = c
    total_lines = total_lines + c
    if c > 0 then
      active = active + 1
    end
  end
  if active < 2 or total_lines > opts.linematch then
    return nil
  end
  for j = nbuf, 1, -1 do
    strides[j] = total_states
    total_states = total_states * (counts[j] + 1)
    if total_states > LINEMATCH_MAX_STATES then
      return nil
    end
  end

  local hists = {}
  for j = 1, nbuf do
    hists[j] = line_byte_hists(cmp_lines[j], block[j])
  end

  -- Precompute length-normalised pairwise similarity scores across all pairs of
  -- buffers (matching Neovim's `linematch.c` ratio scoring).
  local pair_scores = {}
  for a = 1, nbuf - 1 do
    pair_scores[a] = {}
    for b = a + 1, nbuf do
      local tbl = {}
      local ca, cb = counts[a], counts[b]
      local sa_off, sb_off = block[a].start - 1, block[b].start - 1
      for ia = 1, ca do
        local row = {}
        local la = cmp_lines[a][sa_off + ia]
        local lena = #la
        local ha = hists[a][ia]
        for ib = 1, cb do
          local lb = cmp_lines[b][sb_off + ib]
          local lenb = #lb
          local mc = matched_char_count(ha, hists[b][ib])
          local denom = lena + lenb
          local ratio = denom > 0 and (2 * mc / denom) or 1
          local exact = la == lb and 1 or 0
          row[ib] = 10 + math.floor(ratio * 1000 + 0.5) + exact * 500
        end
        tbl[ia] = row
      end
      pair_scores[a][b] = tbl
    end
  end

  -- Precompute non-empty advance masks whose active buffers all have lines.
  -- Buffer 1 occupies the MSB (`bit nbuf - 1`) and masks run ascending
  -- `1 .. max_mask` so strict `>` in backward DP breaks ties with smaller
  -- MSB-first masks on earlier rows (matching Neovim's `linematch.c`).
  local masks = {}
  local max_mask = bit.lshift(1, nbuf) - 1
  for m = 1, max_mask do
    local bits = {}
    local delta = 0
    local valid = true
    for j = 1, nbuf do
      if bit.band(m, bit.lshift(1, nbuf - j)) ~= 0 then
        if counts[j] == 0 then
          valid = false
          break
        end
        bits[#bits + 1] = j
        delta = delta + strides[j]
      end
    end
    if valid then
      local nbits = #bits
      local npairs = nbits * (nbits - 1) / 2
      masks[#masks + 1] = {
        mask = m,
        bits = bits,
        nbits = nbits,
        npairs = npairs,
        delta = delta,
      }
    end
  end

  -- Backward DP from `(counts[1], ..., counts[nbuf])` down to `(0, ..., 0)` so
  -- earliest rows resolve ties cleanly and reconstruction walks forward.
  local dp_score = {}
  local dp_next = {}
  local dp_mask = {}
  dp_score[total_states] = 0

  local pos = {}
  for j = 1, nbuf do
    pos[j] = counts[j]
  end

  for idx = total_states, 1, -1 do
    if idx < total_states then
      local best_score = -1
      local best_next = nil
      local best_mask = nil
      for _, entry in ipairs(masks) do
        local bits = entry.bits
        local nbits = entry.nbits
        local ok = true
        for k = 1, nbits do
          local j = bits[k]
          if pos[j] >= counts[j] then
            ok = false
            break
          end
        end
        if ok then
          local next_idx = idx + entry.delta
          local tail = dp_score[next_idx]
          if tail and tail >= 0 then
            local step = 0
            if nbits >= 2 then
              -- Scale mean pairwise similarity by `(nbits - 1)` merged rows so
              -- adding an unrelated buffer dilutes a strong 2-way match instead
              -- of inflating it, while strong 3-/4-way matches stay aligned.
              local sum = 0
              for i1 = 1, nbits - 1 do
                local a = bits[i1]
                local pa = pos[a] + 1
                for i2 = i1 + 1, nbits do
                  local b = bits[i2]
                  sum = sum + pair_scores[a][b][pa][pos[b] + 1]
                end
              end
              step = (nbits - 1) * (sum / entry.npairs)
            end
            if dp_mask[next_idx] == entry.mask then
              step = step + 1
            end
            local cand = step + tail
            if cand > best_score then
              best_score = cand
              best_next = next_idx
              best_mask = entry.mask
            end
          end
        end
      end
      dp_score[idx] = best_score
      dp_next[idx] = best_next
      dp_mask[idx] = best_mask
    end

    -- Decrement `pos` in reverse lexicographic order to match `idx - 1`.
    for j = nbuf, 1, -1 do
      if pos[j] > 0 then
        pos[j] = pos[j] - 1
        break
      else
        pos[j] = counts[j]
      end
    end
  end

  if not dp_score[1] or dp_score[1] < 0 then
    return nil
  end

  local sub_blocks = {}
  local off = {}
  for j = 1, nbuf do
    off[j] = 0
  end
  local open_block = nil
  local open_mask = nil

  local cur = 1
  local ws = has_ws_ignore(opts)
  while cur < total_states do
    local m = dp_mask[cur]
    cur = dp_next[cur]
    local all_same = false
    if m == max_mask then
      all_same = true
      local first_line = cmp_lines[1][block[1].start + off[1]] or ""
      if ws then
        first_line = normalize_line_ws(first_line, opts)
      end
      for j = 2, nbuf do
        local lj = cmp_lines[j][block[j].start + off[j]] or ""
        if ws then
          lj = normalize_line_ws(lj, opts)
        end
        if lj ~= first_line then
          all_same = false
          break
        end
      end
    end

    if all_same then
      open_block = nil
      open_mask = nil
      for j = 1, nbuf do
        off[j] = off[j] + 1
      end
    elseif open_block and open_mask == m then
      for j = 1, nbuf do
        if bit.band(m, bit.lshift(1, nbuf - j)) ~= 0 then
          open_block[j].count = open_block[j].count + 1
          off[j] = off[j] + 1
        end
      end
    else
      local sb = {}
      for j = 1, nbuf do
        local adv = bit.band(m, bit.lshift(1, nbuf - j)) ~= 0
        sb[j] = {
          start = block[j].start + off[j],
          count = adv and 1 or 0,
        }
        if adv then
          off[j] = off[j] + 1
        end
      end
      sub_blocks[#sub_blocks + 1] = sb
      open_block = sb
      open_mask = m
    end
  end

  return sub_blocks
end

---Build multi-buffer diff blocks incrementally against base buffer 1, matching
---Neovim's `src/nvim/diff.c` (`diff_read`) merge and EOF-clamping rules, with
---`linematch` sub-block refinement for both two-sided and multi-sided blocks.
---@param cmp_lines string[][]
---@param texts string[]
---@param opts table
---@return table<integer, { start: integer, count: integer }>[]
local function build_multi_blocks(cmp_lines, texts, opts)
  -- `diff.c` builds the multi-buffer block list from raw `xdiff` hunks without
  -- `linematch`, then aligns lines within blocks afterwards.
  local base_opts = vim.tbl_extend("force", opts, {})
  base_opts.linematch = nil

  local blocks = {}
  for idx = 2, #cmp_lines do
    local indices = vim_diff(texts[1], texts[idx], base_opts) --[[@as integer[][] ]]
    local off = 0
    local p = 1

    local function ensure_idx(dp)
      if dp.lnum[idx] == nil then
        dp.lnum[idx] = dp.lnum[1] + off
        dp.count[idx] = dp.count[1]
      end
    end

    for _, item in ipairs(indices) do
      local f1 = item[2] == 0 and item[1] + 1 or item[1]
      local c1 = item[2]
      local f2 = item[4] == 0 and item[3] + 1 or item[3]
      local c2 = item[4]

      while p <= #blocks and blocks[p].lnum[1] + blocks[p].count[1] < f1 do
        ensure_idx(blocks[p])
        p = p + 1
      end

      if p > #blocks or f1 + c1 < blocks[p].lnum[1] then
        local prev = p > 1 and blocks[p - 1] or nil
        local lnum, count = {}, {}
        for j = 1, idx - 1 do
          local j_off = prev and ((prev.lnum[j] + prev.count[j]) - (prev.lnum[1] + prev.count[1]))
            or 0
          lnum[j] = f1 + j_off
          count[j] = c1
        end
        lnum[idx] = f2
        count[idx] = c2
        table.insert(blocks, p, { lnum = lnum, count = count })
        p = p + 1
      else
        local dp = blocks[p]
        ensure_idx(dp)

        if f1 < dp.lnum[1] then
          local delta = dp.lnum[1] - f1
          for j = 1, idx do
            dp.lnum[j] = dp.lnum[j] - delta
            dp.count[j] = dp.count[j] + delta
          end
        end

        while p + 1 <= #blocks and f1 + c1 >= blocks[p + 1].lnum[1] do
          local nxt = blocks[p + 1]
          local gap = nxt.lnum[1] - (dp.lnum[1] + dp.count[1])
          for j = 1, idx - 1 do
            dp.count[j] = (nxt.lnum[j] + nxt.count[j]) - dp.lnum[j]
          end
          dp.count[idx] = dp.count[idx] + gap + nxt.count[1]
          table.remove(blocks, p + 1)
        end

        if f1 + c1 > dp.lnum[1] + dp.count[1] then
          local delta = (f1 + c1) - (dp.lnum[1] + dp.count[1])
          for j = 1, idx do
            dp.count[j] = dp.count[j] + delta
          end
        end

        dp.count[idx] = dp.count[idx] + (c2 - c1)
        -- The block absorbed hunk `(f2, c2)`, so its span in buffer `idx` must
        -- reach at least `f2 + c2` even if an earlier hunk in this block hit
        -- the EOF clamp before a subsequent deletion reduced `count`.
        local min_c = (f2 + c2) - dp.lnum[idx]
        if dp.count[idx] < min_c then
          dp.count[idx] = min_c
        end
        local max_c = #cmp_lines[idx] - dp.lnum[idx] + 1
        if dp.count[idx] > max_c then
          dp.count[idx] = math.max(0, max_c)
        end
        if dp.count[idx] < 0 then
          dp.count[idx] = 0
        end
      end

      off = off + (c2 - c1)
    end

    while p <= #blocks do
      ensure_idx(blocks[p])
      p = p + 1
    end
  end

  local nbuf = #cmp_lines
  local result = {}

  for _, dp in ipairs(blocks) do
    local block = {}
    for j = 1, nbuf do
      block[j] = { start = dp.lnum[j], count = dp.count[j] }
    end

    -- When `linematch` is active and a multi-buffer block has only two distinct
    -- sides (e.g., two identical panes against one modified pane), refine it
    -- with `vim.diff` so leading/trailing insertions keep `linematch` order.
    local refined = false
    if opts.linematch and opts.linematch > 0 then
      local group_a = { 1 }
      local group_b = {}
      local b_rep = nil
      local two_sided = true
      for j = 2, nbuf do
        if same_lines(cmp_lines, 1, block[1], j, block[j], opts) then
          group_a[#group_a + 1] = j
        elseif not b_rep then
          b_rep = j
          group_b[#group_b + 1] = j
        elseif same_lines(cmp_lines, b_rep, block[b_rep], j, block[j], opts) then
          group_b[#group_b + 1] = j
        else
          two_sided = false
          break
        end
      end

      if two_sided and b_rep and block[1].count > 0 and block[b_rep].count > 0 then
        local slice_a, slice_b = {}, {}
        for k = 0, block[1].count - 1 do
          slice_a[k + 1] = cmp_lines[1][block[1].start + k]
        end
        for k = 0, block[b_rep].count - 1 do
          slice_b[k + 1] = cmp_lines[b_rep][block[b_rep].start + k]
        end
        local sub =
          vim_diff(table.concat(slice_a, "\n") .. "\n", table.concat(slice_b, "\n") .. "\n", opts) --[[@as integer[][] ]]
        if #sub > 1 then
          refined = true
          for _, item in ipairs(sub) do
            local sa = item[2] == 0 and item[1] + 1 or item[1]
            local ca = item[2]
            local sb = item[4] == 0 and item[3] + 1 or item[3]
            local cb = item[4]
            local sub_block = {}
            for _, j in ipairs(group_a) do
              sub_block[j] = { start = block[j].start + sa - 1, count = ca }
            end
            for _, j in ipairs(group_b) do
              sub_block[j] = { start = block[j].start + sb - 1, count = cb }
            end
            result[#result + 1] = sub_block
          end
        end
      elseif not two_sided then
        local sub_blocks = linematch_multi_block(cmp_lines, block, nbuf, opts)
        if sub_blocks then
          refined = true
          for _, sb in ipairs(sub_blocks) do
            result[#result + 1] = sb
          end
        end
      end
    end

    if not refined then
      result[#result + 1] = block
    end
  end

  return result
end

---Compute hunks for each `{ left_idx, right_idx }` link across `line_lists`,
---preserving `linematch` sub-hunk boundaries for 2-way diffs and matching
---Neovim's incremental `diff.c` block construction for 3- and 4-way diffs.
---@param line_lists string[][]
---@param links [integer, integer][]
---@param diff_opts? table
---@param icase? boolean
---@return diffview.RibbonHunk[][]
local function compute_hunks_from_lines(line_lists, links, diff_opts, icase)
  local opts = diff_opts
  local ignore_case = icase
  if not opts then
    opts, ignore_case = parse_diffopt()
  end

  local cmp_lines = line_lists
  if ignore_case then
    cmp_lines = {}
    for i, lines in ipairs(line_lists) do
      cmp_lines[i] = normalize_case(lines)
    end
  end

  local texts = {}
  for i, lines in ipairs(cmp_lines) do
    texts[i] = table.concat(lines, "\n") .. "\n"
  end

  -- Fast path for 2-way diffs: preserve `vim.diff` sub-hunks directly so
  -- adjacent `linematch` ranges never collapse into one block.
  if #texts == 2 then
    local indices = vim_diff(texts[1], texts[2], opts) --[[@as integer[][] ]]
    local result = {}
    for link_idx, link in ipairs(links) do
      local hlist = {}
      local reversed = link[1] == 2 and link[2] == 1
      for _, item in ipairs(indices) do
        if reversed then
          append_two_way_entry(item[3], item[4], item[1], item[2], hlist)
        else
          append_two_way_entry(item[1], item[2], item[3], item[4], hlist)
        end
      end
      result[link_idx] = hlist
    end
    return result
  end

  local blocks = build_multi_blocks(cmp_lines, texts, opts)

  local result = {}
  for link_idx, link in ipairs(links) do
    local hlist = {}
    for _, block in ipairs(blocks) do
      local items = hunks_between(block, link[1], link[2], cmp_lines, opts)
      for _, h in ipairs(items) do
        hlist[#hlist + 1] = h
      end
    end
    result[link_idx] = hlist
  end

  return result
end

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

---Extract a colour specification from `group` as displayed in `win`.
---@param win integer
---@param group string
---@return diffview.RibbonColor?
local function window_hl_color(win, group)
  local target = resolve_winhl_group(win, group)
  local hl = api.nvim_get_hl(0, { name = target, link = false })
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

---Resolve add/delete/change ribbon colours for one pair of windows.
---@param left_win integer
---@param right_win integer
---@return diffview.RibbonPalette
local function resolve_palette(left_win, right_win)
  -- Lines unique to either side use `DiffAdd` in that window; `enhanced_diff_hl`
  -- remaps `DiffAdd` to `DiffviewDiffAddAsDelete` on the left of 2-way diffs.
  return {
    delete = window_hl_color(left_win, "DiffAdd"),
    add = window_hl_color(right_win, "DiffAdd"),
    change = window_hl_color(right_win, "DiffChange"),
  }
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
  local key = "gutter__" .. bg_tok .. "__gap__" .. gap_tok
  local cached = hl_cache[key]
  if cached then
    return cached
  end
  local name = "DiffviewRibbonGutter_" .. bg_tok .. (gap and ("_G_" .. gap_tok) or "")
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
    spec.underdouble = true
    spec.cterm = { underline = true }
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
  local key = "gapline__" .. token
  local cached = hl_cache[key]
  if cached then
    return cached
  end
  local name = "DiffviewRibbonGap_" .. token
  local spec = {
    underdouble = true,
    cterm = { underline = true },
  }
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
  if not sep_hl or (sep_hl.fg == nil and sep_hl.ctermfg == nil and sep_hl.bg == nil and sep_hl.ctermbg == nil) then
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

---Measure viewport metadata for `win`.
---@param win integer
---@return diffview.RibbonViewport?
local function measure_viewport(win)
  local info = vim.fn.getwininfo(win)[1]
  if not info then
    return nil
  end
  local buf = api.nvim_win_get_buf(win)
  local line_count = api.nvim_buf_line_count(buf)
  local skip_rows = 0
  local topfill = 0
  local ok_view, wv = pcall(api.nvim_win_call, win, vim.fn.winsaveview)
  if ok_view and wv then
    if wv.skipcol and wv.skipcol > 0 then
      local text_width = math.max(1, info.width - (info.textoff or 0))
      skip_rows = math.floor(wv.skipcol / text_width)
    end
    topfill = wv.topfill or 0
  end
  local topline_fill = 0
  if line_count > 0 and info.topline >= 1 and info.topline <= line_count then
    local th = api.nvim_win_text_height(win, {
      start_row = info.topline - 1,
      end_row = info.topline - 1,
    })
    topline_fill = th.fill or 0
  end
  return {
    win = win,
    topline = info.topline,
    botline = info.botline,
    text_row = info.winrow - 1 + (info.winbar or 0),
    height = info.height,
    skip_rows = skip_rows,
    topfill_delta = topfill - topline_fill,
    line_count = line_count,
  }
end

---Visual height in screen rows of 1-based lines `first..last` in `vp.win`.
---@param vp diffview.RibbonViewport
---@param first integer
---@param last integer
---@return integer
local function visual_height(vp, first, last)
  if vp.line_count == 0 or last < first then
    return 0
  end
  local a = math.max(1, math.min(first, vp.line_count))
  local b = math.max(1, math.min(last, vp.line_count))
  if b < a then
    return 0
  end
  return api.nvim_win_text_height(vp.win, { start_row = a - 1, end_row = b - 1 }).all
end

---Number of virtual/filler rows drawn immediately above 1-based `line` in `vp.win`.
---@param vp diffview.RibbonViewport
---@param line integer
---@return integer
local function line_fill(vp, line)
  if vp.line_count == 0 or line < 1 or line > vp.line_count then
    return 0
  end
  return api.nvim_win_text_height(vp.win, { start_row = line - 1, end_row = line - 1 }).fill or 0
end

---Screen-row offset from the top of `vp` to the boundary before 1-based `line`.
---When `skip_above_fill` is true, advances past any virtual/filler lines drawn
---above `line` so the boundary aligns with `line`'s first text row.
---@param vp diffview.RibbonViewport
---@param line integer
---@param skip_above_fill? boolean
---@return integer
local function boundary_row(vp, line, skip_above_fill)
  local base
  if line >= vp.topline then
    base = visual_height(vp, vp.topline, line - 1)
  else
    base = -visual_height(vp, line, vp.topline - 1)
  end
  local fill_off = skip_above_fill and line_fill(vp, line) or 0
  return base + fill_off + (vp.topfill_delta or 0) - vp.skip_rows
end

---@param start integer
---@param count integer
---@return integer, integer
local function side_bounds(start, count)
  if count == 0 then
    return start + 1, start + 1
  end
  return start, start + count
end

---Project visible hunks into divider-relative fractional row coordinates.
---@param hunks diffview.RibbonHunk[]
---@param left diffview.RibbonViewport
---@param right diffview.RibbonViewport
---@param div_text_row integer
---@param div_height integer
---@return diffview.RibbonSpan[]
local function compute_ribbons(hunks, left, right, div_text_row, div_height)
  local left_offset = left.text_row - div_text_row
  local right_offset = right.text_row - div_text_row
  local out = {}

  for _, h in ipairs(hunks) do
    local lf, ll = side_bounds(h.left_start, h.left_count)
    local rf, rl = side_bounds(h.right_start, h.right_count)
    local above = ll < left.topline and rl < right.topline
    local below = lf > left.botline + 1 and rf > right.botline + 1
    if not (above or below) then
      local lt = boundary_row(left, lf, ll > lf) + left_offset
      local lb = boundary_row(left, ll, false) + left_offset
      local rt = boundary_row(right, rf, rl > rf) + right_offset
      local rb = boundary_row(right, rl, false) + right_offset
      if not ((lb <= 0 and rb <= 0) or (lt >= div_height and rt >= div_height)) then
        out[#out + 1] = {
          kind = h.kind,
          left_top = lt,
          left_bottom = lb,
          right_top = rt,
          right_bottom = rb,
        }
      end
    end
  end

  return out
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

local HAS_WIN_MOUSE_OPT = vim.fn.has("nvim-0.11") == 1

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

---Configure a scratch buffer used for either a backing divider split or its
---bridging overlay float.
---@param buf integer
---@param prefix string
local function setup_scratch_buf(buf, prefix)
  next_buf_id = next_buf_id + 1
  pcall(api.nvim_buf_set_name, buf, "diffview://connector/" .. prefix .. next_buf_id)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].buflisted = false
  vim.bo[buf].filetype = "DiffviewConnector"
  vim.bo[buf].modifiable = false
end

---Configure scratch buffer and narrow non-diff window options for a backing
---divider split window.
---@param win integer
---@param buf integer
---@param split_width integer
local function setup_divider_win(win, buf, split_width)
  setup_scratch_buf(buf, "")

  local wo = vim.wo[win]
  wo.diff = false
  wo.scrollbind = false
  wo.cursorbind = false
  wo.wrap = false
  wo.number = false
  wo.relativenumber = false
  wo.signcolumn = "no"
  wo.foldcolumn = "0"
  wo.foldenable = false
  wo.statuscolumn = ""
  wo.list = false
  wo.cursorline = false
  wo.cursorcolumn = false
  wo.colorcolumn = ""
  wo.spell = false
  wo.winfixwidth = true
  wo.statusline = " "
  wo.fillchars = "eob: ,vert: "
  pcall(function()
    wo.winfixbuf = true
  end)

  api.nvim_win_set_width(win, split_width)
end

---Open or reposition the non-focusable overlay float bridging the divider and
---its surrounding window separators.
---@param slot diffview.RibbonSlot
---@param row integer
---@param col integer
---@param width integer
---@param height integer
---@return boolean
local function ensure_float(slot, row, col, width, height)
  if width < 1 or height < 1 then
    return false
  end

  if not (slot.buf and api.nvim_buf_is_valid(slot.buf)) then
    slot.buf = api.nvim_create_buf(false, true)
    setup_scratch_buf(slot.buf, "overlay/")
  end

  local cfg_key = row .. ":" .. col .. ":" .. width .. ":" .. height
  local geom = {
    relative = "editor",
    row = row,
    col = col,
    width = width,
    height = height,
  }

  if slot.float_win and api.nvim_win_is_valid(slot.float_win) then
    if slot.float_cfg_key ~= cfg_key then
      api.nvim_win_set_config(slot.float_win, geom)
      slot.float_cfg_key = cfg_key
    end
    return true
  end

  local opts = vim.tbl_extend("force", geom, {
    style = "minimal",
    border = "none",
    focusable = false,
    zindex = 45,
    noautocmd = true,
  })
  if HAS_WIN_MOUSE_OPT then
    opts.mouse = false
  end

  local ok, win = pcall(api.nvim_open_win, slot.buf, false, opts)
  if not (ok and win and api.nvim_win_is_valid(win)) then
    return false
  end

  -- Explicitly clear window-local options that `nvim_open_win` can inherit
  -- from a focused diff pane (even with `style = "minimal"`), so the overlay
  -- scratch buffer never joins the tab's native diff or binds scrolling.
  for k, v in pairs({
    diff = false,
    scrollbind = false,
    cursorbind = false,
    foldenable = false,
    foldcolumn = "0",
    signcolumn = "no",
    statuscolumn = "",
    number = false,
    relativenumber = false,
    list = false,
    cursorline = false,
    cursorcolumn = false,
    colorcolumn = "",
    spell = false,
    wrap = false,
    fillchars = "eob: ",
    winhl = "Normal:Normal,NormalFloat:Normal",
  }) do
    api.nvim_set_option_value(k, v, { scope = "local", win = win })
  end
  slot.float_win = win
  slot.float_cfg_key = cfg_key
  return true
end

---Close `slot`'s overlay float and clear its cached float state.
---@param slot diffview.RibbonSlot
local function close_slot_float(slot)
  if slot.float_win and api.nvim_win_is_valid(slot.float_win) then
    pcall(api.nvim_win_close, slot.float_win, true)
  end
  slot.float_win = nil
  slot.float_cfg_key = nil
  slot.render_key = nil
  slot.backend_state = nil
end

---Compute the exact editor-relative rectangle for `slot`'s overlay float.
---For backed dividers (`width >= 3`), spans `[left_sep .. right_sep]` with zero
---overlap into either diff pane. For `width <= 2`, spans from the single
---separator between `left` and `right`. Returns `has_winbar = true` when the
---backed divider has a 1-row winbar above `row` so the overlay can cap it with
---a centred separator matching the ribbon column below.
---@param slot diffview.RibbonSlot
---@return integer? row
---@return integer? col
---@return integer? width
---@return integer? height
---@return boolean? has_winbar
local function compute_slot_rect(slot)
  if not (slot.left:is_valid() and slot.right:is_valid()) then
    return nil
  end
  local left_info = vim.fn.getwininfo(slot.left.id)[1]
  local right_info = vim.fn.getwininfo(slot.right.id)[1]
  if not (left_info and right_info) then
    return nil
  end

  local left_end = (left_info.wincol - 1) + left_info.width
  local right_col = right_info.wincol - 1

  if slot.uses_split then
    if not (slot.win and api.nvim_win_is_valid(slot.win)) then
      return nil
    end
    local div_info = vim.fn.getwininfo(slot.win)[1]
    if not div_info or div_info.height < 1 then
      return nil
    end
    local div_col = div_info.wincol - 1
    local div_end = div_col + div_info.width
    -- Require the backing split to sit directly between `left` and `right`
    -- with only a 1-column separator on each side (no intervening window).
    if div_col ~= left_end + 1 or right_col ~= div_end + 1 then
      return nil
    end
    local left_row = (left_info.winrow - 1) + (left_info.winbar or 0)
    local right_row = (right_info.winrow - 1) + (right_info.winbar or 0)
    local div_row = (div_info.winrow - 1) + (div_info.winbar or 0)
    local top = math.max(div_row, left_row, right_row)
    local bot = math.min(
      div_row + div_info.height,
      left_row + left_info.height,
      right_row + right_info.height
    )
    if bot <= top then
      return nil
    end
    local has_winbar = (div_info.winbar or 0) > 0 and (div_info.winrow - 1) >= 0
    return div_row, left_end, div_info.width + 2, div_info.height, has_winbar
  end

  -- No backing split: stay strictly within the single 1-column separator so
  -- neither adjacent diff pane is ever occluded.
  if right_col ~= left_end + 1 then
    return nil
  end
  local left_row = (left_info.winrow - 1) + (left_info.winbar or 0)
  local right_row = (right_info.winrow - 1) + (right_info.winbar or 0)
  local row = math.max(left_row, right_row)
  local bot = math.min(left_row + left_info.height, right_row + right_info.height)
  local height = bot - row
  if height < 1 then
    return nil
  end
  return row, left_end, 1, height, false
end

---Write rendered `lines` and `hls` into a divider scratch buffer. When
---`winbar_opts` is provided, prepends a 1-row winbar cap with a centred
---separator (`WinSeparator` over `WinBarNC`) and shifts body extmarks down by
---one row.
---@param buf integer
---@param win integer
---@param lines string[]
---@param hls { [1]: integer, [2]: integer, [3]: integer, [4]: string }[]
---@param winbar_opts? { width: integer, sep_char: string }
local function write_divider(buf, win, lines, hls, winbar_opts)
  local out_lines = lines
  local out_hls = hls

  if winbar_opts then
    local w = winbar_opts.width
    local sep = winbar_opts.sep_char
    local sep_col = math.floor(w / 2)
    local wb_line = string.rep(" ", sep_col) .. sep .. string.rep(" ", w - sep_col - 1)

    out_lines = { wb_line }
    for i = 1, #lines do
      out_lines[i + 1] = lines[i]
    end

    out_hls = {}
    if sep_col > 0 then
      out_hls[#out_hls + 1] = { 0, 0, sep_col, "WinBarNC" }
    end
    local sep_end = sep_col + #sep
    out_hls[#out_hls + 1] = { 0, sep_col, sep_end, get_winbar_sep_hl_group() }
    if sep_end < #wb_line then
      out_hls[#out_hls + 1] = { 0, sep_end, #wb_line, "WinBarNC" }
    end
    for i = 1, #hls do
      local item = hls[i]
      out_hls[#out_hls + 1] = { item[1] + 1, item[2], item[3], item[4] }
    end
  end

  vim.bo[buf].modifiable = true
  api.nvim_buf_clear_namespace(buf, NS, 0, -1)
  api.nvim_buf_set_lines(buf, 0, -1, false, out_lines)
  for _, item in ipairs(out_hls) do
    api.nvim_buf_set_extmark(buf, NS, item[1], item[2], {
      end_col = item[3],
      hl_group = item[4],
    })
  end
  vim.bo[buf].modifiable = false

  pcall(api.nvim_win_call, win, function()
    local wv = vim.fn.winsaveview()
    if wv.topline ~= 1 or wv.lnum ~= 1 or wv.leftcol ~= 0 then
      vim.fn.winrestview({ topline = 1, lnum = 1, col = 0, leftcol = 0 })
    end
  end)
end

---Match the divider window's `'winbar'` presence to its adjacent diff windows
---so text rows align from the top.
---@param slot diffview.RibbonSlot
local function sync_winbar(slot)
  if not (slot.win and api.nvim_win_is_valid(slot.win)) then
    return
  end
  local left_wb = slot.left:is_valid() and vim.wo[slot.left.id].winbar or ""
  local right_wb = slot.right:is_valid() and vim.wo[slot.right.id].winbar or ""
  local want = (left_wb ~= "" or right_wb ~= "") and " " or ""
  if vim.wo[slot.win].winbar ~= want then
    syncing_winbar = true
    pcall(api.nvim_set_option_value, "winbar", want, { scope = "local", win = slot.win })
    syncing_winbar = false
  end
end

---Build a deterministic cache key for a unicode-rendered divider frame.
---@param render_style string
---@param ctx diffview.RibbonRenderCtx
---@return string
local function build_unicode_render_key(render_style, ctx)
  local wb_tag = ctx.has_winbar and "wb1" or "wb0"
  if ctx.is_empty then
    return "blank|" .. wb_tag .. "|" .. ctx.width .. "x" .. ctx.height .. "|" .. ctx.sep_char
  end
  local sep_tok = "N"
  if type(ctx.sep_color) == "number" then
    sep_tok = string.format("%06x", ctx.sep_color)
  elseif type(ctx.sep_color) == "table" then
    sep_tok = (ctx.sep_color.fg and string.format("%06x", ctx.sep_color.fg) or "N")
      .. "_"
      .. (ctx.sep_color.bg and string.format("%06x", ctx.sep_color.bg) or "N")
  end
  local key_parts = {
    render_style,
    wb_tag,
    ctx.width .. "x" .. ctx.height,
    ctx.sep_char,
    sep_tok,
    color_token(ctx.palette.add),
    color_token(ctx.palette.delete),
    color_token(ctx.palette.change),
  }
  for _, r in ipairs(ctx.ribbons) do
    key_parts[#key_parts + 1] = string.format(
      "%s:%.2f,%.2f,%.2f,%.2f",
      r.kind,
      r.left_top,
      r.left_bottom,
      r.right_top,
      r.right_bottom
    )
  end
  return table.concat(key_parts, "|")
end

---@type diffview.RibbonRenderer
local UNICODE_RENDERER = {
  name = "unicode",
  render_slot = function(ctx)
    local slot = ctx.slot
    if not (slot.buf and slot.float_win) then
      return
    end
    local render_style = effective_raster_style(ctx.style)
    local key = build_unicode_render_key(render_style, ctx)
    if slot.render_key == key then
      return
    end
    slot.render_key = key
    local lines, hls = rasterize(
      ctx.is_empty and {} or ctx.ribbons,
      ctx.width,
      ctx.height,
      ctx.is_empty and {} or ctx.palette,
      ctx.style,
      ctx.sep_char
    )
    local wb_opts = ctx.has_winbar and { width = ctx.width, sep_char = ctx.sep_char } or nil
    write_divider(slot.buf, slot.float_win, lines, hls, wb_opts)
  end,
  destroy_slot = function(slot)
    close_slot_float(slot)
  end,
  check_warnings = function(ribbons, style)
    ribbons:_check_ambiwidth_warning(style)
  end,
}

---@type table<string, diffview.RibbonRenderer>
local RENDERERS = {
  unicode = UNICODE_RENDERER,
}

---Invalidate and schedule a re-render across active ribbon instances once an
---asynchronous Kitty capability probe resolves, session eligibility changes, or
---a tmux `FocusGained` / `VimResized` refresh requires re-transmitting frames.
local function on_kitty_refresh()
  vim.schedule(function()
    for inst in pairs(active_instances) do
      if not inst._destroying then
        inst:invalidate()
        inst:render()
      end
    end
  end)
end

-- Deferred construction of the Kitty renderer so the kitty submodule only
-- loads when a session actually selects `"kitty"` or probes it under `"auto"`.
local kitty_initialized = false
local function ensure_kitty_initialized()
  if kitty_initialized then
    return
  end
  kitty_initialized = true
  RENDERERS.kitty = kitty.create_renderer({
    write_divider = write_divider,
    close_slot_float = close_slot_float,
    build_render_key = build_unicode_render_key,
    fallback_render_slot = UNICODE_RENDERER.render_slot,
  })
  kitty.set_refresh_callback(on_kitty_refresh)
end

---Select the renderer backend for `style`. For `"kitty"` and `"auto"`, uses
---the probed Kitty Unicode-placeholder backend once confirmed on Neovim 0.12+,
---starting the in-band (or tmux out-of-band) probe lazily on first render
---while serving Unicode immediately so there is never a blank frame.
---@param style DiffviewConnectorRibbonStyle
---@return diffview.RibbonRenderer
local function resolve_renderer(style)
  if style == "kitty" or style == "auto" then
    ensure_kitty_initialized()
    local state = kitty.get_probe_state()
    if state == "supported" and kitty.placeholder_is_single_width() then
      return RENDERERS.kitty
    elseif state == "idle" then
      if style == "kitty" or kitty.can_probe() then
        kitty.probe(on_kitty_refresh)
      end
    end
    return UNICODE_RENDERER
  end
  return RENDERERS[style] or UNICODE_RENDERER
end

---@class ConnectorRibbons : diffview.Object
---@field layout Layout
---@field slots diffview.RibbonSlot[]
---@field augroup? integer
---@field timer? uv_timer_t
---@field _renderer diffview.RibbonRenderer
---@field _hunks_key? string
---@field _hunks diffview.RibbonHunk[][]
---@field _destroying boolean
---@field _bouncing boolean
---@field _warned_filler boolean
---@field _warned_linematch boolean
---@field _warned_ambiwidth boolean
---@field _warned_kitty boolean
---@field _win_geom_fp table<integer, string>
---@field _pending_fold_render boolean
---@field _gutter_ns integer
---@field _gutter_win_ns table<integer, integer>
---@field _gutter_bufs table<integer, integer>
---@field _gutter_keys table<integer, string>
---@field _gutter_scoped_wins table<integer, boolean>
local ConnectorRibbons = oop.create_class("ConnectorRibbons")

---@param layout Layout
function ConnectorRibbons:init(layout)
  self.layout = layout
  self.slots = {}
  self._renderer = UNICODE_RENDERER
  self._hunks_key = nil
  self._hunks = {}
  self._destroying = false
  self._bouncing = false
  self._warned_filler = false
  self._warned_linematch = false
  self._warned_ambiwidth = false
  self._warned_kitty = false
  self._win_geom_fp = {}
  self._pending_fold_render = false
  self._gutter_ns = api.nvim_create_namespace("")
  self._gutter_win_ns = {}
  self._gutter_bufs = {}
  self._gutter_keys = {}
  self._gutter_scoped_wins = {}
end

---Compute a safe divider width clamped against the row's available columns so
---wide dividers cannot squeeze adjacent diff panes on narrow terminals.
---@param layout Layout
---@param pairs_spec [string, string][]
---@param configured_width integer
---@return integer
local function clamped_divider_width(layout, pairs_spec, configured_width)
  local row_width = 0
  local pane_count = 0
  local seen = {}
  for _, spec in ipairs(pairs_spec) do
    for _, sym in ipairs(spec) do
      if not seen[sym] then
        seen[sym] = true
        pane_count = pane_count + 1
        local w = layout[sym]
        if w and w:is_valid() then
          row_width = row_width + api.nvim_win_get_width(w.id)
        end
      end
    end
  end
  if row_width <= 0 then
    return configured_width
  end
  local wmw = vim.o.winminwidth
  local min_pane_width = math.max(10, wmw)
  local max_total = math.max(#pairs_spec, row_width - pane_count * min_pane_width)
  local clamped = math.max(1, math.min(configured_width, math.floor(max_total / #pairs_spec)))
  -- A 2-column non-overlapping gap cannot be created with Neovim splits (1
  -- separator without a split, or >= 3 columns with a 1-column backing split),
  -- and a `(clamped - 2)`-column backing split cannot remain narrower than
  -- `'winminwidth'` without raising `E36` or expanding on `wincmd =`. Fall
  -- back to separator-only (`1`) in both cases for zero pane occlusion.
  if clamped == 2 or (clamped >= 3 and (clamped - 2) < wmw) then
    return 1
  end
  return clamped
end

---Create one narrow divider slot per entry in `layout.ribbon_pairs` and install
---reactive autocmds. For `width >= 3`, opens a `(width - 2)`-column backing
---split so `[left_sep, split, right_sep]` equals `width` columns total with
---zero pane occlusion; for `width <= 2` (or when a backing split cannot fit),
---falls back to separator-only rendering with no extra split.
function ConnectorRibbons:create()
  local pairs_spec = self.layout.ribbon_pairs or {}
  if #pairs_spec == 0 then
    return
  end

  local conf = config.get_config().view.connector_ribbons
  local total_width = clamped_divider_width(self.layout, pairs_spec, conf.width)
  local split_width = total_width >= 3 and (total_width - 2) or 0
  local curwin = api.nvim_get_current_win()
  local created_split = false

  for _, spec in ipairs(pairs_spec) do
    local left_sym, right_sym = spec[1], spec[2]
    local left_win = self.layout[left_sym]
    local right_win = self.layout[right_sym]
    if left_win and right_win and left_win:is_valid() and right_win:is_valid() then
      local div_win, split_buf
      local slot_uses_split = false
      local slot_width = 1

      if split_width > 0 then
        local ok = pcall(api.nvim_win_call, left_win.id, function()
          vim.cmd("noautocmd belowright " .. split_width .. "vsplit")
          div_win = api.nvim_get_current_win()
        end)
        if ok and div_win and api.nvim_win_is_valid(div_win) and div_win ~= left_win.id then
          split_buf = api.nvim_create_buf(false, true)
          local ok_set = pcall(api.nvim_win_set_buf, div_win, split_buf)
          if ok_set then
            setup_divider_win(div_win, split_buf, split_width)
            slot_uses_split = true
            slot_width = total_width
            created_split = true
          else
            pcall(api.nvim_win_close, div_win, true)
            pcall(api.nvim_buf_delete, split_buf, { force = true })
            div_win = nil
            split_buf = nil
          end
        else
          div_win = nil
          split_buf = nil
        end
      end

      self.slots[#self.slots + 1] = {
        left_sym = left_sym,
        right_sym = right_sym,
        left = left_win,
        right = right_win,
        uses_split = slot_uses_split,
        target_width = slot_width,
        win = div_win,
        split_buf = split_buf,
      }
    end
  end

  -- Rebalance diff panes once after inserting backing splits (before autocmds
  -- are installed so `wincmd =` does not trigger a redundant `WinResized`).
  if created_split then
    pcall(api.nvim_command, "wincmd =")
  end

  if api.nvim_win_is_valid(curwin) then
    api.nvim_set_current_win(curwin)
  end

  active_instances[self] = true
  for _, w in ipairs(self.layout.windows) do
    if w:is_valid() then
      watched_diff_wins[w.id] = self
    end
  end
  ensure_fold_provider()

  self:_install_autocmds()
end

---True when every created divider slot's backing window is still valid.
---@return boolean
function ConnectorRibbons:is_valid()
  if #self.slots == 0 then
    return false
  end
  for _, slot in ipairs(self.slots) do
    if slot.uses_split and not (slot.win and api.nvim_win_is_valid(slot.win)) then
      return false
    end
  end
  return true
end

---Check whether `winid` is one of this layout's diff or divider windows.
---@param winid integer
---@return boolean
function ConnectorRibbons:_owns_win(winid)
  for _, w in ipairs(self.layout.windows) do
    if w.id == winid then
      return true
    end
  end
  for _, slot in ipairs(self.slots) do
    if slot.win == winid or slot.float_win == winid then
      return true
    end
  end
  return false
end

---Check whether `buf` is currently displayed in any of this layout's diff
---windows (excluding divider scratch buffers and unrelated buffers).
---@param buf integer
---@return boolean
function ConnectorRibbons:_owns_diff_buf(buf)
  for _, w in ipairs(self.layout.windows) do
    if w:is_valid() and api.nvim_win_get_buf(w.id) == buf then
      return true
    end
  end
  return false
end

---Return true when this layout's windows belong to the active tabpage.
---@return boolean
function ConnectorRibbons:_is_tab_active()
  local cur_tab = api.nvim_get_current_tabpage()
  for _, w in ipairs(self.layout.windows) do
    if w:is_valid() then
      return api.nvim_win_get_tabpage(w.id) == cur_tab
    end
  end
  return false
end

---Find the ribbon slot whose divider window is `winid`, if any.
---@param winid integer
---@return diffview.RibbonSlot?
function ConnectorRibbons:_slot_by_win(winid)
  for _, slot in ipairs(self.slots) do
    if slot.win == winid then
      return slot
    end
  end
  return nil
end

---Skip focus past a divider window to the adjacent diff window.
---@param slot diffview.RibbonSlot
function ConnectorRibbons:_bounce_focus(slot)
  if self._destroying or self._bouncing then
    return
  end
  local left_valid = slot.left:is_valid()
  local right_valid = slot.right:is_valid()
  if not left_valid and not right_valid then
    return
  end

  local prev_win = vim.fn.win_getid(vim.fn.winnr("#"))
  local target
  if prev_win == slot.left.id and right_valid then
    target = slot.right.id
  elseif prev_win == slot.right.id and left_valid then
    target = slot.left.id
  else
    target = right_valid and slot.right.id or slot.left.id
  end

  self._bouncing = true
  pcall(api.nvim_set_current_win, target)
  self._bouncing = false
end

function ConnectorRibbons:_install_autocmds()
  next_instance_id = next_instance_id + 1
  local group = api.nvim_create_augroup("diffview_connector_ribbons_" .. next_instance_id, {
    clear = true,
  })
  self.augroup = group

  -- Frame-locked updates on scroll and window resize.
  api.nvim_create_autocmd({ "WinScrolled", "WinResized" }, {
    group = group,
    callback = function()
      if self._destroying then
        return
      end
      local relevant = false
      local ev = vim.v.event
      if type(ev) == "table" then
        if type(ev.windows) == "table" then
          for _, wid in ipairs(ev.windows) do
            if self:_owns_win(wid) then
              relevant = true
              break
            end
          end
        else
          for k in pairs(ev) do
            local wid = tonumber(k)
            if wid and self:_owns_win(wid) then
              relevant = true
              break
            end
          end
        end
      else
        relevant = true
      end
      if relevant then
        self:_stop_timer()
        self:render()
      end
    end,
  })

  -- Debounced updates on diff buffer edits (scoped to layout diff buffers so
  -- divider writes and unrelated buffers never trigger redundant work).
  api.nvim_create_autocmd("TextChanged", {
    group = group,
    callback = function(ev)
      if not self._destroying and ev.buf and self:_owns_diff_buf(ev.buf) then
        self:refresh(DEBOUNCE_MS)
      end
    end,
  })

  api.nvim_create_autocmd("TextChangedI", {
    group = group,
    callback = function(ev)
      if not self._destroying and ev.buf and self:_owns_diff_buf(ev.buf) then
        self:refresh(INSERT_DEBOUNCE_MS)
      end
    end,
  })

  api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    callback = function()
      if not self._destroying and self:_owns_win(api.nvim_get_current_win()) then
        self:refresh()
      end
    end,
  })

  api.nvim_create_autocmd({ "DiffUpdated", "VimResized", "TabEnter" }, {
    group = group,
    callback = function()
      if not self._destroying and self:_is_tab_active() then
        self:refresh()
      end
    end,
  })

  api.nvim_create_autocmd("OptionSet", {
    group = group,
    pattern = {
      "diffopt",
      "winhighlight",
      "winbar",
      "foldlevel",
      "foldenable",
      "foldmethod",
      "wrap",
      "ambiwidth",
      "fillchars",
    },
    callback = function(ev)
      if self._destroying or (syncing_winbar and ev.match == "winbar") then
        return
      end
      self:invalidate()
      self:refresh()
    end,
  })

  api.nvim_create_autocmd("ColorScheme", {
    group = group,
    callback = function()
      hl_cache = {}
      kitty.clear_hl_cache()
      if not self._destroying then
        self:invalidate()
        self:refresh()
      end
    end,
  })

  -- Bounce focus out of divider windows into the adjacent diff pane.
  api.nvim_create_autocmd("WinEnter", {
    group = group,
    callback = function()
      if self._destroying then
        return
      end
      local slot = self:_slot_by_win(api.nvim_get_current_win())
      if slot then
        self:_bounce_focus(slot)
      end
    end,
  })

  api.nvim_create_autocmd("WinClosed", {
    group = group,
    callback = function(ev)
      local closed = tonumber(ev.match)
      if not closed then
        return
      end
      if watched_diff_wins[closed] == self then
        watched_diff_wins[closed] = nil
        self._win_geom_fp[closed] = nil
        uninstall_fold_provider_if_empty()
      end
      for _, slot in ipairs(self.slots) do
        if slot.win == closed then
          slot.win = nil
          slot.split_buf = nil
          slot.render_key = nil
          if slot.float_win and api.nvim_win_is_valid(slot.float_win) then
            pcall(api.nvim_win_close, slot.float_win, true)
          end
          slot.float_win = nil
          slot.float_cfg_key = nil
        elseif slot.float_win == closed then
          slot.float_win = nil
          slot.float_cfg_key = nil
          slot.render_key = nil
        end
      end
    end,
  })
end

function ConnectorRibbons:_stop_timer()
  if self.timer then
    pcall(self.timer.stop, self.timer)
  end
end

---Force the next `render()` to recompute hunks and repaint every divider.
function ConnectorRibbons:invalidate()
  self._hunks_key = nil
  self._gutter_keys = {}
  for _, slot in ipairs(self.slots) do
    slot.render_key = nil
  end
end

---Schedule a debounced render.
---@param delay_ms? integer
function ConnectorRibbons:refresh(delay_ms)
  if self._destroying or not self:_is_tab_active() then
    return
  end
  if not self.timer then
    self.timer = assert(uv.new_timer())
  end
  self.timer:stop()
  self.timer:start(
    delay_ms or DEBOUNCE_MS,
    0,
    vim.schedule_wrap(function()
      if not self._destroying and self:_is_tab_active() then
        self:render()
      end
    end)
  )
end

---Compute (or reuse cached) hunks across only the non-nulled diff windows in
---the layout, matching Neovim's diff participation (`Window:apply_null_winopts`
---disables `'diff'` on nulled panes). Slots touching a nulled pane get `{}`.
---@return diffview.RibbonHunk[][]?
function ConnectorRibbons:_current_hunks()
  local buffers = {}
  local win_to_idx = {}
  local key_parts = {}

  for _, w in ipairs(self.layout.windows) do
    if w:is_valid() and not w:is_nulled() then
      local buf = api.nvim_win_get_buf(w.id)
      if api.nvim_buf_is_valid(buf) then
        local idx = #buffers + 1
        buffers[idx] = buf
        win_to_idx[w.id] = idx
        key_parts[#key_parts + 1] = w.id .. ":" .. buf .. ":" .. vim.b[buf].changedtick
      end
    end
  end

  local active_links = {}
  local slot_to_link = {}
  for i, slot in ipairs(self.slots) do
    local li = win_to_idx[slot.left.id]
    local ri = win_to_idx[slot.right.id]
    if li and ri then
      local link_idx = #active_links + 1
      active_links[link_idx] = { li, ri }
      slot_to_link[i] = link_idx
      key_parts[#key_parts + 1] = i .. ":" .. li .. "-" .. ri
    else
      key_parts[#key_parts + 1] = i .. ":null"
    end
  end

  key_parts[#key_parts + 1] = vim.o.diffopt
  local key = table.concat(key_parts, "|")
  if key ~= self._hunks_key then
    local out = {}
    if #buffers >= 2 and #active_links > 0 then
      local line_lists = {}
      for i, buf in ipairs(buffers) do
        line_lists[i] = api.nvim_buf_get_lines(buf, 0, -1, false)
      end
      local computed = compute_hunks_from_lines(line_lists, active_links)
      for i = 1, #self.slots do
        local link_idx = slot_to_link[i]
        out[i] = link_idx and computed[link_idx] or {}
      end
    else
      for i = 1, #self.slots do
        out[i] = {}
      end
    end
    self._hunks = out
    self._hunks_key = key
  end

  return self._hunks
end

---Warn once if `'diffopt'` contains `filler` or `linematch:*` while ribbons are
---active. Filler lines flatten ribbons into horizontal blocks, and Neovim's
---`linematch` without `filler` still renders ghost filler rows that shift text
---relative to `nvim_win_text_height()` and corrupt cursor redraws. Resets when
---the offending option is removed.
function ConnectorRibbons:_check_filler_warning()
  local has_filler = diffopt_has_filler()
  if has_filler then
    if not self._warned_filler then
      self._warned_filler = true
      utils.warn(
        "`'diffopt'` contains `filler` while `view.connector_ribbons` is enabled: "
          .. "filler lines pad both sides to equal heights and flatten connector ribbons into horizontal blocks. "
          .. "Run `:verbose set diffopt?` to see what set it, or `:set diffopt-=filler` to restore curved ribbons."
      )
    end
  else
    self._warned_filler = false
  end

  local lm = diffopt_linematch_entry()
  if lm and not has_filler then
    if not self._warned_linematch then
      self._warned_linematch = true
      utils.warn(
        string.format(
          "`'diffopt'` contains `%s` without `filler` while `view.connector_ribbons` is enabled: "
            .. "Neovim still renders `linematch` filler rows even when `filler` is unset, misaligning ribbons and redraws. "
            .. "Run `:set diffopt-=%s` to restore alignment.",
          lm,
          lm
        )
      )
    end
  else
    self._warned_linematch = false
  end
end

---Warn once when `'ambiwidth'` makes the configured glyph style double-width
---and forces the single-column solid-cell fallback.
---@param style DiffviewConnectorRibbonStyle
function ConnectorRibbons:_check_ambiwidth_warning(style)
  if effective_raster_style(style) == "block" then
    if not self._warned_ambiwidth then
      self._warned_ambiwidth = true
      utils.warn(
        string.format(
          "`'ambiwidth'` (`%s`) makes `%s` block glyphs double-width; "
            .. "connector ribbons fell back to single-column solid cells to avoid clipping.",
          vim.o.ambiwidth,
          style
        )
      )
    end
  else
    self._warned_ambiwidth = false
  end
end

---Warn once when `style = "kitty"` is requested explicitly on an environment
---where the Kitty Unicode-placeholder probe determined it is unavailable.
---@param style DiffviewConnectorRibbonStyle
function ConnectorRibbons:_check_kitty_warning(style)
  if style ~= "kitty" then
    self._warned_kitty = false
    return
  end
  local state, reason = kitty.get_probe_state()
  if state == "unsupported" then
    if not self._warned_kitty then
      self._warned_kitty = true
      local detail = reason and (": " .. reason) or ""
      utils.warn(
        string.format(
          "`view.connector_ribbons.style = \"kitty\"` is unavailable%s; "
            .. "falling back to Unicode connector ribbons.",
          detail
        )
      )
    end
  elseif state == "supported" then
    self._warned_kitty = false
  end
end

---Synchronise window scoping for this instance's gutter extmark namespace so
---`number_hl_group` marks never leak into other windows showing the same buffer.
---@param target_wins table<integer, boolean>
function ConnectorRibbons:_sync_gutter_scope(target_wins)
  if not WIN_SCOPE_SUPPORTED then
    return
  end
  local changed = false
  for wid in pairs(target_wins) do
    if not self._gutter_scoped_wins[wid] then
      changed = true
      break
    end
  end
  if not changed then
    for wid in pairs(self._gutter_scoped_wins) do
      if not target_wins[wid] then
        changed = true
        break
      end
    end
  end
  if not changed then
    return
  end

  if win_add_ns and win_remove_ns then
    for wid in pairs(self._gutter_scoped_wins) do
      if not target_wins[wid] and api.nvim_win_is_valid(wid) then
        pcall(win_remove_ns, wid, self._gutter_ns)
      end
    end
    for wid in pairs(target_wins) do
      if not self._gutter_scoped_wins[wid] and api.nvim_win_is_valid(wid) then
        pcall(win_add_ns, wid, self._gutter_ns)
      end
    end
  elseif ns_set then
    local wins = {}
    for wid in pairs(target_wins) do
      if api.nvim_win_is_valid(wid) then
        wins[#wins + 1] = wid
      end
    end
    pcall(ns_set, self._gutter_ns, { wins = wins })
  end

  self._gutter_scoped_wins = {}
  for wid in pairs(target_wins) do
    if api.nvim_win_is_valid(wid) then
      self._gutter_scoped_wins[wid] = true
    end
  end
end

---Scope a dedicated per-window gutter namespace to `wid` (or unscope when `wid`
---is nil).
---@param ns integer
---@param wid? integer
---@param prev_wid? integer
local function set_win_ns_scope(ns, wid, prev_wid)
  ---@diagnostic disable-next-line: undefined-field -- Neovim 0.12 API.
  local win_add_ns = api.nvim_win_add_ns
  ---@diagnostic disable-next-line: undefined-field -- Neovim 0.12 API.
  local win_remove_ns = api.nvim_win_remove_ns
  ---@diagnostic disable-next-line: undefined-field -- Neovim 0.10/0.11 API.
  local ns_set = api.nvim__ns_set

  if win_add_ns and win_remove_ns then
    if prev_wid and prev_wid ~= wid and api.nvim_win_is_valid(prev_wid) then
      pcall(win_remove_ns, prev_wid, ns)
    end
    if wid and api.nvim_win_is_valid(wid) then
      pcall(win_add_ns, wid, ns)
    end
  elseif ns_set then
    if wid and api.nvim_win_is_valid(wid) then
      pcall(ns_set, ns, { wins = { wid } })
    else
      pcall(ns_set, ns, { wins = {} })
    end
  end
end

---Clear all gutter `number_hl_group` extmarks and release window scoping.
function ConnectorRibbons:_clear_gutter_marks()
  local seen = {}
  for _, buf in pairs(self._gutter_bufs) do
    if buf and not seen[buf] and api.nvim_buf_is_valid(buf) then
      seen[buf] = true
      api.nvim_buf_clear_namespace(buf, self._gutter_ns, 0, -1)
    end
  end
  for wid, wns in pairs(self._gutter_win_ns) do
    for buf in pairs(seen) do
      api.nvim_buf_clear_namespace(buf, wns, 0, -1)
    end
    set_win_ns_scope(wns, nil, wid)
  end
  self:_sync_gutter_scope({})
  self._gutter_win_ns = {}
  self._gutter_bufs = {}
  self._gutter_keys = {}
end

local GUTTER_KIND_PRIO = { add = 1, delete = 1, change = 2 }

---Return the 0-based byte offset where the final display row of `lnum` starts
---in `winid`, or `nil` if `lnum`'s final display row is scrolled off-screen
---while wrapped. Returns `0` for unwrapped or single-row lines.
---@param winid? integer
---@param buf integer
---@param lnum integer 1-based line number.
---@return integer?
local function last_wrapped_row_start_col(winid, buf, lnum)
  if not (winid and api.nvim_win_is_valid(winid)) or not vim.wo[winid].wrap then
    return 0
  end
  local ok_h, hinfo = pcall(api.nvim_win_text_height, winid, {
    start_row = lnum - 1,
    end_row = lnum - 1,
  })
  local text_rows = (ok_h and hinfo) and (hinfo.all - (hinfo.fill or 0)) or nil
  if text_rows and text_rows <= 1 then
    return 0
  end
  local line = api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1] or ""
  local len = #line
  if len == 0 then
    return 0
  end
  local sp_end = vim.fn.screenpos(winid, lnum, len)
  local last_srow = sp_end and sp_end.row or 0
  if last_srow <= 0 then
    return nil
  end
  -- If an expanded trailing tab or `listchars=eol:$` overflows onto an extra
  -- display row past the last byte's starting row, place the underline at byte
  -- column `len` (covering only that final overflow row via `hl_eol`).
  if text_rows and text_rows > 1 then
    local sp_first = vim.fn.screenpos(winid, lnum, 1)
    if sp_first and sp_first.row > 0 and (last_srow - sp_first.row + 1) < text_rows then
      return len
    end
  end
  local lo, hi = 1, len
  while lo < hi do
    local mid = math.floor((lo + hi) * 0.5)
    local sp = vim.fn.screenpos(winid, lnum, mid)
    if sp and sp.row == last_srow then
      hi = mid
    else
      lo = mid + 1
    end
  end
  while lo > 1 do
    local b = line:byte(lo)
    if b and b >= 0x80 and b < 0xC0 then
      lo = lo - 1
    else
      break
    end
  end
  return lo - 1
end

---Update per-window `number_hl_group` gutter tinting and composable 0-line gap
---underlines (`hl_group` + `hl_eol` on the final display row, plus
---`number_hl_group` when unwrapped) across active diff panes so ribbon colours
---continue across the line-number column and mark zero-line anchors without
---clobbering existing `line_hl_group` highlights.
---@param hunks_per_slot diffview.RibbonHunk[][]?
---@param slot_palettes table<integer, diffview.RibbonPalette>
function ConnectorRibbons:_render_gutter(hunks_per_slot, slot_palettes)
  -- Collect active windows and their per-line highlight colours across slots.
  ---@type table<integer, boolean>
  local active_wins = {}
  ---@type table<integer, table<integer, { prio: integer, color?: diffview.RibbonColor, gap_prio: integer, gap?: diffview.RibbonColor }>>
  local win_marks = {}
  ---@type table<integer, integer>
  local active_bufs = {}

  local function ensure_mark(wid, lnum)
    local marks = win_marks[wid]
    if not marks then
      marks = {}
      win_marks[wid] = marks
    end
    local entry = marks[lnum]
    if not entry then
      entry = { prio = 0, gap_prio = 0 }
      marks[lnum] = entry
    end
    return entry
  end

  local function record_lines(wid, start_lnum, count, kind, color)
    if count <= 0 or not color then
      return
    end
    local prio = GUTTER_KIND_PRIO[kind] or 1
    for lnum = start_lnum, start_lnum + count - 1 do
      local entry = ensure_mark(wid, lnum)
      if prio >= entry.prio then
        entry.prio = prio
        entry.color = color
      end
    end
  end

  local function record_gap(wid, anchor_lnum, kind, color)
    if anchor_lnum < 1 or not color then
      return
    end
    local prio = GUTTER_KIND_PRIO[kind] or 1
    local entry = ensure_mark(wid, anchor_lnum)
    if prio >= entry.gap_prio then
      entry.gap_prio = prio
      entry.gap = color
    end
  end

  for idx, slot in ipairs(self.slots) do
    local palette = slot_palettes[idx]
    local hunks = hunks_per_slot and hunks_per_slot[idx]
    if
      palette
      and hunks
      and slot.left:is_valid()
      and slot.right:is_valid()
      and not slot.left:is_nulled()
      and not slot.right:is_nulled()
    then
      local lw, rw = slot.left.id, slot.right.id
      active_wins[lw] = true
      active_wins[rw] = true
      active_bufs[lw] = api.nvim_win_get_buf(lw)
      active_bufs[rw] = api.nvim_win_get_buf(rw)
      for _, h in ipairs(hunks) do
        local c = palette[h.kind]
        if h.left_count > 0 then
          record_lines(lw, h.left_start, h.left_count, h.kind, c)
        elseif h.right_count > 0 then
          record_gap(lw, h.left_start, h.kind, c)
        end
        if h.right_count > 0 then
          record_lines(rw, h.right_start, h.right_count, h.kind, c)
        elseif h.left_count > 0 then
          record_gap(rw, h.right_start, h.kind, c)
        end
      end
    end
  end

  -- Group active windows by buffer. When window-scoped namespaces are
  -- supported, single-window buffers share `_gutter_ns` while any buffer
  -- displayed in multiple panes gets an isolated per-window namespace with
  -- independent wrap/visibility gap-underline projection. Without window
  -- scoping (Neovim 0.10), shared buffers stay merged on `_gutter_ns` and
  -- suppress wrapped gap underlines so differing pane widths never double-draw.
  local buf_wins = {}
  for wid, buf in pairs(active_bufs) do
    if api.nvim_buf_is_valid(buf) then
      buf_wins[buf] = buf_wins[buf] or {}
      buf_wins[buf][#buf_wins[buf] + 1] = wid
    end
  end

  local shared_ns_wins = {}
  local per_win_ns_wins = {}
  for wid, buf in pairs(active_bufs) do
    if buf_wins[buf] then
      if WIN_SCOPE_SUPPORTED and #buf_wins[buf] > 1 then
        per_win_ns_wins[wid] = buf
      else
        shared_ns_wins[wid] = true
      end
    end
  end

  self:_sync_gutter_scope(shared_ns_wins)

  -- Clear retired per-window namespaces FIRST, while `_gutter_bufs[wid]` still
  -- holds their previous buffer association, so extmarks are always cleared
  -- before unscoping (`wins = {}` would otherwise make surviving marks global).
  for wid, wns in pairs(self._gutter_win_ns) do
    local old_buf = self._gutter_bufs[wid]
    local cur_buf = per_win_ns_wins[wid]
    if not cur_buf then
      if old_buf and api.nvim_buf_is_valid(old_buf) then
        api.nvim_buf_clear_namespace(old_buf, wns, 0, -1)
      end
      local cur_active = active_bufs[wid]
      if cur_active and cur_active ~= old_buf and api.nvim_buf_is_valid(cur_active) then
        api.nvim_buf_clear_namespace(cur_active, wns, 0, -1)
      end
      set_win_ns_scope(wns, nil, wid)
      self._gutter_win_ns[wid] = nil
    elseif old_buf and old_buf ~= cur_buf and api.nvim_buf_is_valid(old_buf) then
      api.nvim_buf_clear_namespace(old_buf, wns, 0, -1)
    end
  end

  -- Clear shared `_gutter_ns` marks from buffers that are no longer displayed
  -- in any shared-namespace window, then release retired window tracking entries.
  local live_shared_bufs = {}
  for wid in pairs(shared_ns_wins) do
    live_shared_bufs[active_bufs[wid]] = true
  end
  for wid, old_buf in pairs(self._gutter_bufs) do
    if not shared_ns_wins[wid] or active_bufs[wid] ~= old_buf then
      if old_buf and not live_shared_bufs[old_buf] and api.nvim_buf_is_valid(old_buf) then
        api.nvim_buf_clear_namespace(old_buf, self._gutter_ns, 0, -1)
      end
      if not active_wins[wid] then
        self._gutter_bufs[wid] = nil
        self._gutter_keys[wid] = nil
      end
    end
  end

  -- Write gutter tints and wrapped-aware gap underlines independently for each
  -- per-window namespace, and merged per buffer on `_gutter_ns` (which only
  -- sees multi-window buffers when window scoping is unavailable).
  local shared_buf_entries = {}
  local shared_buf_wins = {}

  for wid, buf in pairs(active_bufs) do
    if api.nvim_buf_is_valid(buf) then
      if per_win_ns_wins[wid] then
        local ns = self._gutter_win_ns[wid]
        if not ns then
          ns = api.nvim_create_namespace("")
          self._gutter_win_ns[wid] = ns
        end
        set_win_ns_scope(ns, wid)

        local marks = win_marks[wid] or {}
        local lnums = {}
        for lnum in pairs(marks) do
          lnums[#lnums + 1] = lnum
        end
        table.sort(lnums)

        local line_count = api.nvim_buf_line_count(buf)
        local gap_cols = {}
        local key_parts = {
          tostring(ns),
          tostring(buf),
          tostring(api.nvim_buf_get_changedtick(buf)),
        }
        for _, lnum in ipairs(lnums) do
          local m = marks[lnum]
          local gcol = nil
          if m.gap and lnum >= 1 and lnum <= line_count then
            gcol = last_wrapped_row_start_col(wid, buf, lnum)
            gap_cols[lnum] = gcol
          end
          key_parts[#key_parts + 1] = lnum
            .. ":"
            .. color_token(m.color)
            .. ":"
            .. color_token(m.gap)
            .. ":"
            .. tostring(gcol)
        end
        local key = table.concat(key_parts, "|")

        if self._gutter_keys[wid] ~= key or self._gutter_bufs[wid] ~= buf then
          api.nvim_buf_clear_namespace(buf, ns, 0, -1)
          for _, lnum in ipairs(lnums) do
            if lnum >= 1 and lnum <= line_count then
              local m = marks[lnum]
              local gcol = gap_cols[lnum]
              local line_hl = gcol ~= nil and get_gap_line_hl_group(m.gap) or nil
              local num_hl = get_gutter_hl_group(m.color, gcol == 0 and m.gap or nil)
              if line_hl then
                api.nvim_buf_set_extmark(buf, ns, lnum - 1, gcol, {
                  number_hl_group = num_hl,
                  end_row = lnum,
                  end_col = 0,
                  hl_group = line_hl,
                  hl_eol = true,
                  priority = 90,
                })
              elseif num_hl then
                api.nvim_buf_set_extmark(buf, ns, lnum - 1, 0, {
                  number_hl_group = num_hl,
                  priority = 90,
                })
              end
            end
          end
          self._gutter_bufs[wid] = buf
          self._gutter_keys[wid] = key
        end
      else
        shared_buf_wins[buf] = shared_buf_wins[buf] or {}
        shared_buf_wins[buf][#shared_buf_wins[buf] + 1] = wid
        local dst = shared_buf_entries[buf]
        if not dst then
          dst = {}
          shared_buf_entries[buf] = dst
        end
        local marks = win_marks[wid]
        if marks then
          for lnum, entry in pairs(marks) do
            local existing = dst[lnum]
            if not existing then
              dst[lnum] = {
                prio = entry.prio,
                color = entry.color,
                gap_prio = entry.gap_prio,
                gap = entry.gap,
              }
            else
              if entry.color and entry.prio >= existing.prio then
                existing.prio = entry.prio
                existing.color = entry.color
              end
              if entry.gap and entry.gap_prio >= existing.gap_prio then
                existing.gap_prio = entry.gap_prio
                existing.gap = entry.gap
              end
            end
          end
        end
      end
    end
  end

  for buf, marks in pairs(shared_buf_entries) do
    local wins = shared_buf_wins[buf]
    local multi_unscoped = #wins > 1
    local any_wrapped = false
    if multi_unscoped then
      for _, wid in ipairs(wins) do
        if api.nvim_win_is_valid(wid) and vim.wo[wid].wrap then
          any_wrapped = true
          break
        end
      end
    end

    local lnums = {}
    for lnum in pairs(marks) do
      lnums[#lnums + 1] = lnum
    end
    table.sort(lnums)

    local line_count = api.nvim_buf_line_count(buf)
    local gap_cols = {}
    local key_parts = {
      tostring(self._gutter_ns),
      tostring(buf),
      tostring(api.nvim_buf_get_changedtick(buf)),
    }
    for _, lnum in ipairs(lnums) do
      local m = marks[lnum]
      local gcol = nil
      if m.gap and lnum >= 1 and lnum <= line_count then
        if multi_unscoped then
          -- Without per-window namespace scoping, skip window-dependent wrapped
          -- underlines on shared buffers rather than misprojecting across panes.
          gcol = any_wrapped and nil or 0
        else
          gcol = last_wrapped_row_start_col(wins[1], buf, lnum)
        end
        gap_cols[lnum] = gcol
      end
      key_parts[#key_parts + 1] = lnum
        .. ":"
        .. color_token(m.color)
        .. ":"
        .. color_token(m.gap)
        .. ":"
        .. tostring(gcol)
    end
    local key = table.concat(key_parts, "|")

    local needs_update = false
    for _, wid in ipairs(wins) do
      if self._gutter_keys[wid] ~= key or self._gutter_bufs[wid] ~= buf then
        needs_update = true
        break
      end
    end

    if needs_update then
      api.nvim_buf_clear_namespace(buf, self._gutter_ns, 0, -1)
      for _, lnum in ipairs(lnums) do
        if lnum >= 1 and lnum <= line_count then
          local m = marks[lnum]
          local gcol = gap_cols[lnum]
          local line_hl = gcol ~= nil and get_gap_line_hl_group(m.gap) or nil
          local num_hl = get_gutter_hl_group(m.color, gcol == 0 and m.gap or nil)
          if line_hl then
            api.nvim_buf_set_extmark(buf, self._gutter_ns, lnum - 1, gcol, {
              number_hl_group = num_hl,
              end_row = lnum,
              end_col = 0,
              hl_group = line_hl,
              hl_eol = true,
              priority = 90,
            })
          elseif num_hl then
            api.nvim_buf_set_extmark(buf, self._gutter_ns, lnum - 1, 0, {
              number_hl_group = num_hl,
              priority = 90,
            })
          end
        end
      end
      for _, wid in ipairs(wins) do
        self._gutter_bufs[wid] = buf
        self._gutter_keys[wid] = key
      end
    end
  end
end

---Render all divider windows for the current viewport and diff state.
function ConnectorRibbons:render()
  if self._destroying or #self.slots == 0 or not self:_is_tab_active() then
    return
  end

  local conf = config.get_config().view.connector_ribbons
  local style = conf.style
  local renderer = resolve_renderer(style)
  if self._renderer ~= renderer then
    for _, slot in ipairs(self.slots) do
      self._renderer.destroy_slot(slot)
    end
    self._renderer = renderer
  end

  local sep_char = vertical_sep_char()
  local sep_color = resolve_separator_gui_color()
  local hunks_per_slot = self:_current_hunks()
  local rendered_live = false
  local slot_palettes = {}

  for idx, slot in ipairs(self.slots) do
    sync_winbar(slot)

    local row, col, div_w, div_h, has_winbar = compute_slot_rect(slot)
    local float_row = (row and has_winbar) and (row - 1) or row
    local float_h = (div_h and has_winbar) and (div_h + 1) or div_h
    if not (row and col and div_w and div_h and float_row and float_h) then
      renderer.destroy_slot(slot)
    elseif ensure_float(slot, float_row, col, div_w, float_h) then
      local is_empty = not (
        hunks_per_slot
        and slot.left:is_valid()
        and slot.right:is_valid()
        and not slot.left:is_nulled()
        and not slot.right:is_nulled()
      )

      if is_empty then
        renderer.render_slot({
          slot = slot,
          ribbons = {},
          width = div_w,
          height = div_h,
          palette = {},
          style = style,
          sep_char = sep_char,
          sep_color = sep_color,
          has_winbar = has_winbar,
          is_empty = true,
        })
      else
        rendered_live = true
        local left_vp = measure_viewport(slot.left.id)
        local right_vp = measure_viewport(slot.right.id)
        if left_vp and right_vp then
          local palette = resolve_palette(slot.left.id, slot.right.id)
          slot_palettes[idx] = palette
          -- Reached only when `is_empty` was false, which required
          -- `hunks_per_slot` to be non-nil.
          local slot_hunks = (hunks_per_slot or {})[idx] or {}
          local ribbons = compute_ribbons(slot_hunks, left_vp, right_vp, row, div_h)
          renderer.render_slot({
            slot = slot,
            ribbons = ribbons,
            width = div_w,
            height = div_h,
            palette = palette,
            style = style,
            sep_char = sep_char,
            sep_color = sep_color,
            has_winbar = has_winbar,
            is_empty = false,
          })
        end
      end
    end
  end

  self:_render_gutter(hunks_per_slot, slot_palettes)

  if rendered_live then
    self:_check_filler_warning()
    self:_check_kitty_warning(style)
    if renderer.check_warnings then
      renderer.check_warnings(self, style)
    end
  end
end

---Close all divider windows and release timers and autocmds.
function ConnectorRibbons:destroy()
  if self._destroying then
    return
  end
  self._destroying = true

  self:_clear_gutter_marks()

  if self.timer then
    pcall(self.timer.stop, self.timer)
    pcall(self.timer.close, self.timer)
    self.timer = nil
  end

  if self.augroup then
    pcall(api.nvim_del_augroup_by_id, self.augroup)
    self.augroup = nil
  end

  for _, slot in ipairs(self.slots) do
    self._renderer.destroy_slot(slot)
    if slot.win and api.nvim_win_is_valid(slot.win) then
      pcall(api.nvim_win_close, slot.win, true)
    end
    slot.win = nil
    slot.split_buf = nil
    slot.buf = nil
  end
  active_instances[self] = nil
  for wid, owner in pairs(watched_diff_wins) do
    if owner == self then
      watched_diff_wins[wid] = nil
    end
  end
  uninstall_fold_provider_if_empty()
  self._win_geom_fp = {}
  self.slots = {}
  self._hunks_key = nil
  self._hunks = {}
end

M.ConnectorRibbons = ConnectorRibbons
M._test = {
  parse_diffopt = parse_diffopt,
  compute_hunks_from_lines = compute_hunks_from_lines,
  resolve_winhl_group = resolve_winhl_group,
  resolve_palette = resolve_palette,
  measure_viewport = measure_viewport,
  compute_ribbons = compute_ribbons,
  sextant_char = sextant_char,
  supports_legacy_computing = supports_legacy_computing,
  edge_to_wedge = edge_to_wedge,
  effective_raster_style = effective_raster_style,
  clamped_divider_width = clamped_divider_width,
  is_fold_provider_installed = function()
    return fold_provider_installed
  end,
  rasterize = rasterize,
  ease = ease,
  resolve_renderer = resolve_renderer,
  renderers = RENDERERS,
  clear_hl_cache = function()
    hl_cache = {}
    kitty.clear_hl_cache()
  end,
}

return M
