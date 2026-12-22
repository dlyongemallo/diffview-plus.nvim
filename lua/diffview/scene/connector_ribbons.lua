-- Pure-character sub-cell Unicode connector ribbons for side-by-side diff
-- layouts (`diff2_horizontal*`, `diff3_horizontal`, `diff3_mixed`,
-- `diff4_mixed`). Renders smooth S-curve bands inside dedicated narrow divider
-- split windows using half-blocks (`▀`/`▄`/`█`) or Legacy Computing sextants
-- (`U+1FB00..U+1FB3B`), requiring only standard Neovim 0.10+ APIs.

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
local hunks = require("diffview.scene.connector_ribbons.hunks")
local palette = require("diffview.scene.connector_ribbons.palette")
local raster = require("diffview.scene.connector_ribbons.raster")

local diffopt_has_filler = hunks.diffopt_has_filler
local diffopt_linematch_entry = hunks.diffopt_linematch_entry
local parse_diffopt = hunks.parse_diffopt
local compute_hunks_from_lines = hunks.compute_hunks_from_lines

local resolve_winhl_group = palette.resolve_winhl_group
local window_hl_color = palette.window_hl_color
local resolve_palette = palette.resolve_palette
local color_token = palette.color_token
local get_hl_group = palette.get_hl_group
local get_gutter_hl_group = palette.get_gutter_hl_group
local get_gap_line_hl_group = palette.get_gap_line_hl_group
local current_gap_style_token = palette.current_gap_style_token
local resolve_separator_gui_color = palette.resolve_separator_gui_color
local get_winbar_sep_hl_group = palette.get_winbar_sep_hl_group

local utf8_char = raster.utf8_char
local sextant_char = raster.sextant_char
local supports_legacy_computing = raster.supports_legacy_computing
local ease = raster.ease
local effective_raster_style = raster.effective_raster_style
local edge_to_wedge = raster.edge_to_wedge
local vertical_sep_char = raster.vertical_sep_char
local rasterize = raster.rasterize
local CHAR_UPPER_HALF = raster.CHAR_UPPER_HALF
local CHAR_LOWER_HALF = raster.CHAR_LOWER_HALF
local CHAR_FULL_BLOCK = raster.CHAR_FULL_BLOCK
local CHAR_LOWER_ONE_EIGHTH = raster.CHAR_LOWER_ONE_EIGHTH
local CHAR_UPPER_ONE_EIGHTH = raster.CHAR_UPPER_ONE_EIGHTH

-- Unicode 13.0 Symbols for Legacy Computing smooth mosaic wedges
-- (`U+1FB3C..U+1FB67`) plus Geometric Shapes triangles (`◢ ◣ ◤ ◥`).
-- Coordinates use vertical thirds `0..3` (`0` = top, `1` = 1/3, `2` = 2/3,
-- `3` = bottom) on the left (`yL`) and right (`yR`) cell edges.

-- Steep diagonals crossing the horizontal midpoint (`x = 0.5`) of the top or
-- bottom cell edge.

-- Cap DP table size to keep worst-case LuaJIT latency well under one 16 ms
-- frame while covering all 3-way blocks up to `linematch:70` (`24^3 = 13,824`)
-- and 4-way blocks up to 10 lines per pane (`11^4 = 14,641`).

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

local HAS_WIN_MOUSE_OPT = vim.fn.has("nvim-0.11") == 1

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

---Select the renderer backend for `style_spec`. Accepts either a single
---`DiffviewConnectorRibbonStyle` or an ordered fallback list, and returns the
---renderer paired with the resolved concrete style the renderer will consume.
---
---List entries are tried in order: `"kitty"` succeeds only when the probed
---Kitty Unicode-placeholder backend is confirmed; other entries succeed when
---`effective_raster_style` reports the font covers them. When no entry
---matches, the last candidate is returned with the Unicode renderer so
---`effective_raster_style` can degrade it internally to `"block"` glyphs.
---@param style_spec DiffviewConnectorRibbonStyleSpec
---@return diffview.RibbonRenderer, DiffviewConnectorRibbonStyle
local function resolve_renderer(style_spec)
  ---@type DiffviewConnectorRibbonStyle[]
  local candidates
  if type(style_spec) == "string" then
    candidates = { style_spec }
  else
    candidates = style_spec
  end

  for _, style in ipairs(candidates) do
    if style == "kitty" or style == "auto" then
      ensure_kitty_initialized()
      local state = kitty.get_probe_state()
      if state == "supported" and kitty.placeholder_is_single_width() then
        return RENDERERS.kitty, style
      elseif state == "idle" then
        if style == "kitty" or kitty.can_probe() then
          kitty.probe(on_kitty_refresh)
        end
      end
      -- Kitty unsupported (or still probing): fall through to the next
      -- candidate in list form, or (for a scalar) drop out of the loop so
      -- the pre-list behaviour (`UNICODE_RENDERER` with the original style)
      -- is preserved below.
    elseif effective_raster_style(style) == style then
      return RENDERERS[style] or UNICODE_RENDERER, style
    end
  end

  -- `last == "kitty"` or `"auto"` fell through because the probe is
  -- unsupported; return the Unicode renderer rather than `RENDERERS.kitty`
  -- so the raster sees it and degrades appropriately.
  local last = candidates[#candidates]
  if last == "kitty" or last == "auto" then
    return UNICODE_RENDERER, last
  end
  return RENDERERS[last] or UNICODE_RENDERER, last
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
      if self._destroying or self._suspended or (syncing_winbar and ev.match == "winbar") then
        return
      end
      self:invalidate()
      self:refresh()
    end,
  })

  api.nvim_create_autocmd("ColorScheme", {
    group = group,
    callback = function()
      palette.clear_cache()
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
  if self._destroying or self._suspended or not self:_is_tab_active() then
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
      if not self._destroying and not self._suspended and self:_is_tab_active() then
        self:render()
      end
    end)
  )
end

---Pause autocmd-driven refreshes and warnings on this instance until
---`resume()` is called. Used by the layout-swap path so that restoring
---`'diffopt'` for an incoming non-ribbon layout does not trigger a scheduled
---render against the still-live outgoing ribbons, which would otherwise emit
---a spurious filler warning. Clears the pending debounce timer and resets the
---warning memo so a legitimate warning after resume can still fire.
function ConnectorRibbons:suspend()
  if self._suspended then
    return
  end
  self._suspended = true
  if self.timer then
    self.timer:stop()
  end
  self._warned_filler = false
  self._warned_linematch = false
end

---Resume autocmd-driven refreshes paused by `suspend()`. Schedules an
---immediate refresh so any `'diffopt'` edits that landed while suspended are
---re-evaluated against the instance's current state.
function ConnectorRibbons:resume()
  if not self._suspended then
    return
  end
  self._suspended = false
  self:invalidate()
  self:refresh()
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
          '`view.connector_ribbons.style = "kitty"` is unavailable%s; '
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

  -- Fold the current `DiffviewRibbonGap` style into the per-window cache key so
  -- runtime changes to the style group invalidate the render cache alongside
  -- buffer and colour changes (the palette-level cache also keys on it).
  local gap_style_tok = current_gap_style_token()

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
          gap_style_tok,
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
              -- Ranged `number_hl_group` includes `end_row`, even at column 0.
              if num_hl then
                api.nvim_buf_set_extmark(buf, ns, lnum - 1, 0, {
                  number_hl_group = num_hl,
                  priority = 90,
                })
              end
              if line_hl then
                api.nvim_buf_set_extmark(buf, ns, lnum - 1, gcol, {
                  end_row = lnum,
                  end_col = 0,
                  hl_group = line_hl,
                  hl_eol = true,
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
      gap_style_tok,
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
          -- Ranged `number_hl_group` includes `end_row`, even at column 0.
          if num_hl then
            api.nvim_buf_set_extmark(buf, self._gutter_ns, lnum - 1, 0, {
              number_hl_group = num_hl,
              priority = 90,
            })
          end
          if line_hl then
            api.nvim_buf_set_extmark(buf, self._gutter_ns, lnum - 1, gcol, {
              end_row = lnum,
              end_col = 0,
              hl_group = line_hl,
              hl_eol = true,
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
  if self._destroying or self._suspended or #self.slots == 0 or not self:_is_tab_active() then
    return
  end

  local conf = config.get_config().view.connector_ribbons
  local renderer, style = resolve_renderer(conf.style)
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
  resolve_gap_style = palette.resolve_gap_style,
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
    palette.clear_cache()
    kitty.clear_hl_cache()
  end,
}

return M
