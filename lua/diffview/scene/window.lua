local async = require("diffview.async")
local lazy = require("diffview.lazy")
local oop = require("diffview.oop")

local EventEmitter = lazy.access("diffview.events", "EventEmitter") ---@type EventEmitter|LazyModule
local File = lazy.access("diffview.vcs.file", "File") ---@type vcs.File|LazyModule
local FileHistoryView =
  lazy.access("diffview.scene.views.file_history.file_history_view", "FileHistoryView") ---@type FileHistoryView|LazyModule
local RevType = lazy.access("diffview.vcs.rev", "RevType") ---@type RevType|LazyModule
local config = lazy.require("diffview.config") ---@module "diffview.config"
local lib = lazy.require("diffview.lib") ---@module "diffview.lib"
local utils = lazy.require("diffview.utils") ---@module "diffview.utils"

local api = vim.api
local await, pawait = async.await, async.pawait
local fmt = string.format
local logger = DiffviewGlobal.logger

local M = {}

---@class Window : diffview.Object
---@field id integer
---@field file vcs.File
---@field parent Layout
---@field emitter EventEmitter
---@field package _open_gen? integer
---@field package _diff_fold_winid? integer
local Window = oop.create_class("Window")

---@class diffview.WinoptMeta
---@field views table<View, boolean>
---@field dirty boolean

---@class diffview.DiffFoldSpec
---@field win Window
---@field foldmethod string
---@field foldexpr? string
---@field last_foldexpr? string

-- Window-local option baselines keyed by LOCAL bufnr. Process-global options
-- such as `'scrollopt'` and `'diffopt'` are owned by `View`, not `Window`.
---@type table<integer, table<string, any>>
Window.winopt_store = {}
-- Per-bufnr view-ownership and dirty tracking paired with `winopt_store`.
-- Every view that touches a LOCAL buffer registers itself in `meta.views` and
-- `view._tracked_local_bufs`, so `Window.on_view_close` deterministically
-- frees `winopt_store[bufnr]` once the last owning view closes.
---@type table<integer, diffview.WinoptMeta>
Window._winopt_meta = {}
Window._set_buf_warned = false

-- Fold-related winopts skipped when `skip_fold` is set. See #299.
local FOLD_OPTS = { foldmethod = true, foldexpr = true, foldenable = true, foldlevel = true }

-- Window-local policy/computed options to exclude from `winopt_store`
-- capture even though Neovim persists them in `b_wininfo`: `winfix*` are
-- layout policies Diffview itself sets after `_save_winopts`, `previewwindow`
-- is managed by `:pedit` and friends, and `scroll` is auto-sized from the
-- window height. Capturing any of them would latch a Diffview or runtime
-- value as the "user baseline" and leak it to unrelated reopens.
local WIN_ONLY_OPTS = {
  previewwindow = true,
  scroll = true,
  winfixbuf = true,
  winfixheight = true,
  winfixwidth = true,
}

-- Cached list of window-scoped options that Neovim persists in `b_wininfo`
-- (`w_onebuf_opt`), populated from `nvim_get_all_options_info()` so it adapts
-- to the running Neovim version.
---@type string[]
local TRACKABLE_WIN_OPTS = {}
do
  local ok, all_opts = pcall(api.nvim_get_all_options_info)
  if ok and type(all_opts) == "table" then
    for name, info in pairs(all_opts) do
      if type(info) == "table" and info.scope == "win" and not WIN_ONLY_OPTS[name] then
        TRACKABLE_WIN_OPTS[#TRACKABLE_WIN_OPTS + 1] = name
      end
    end
  end
  if #TRACKABLE_WIN_OPTS == 0 then
    logger:warn("Failed to enumerate window-local options for hook capture.")
  end
end

-- Neovim < 0.11's `win_free()` deletes any existing `wi_win == NULL` entry in
-- `b_wininfo` whenever it clears `wi_win` for a closing window across all
-- buffers, which can evict an earlier `writeback_baseline` entry and resurface
-- that window's old tainted `b_wininfo`. Re-stamp tracked buffers after window
-- closes on those versions.
local WIN_FREE_EVICTS_NULL_WININFO = vim.fn.has("nvim-0.11") == 0

-- Guards marking Diffview-initiated swaps and window closes so the external
-- `BufLeave` / `WinClosed` fallback autocmds skip transitions that Diffview
-- already repairs synchronously.
---@type table<integer, boolean>
local internal_swap = {}
---@type table<integer, boolean>
local internal_close = {}
-- Pending external `BufLeave` swaps (`{ [winid] = outgoing_bufnr }`), flushed
-- synchronously on `BufEnter` and via `vim.schedule` as a fallback.
---@type table<integer, integer>
local pending_leave = {}
-- Active pre-hook window-local option snapshots (`{ [winid] = ... }`) during
-- `diff_buf_win_enter` so synchronous buffer swaps or closes inside a hook
-- flush mutated baselines before `writeback_baseline` runs.
---@type table<integer, { bufnr: integer, snapshot: table<string, any> }>
local active_hook_snapshot = {}

local LSP_FOLD_AUGROUP_NAME = "diffview.window.lsp_fold"
local lsp_fold_augroup = api.nvim_create_augroup(LSP_FOLD_AUGROUP_NAME, { clear = true })
-- Live diff windows whose diff folding should be preserved when `LspAttach`
-- overrides `'foldmethod'` or `'foldexpr'`, keyed by Neovim window ID.
---@type table<integer, diffview.DiffFoldSpec>
local diff_fold_wins = {}
---@type integer?
local lsp_fold_autocmd_id = nil
---@type integer?
local fold_optionset_autocmd_id = nil
-- Per-window and per-buffer refcounts of active `LspAttach` repair cycles so
-- `OptionSet` suppression stays scoped to eligible targets and `Diff1Inline`
-- can capture pending `on_attach` folding writes before replacing window opts.
---@type table<integer, integer>
local win_attach_in_flight = {}
---@type table<integer, integer>
local buf_attach_in_flight = {}
-- Windows where `OptionSet` observed a non-matching diff/fold change outside
-- an active `LspAttach`, deferred one tick so a pre-registered `nested = true`
-- `LspAttach` callback can claim the window before unregistration runs.
---@type table<integer, boolean>
local pending_manual_override = {}

---Return the canonical full option name when `option` is window-scoped, or
---`nil` otherwise. Resolving aliases (e.g., `winhl` to `winhighlight`) keeps
---`Window.winopt_store` keys consistent across `File.winopts`,
---`Window:use_winopts`, and hook capture.
---@param option string
---@return string?
local function canonical_win_option(option)
  local ok, info = pcall(api.nvim_get_option_info2, option, {})
  if ok and info ~= nil and info.scope == "win" then
    return info.name
  end
  return nil
end

---@param winid integer
---@param option string
---@return any
local function get_win_local_opt(winid, option)
  return api.nvim_get_option_value(option, { scope = "local", win = winid })
end

---Snapshot all `b_wininfo`-persisted window-local options on `winid`.
---@param winid integer
---@return table<string, any>
local function snapshot_win_local_opts(winid)
  local snap = {}
  for _, option in ipairs(TRACKABLE_WIN_OPTS) do
    snap[option] = get_win_local_opt(winid, option)
  end
  return snap
end

---Diff `winid`'s current window-local options against `pre_hook_opts`,
---recording any newly mutated option's pre-hook baseline in
---`Window.winopt_store[bufnr]` and marking `bufnr` dirty.
---@param winid integer
---@param bufnr integer
---@param pre_hook_opts table<string, any>
---@return boolean changed
local function capture_hook_winopts(winid, bufnr, pre_hook_opts)
  local baseline = Window.winopt_store[bufnr]
  if not baseline then
    return false
  end
  local changed = false
  for option, prev_val in pairs(pre_hook_opts) do
    local cur_val = get_win_local_opt(winid, option)
    if cur_val ~= prev_val then
      changed = true
      if baseline[option] == nil then
        baseline[option] = prev_val
      end
    end
  end
  if changed then
    Window.mark_buf_dirty(bufnr)
  end
  return changed
end

---Flush any in-flight `diff_buf_win_enter` pre-hook snapshot for
---`(winid, bufnr)` before `winid` leaves `bufnr` or closes.
---@param winid integer
---@param bufnr integer
---@return boolean matched
local function capture_active_hook_for_win(winid, bufnr)
  local active = active_hook_snapshot[winid]
  if
    active
    and active.bufnr == bufnr
    and api.nvim_win_is_valid(winid)
    and api.nvim_win_get_buf(winid) == bufnr
  then
    capture_hook_winopts(winid, bufnr, active.snapshot)
    return true
  end
  return false
end

---Ensure `Window.winopt_store[bufnr]` and `Window._winopt_meta[bufnr]` exist
---and register the owning view (if any) so `Window.on_view_close` cleans them
---up deterministically.
---@param winid integer
---@param bufnr integer
---@return table<string, any> baseline
local function ensure_winopt_tracking(winid, bufnr)
  local baseline = Window.winopt_store[bufnr]
  if not baseline then
    baseline = {}
    Window.winopt_store[bufnr] = baseline
  end

  local meta = Window._winopt_meta[bufnr]
  if not meta then
    meta = { views = {}, dirty = false }
    Window._winopt_meta[bufnr] = meta
  end

  local view = lib.tabpage_to_view(api.nvim_win_get_tabpage(winid))
  if view then
    meta.views[view] = true
    view._tracked_local_bufs = view._tracked_local_bufs or {}
    view._tracked_local_bufs[bufnr] = true
  end

  return baseline
end

---True when `winid` belongs to a live, non-closing view's active layout.
---@param winid integer
---@return boolean
local function is_live_diff_win(winid)
  for _, view in ipairs(lib.views) do
    if not (view.closing and view.closing:check()) then
      local layout = view.cur_layout
      if layout then
        for _, win in ipairs(layout.windows) do
          if win.id == winid then
            return true
          end
        end
      end
    end
  end
  return false
end

---True when `bufnr` is currently displayed in a window of the current
---tabpage's active Diffview layout.
---@param bufnr integer
---@return boolean
local function is_buf_shown_in_active_view(bufnr)
  local view = lib.get_current_view()
  if not view or (view.closing and view.closing:check()) then
    return false
  end
  local layout = view.cur_layout
  if not layout then
    return false
  end
  for _, win in ipairs(layout.windows) do
    if win:is_valid() and api.nvim_win_get_buf(win.id) == bufnr then
      return true
    end
  end
  return false
end

---Write `bufnr`'s saved window-local baseline into its `b_wininfo` via a
---short-lived floating window so subsequent opens of `bufnr` outside Diffview
---inherit the user's pre-Diffview window options.
---@param bufnr integer
---@param force? boolean Bypass the `dirty` fast path.
local function writeback_baseline(bufnr, force)
  local baseline = Window.winopt_store[bufnr]
  if not baseline then
    return
  end
  local meta = Window._winopt_meta[bufnr]
  if not force and meta and not meta.dirty then
    return
  end
  if not api.nvim_buf_is_loaded(bufnr) then
    return
  end
  local ok, err = utils.no_win_event_call(function()
    local tmp = utils.temp_win(bufnr)
    for option, value in pairs(baseline) do
      local set_ok, set_err =
        pcall(api.nvim_set_option_value, option, value, { scope = "local", win = tmp })
      if not set_ok then
        logger:warn(fmt("Failed to restore winopt '%s' for buffer %d: %s", option, bufnr, set_err))
      end
    end
    api.nvim_win_close(tmp, true)
  end)
  if ok then
    if meta then
      meta.dirty = false
    end
  else
    logger:warn(fmt("Failed to restore winopts for buffer %d: %s", bufnr, err))
  end
end

local sync_lsp_fold_autocmd

---@param winid integer
local function clear_diff_fold_winid(winid)
  pending_manual_override[winid] = nil
  local spec = diff_fold_wins[winid]
  if not spec then
    return
  end
  diff_fold_wins[winid] = nil
  if spec.win._diff_fold_winid == winid then
    spec.win._diff_fold_winid = nil
  end
end

---@param winid integer
---@param spec diffview.DiffFoldSpec
---@param bufnr integer
---@param attached_buf integer
---@param pending_writeback table<integer, boolean>
local function restore_window_diff_fold(winid, spec, bufnr, attached_buf, pending_writeback)
  local cur_fm = get_win_local_opt(winid, "foldmethod")
  local cur_fe = get_win_local_opt(winid, "foldexpr")
  local baseline = bufnr == attached_buf and Window.winopt_store[bufnr] or nil
  local baseline_updated = false
  local dirty = false

  if spec.foldmethod == "diff" then
    if not get_win_local_opt(winid, "diff") then
      return
    end
    if cur_fm == "expr" then
      if baseline then
        baseline.foldmethod = cur_fm
        baseline_updated = true
      end
      if cur_fe ~= spec.last_foldexpr then
        if baseline then
          baseline.foldexpr = cur_fe
          baseline_updated = true
        end
        spec.last_foldexpr = cur_fe
      end
      api.nvim_set_option_value("foldmethod", "diff", { scope = "local", win = winid })
      dirty = true
    elseif cur_fm == "diff" and cur_fe ~= spec.last_foldexpr then
      -- User's `LspAttach` updated only `'foldexpr'` (e.g., when global
      -- `'foldmethod'` is already `"expr"`, as in `:h vim.lsp.foldexpr()`).
      if baseline then
        baseline.foldexpr = cur_fe
        baseline_updated = true
      end
      spec.last_foldexpr = cur_fe
      dirty = true
    end
  elseif spec.foldmethod == "expr" and spec.foldexpr then
    if cur_fm == "expr" and cur_fe ~= spec.foldexpr then
      if baseline then
        baseline.foldmethod = cur_fm
        baseline.foldexpr = cur_fe
        baseline_updated = true
      end
      api.nvim_set_option_value("foldexpr", spec.foldexpr, { scope = "local", win = winid })
      dirty = true
    end
  end

  if dirty or baseline_updated then
    pending_manual_override[winid] = nil
    Window.mark_buf_dirty(bufnr)
    if baseline_updated then
      pending_writeback[bufnr] = true
    end
  end
end

---@param pending_writeback table<integer, boolean>
local function flush_inactive_fold_writebacks(pending_writeback)
  for bufnr in pairs(pending_writeback) do
    if not is_buf_shown_in_active_view(bufnr) then
      pending_writeback[bufnr] = nil
      writeback_baseline(bufnr)
    end
  end
end

---@param bufnr integer
---@param tabpage integer
---@return boolean
local function is_buf_displayed_in_tab(bufnr, tabpage)
  if not api.nvim_tabpage_is_valid(tabpage) then
    return false
  end
  for _, winid in ipairs(api.nvim_tabpage_list_wins(tabpage)) do
    if api.nvim_win_is_valid(winid) and api.nvim_win_get_buf(winid) == bufnr then
      return true
    end
  end
  return false
end

---@param winid integer
---@param spec diffview.DiffFoldSpec
---@return boolean
local function window_mismatches_diff_fold(winid, spec)
  if spec.foldmethod == "diff" then
    return not get_win_local_opt(winid, "diff") or get_win_local_opt(winid, "foldmethod") ~= "diff"
  end
  if spec.foldmethod == "expr" and spec.foldexpr then
    return get_win_local_opt(winid, "foldmethod") ~= "expr"
      or get_win_local_opt(winid, "foldexpr") ~= spec.foldexpr
  end
  return false
end

---@param attached_buf integer
---@param curwin integer
---@return integer[]
local function collect_eligible_winids(attached_buf, curwin)
  local curwin_tab = api.nvim_win_is_valid(curwin) and api.nvim_win_get_tabpage(curwin) or nil
  local curwin_shares_tab = curwin_tab ~= nil and is_buf_displayed_in_tab(attached_buf, curwin_tab)
  local eligible = {}
  for winid, spec in pairs(diff_fold_wins) do
    if api.nvim_win_is_valid(winid) and spec.win:is_file_open() then
      local bufnr = api.nvim_win_get_buf(winid)
      if bufnr == attached_buf or (winid == curwin and curwin_shares_tab) then
        eligible[#eligible + 1] = winid
      end
    end
  end
  return eligible
end

---@param attached_buf integer
---@param winids integer[]
local function dec_attach_in_flight(attached_buf, winids)
  local bn = (buf_attach_in_flight[attached_buf] or 1) - 1
  buf_attach_in_flight[attached_buf] = bn > 0 and bn or nil
  for _, winid in ipairs(winids) do
    local wn = (win_attach_in_flight[winid] or 1) - 1
    win_attach_in_flight[winid] = wn > 0 and wn or nil
  end
end

---@param attached_buf integer
---@param curwin integer
---@param pending_writeback table<integer, boolean>
local function preserve_diff_folds(attached_buf, curwin, pending_writeback)
  local curwin_tab = api.nvim_win_is_valid(curwin) and api.nvim_win_get_tabpage(curwin) or nil
  local curwin_shares_tab = curwin_tab ~= nil and is_buf_displayed_in_tab(attached_buf, curwin_tab)
  local stale_winids = nil
  for winid, spec in pairs(diff_fold_wins) do
    if not api.nvim_win_is_valid(winid) then
      stale_winids = stale_winids or {}
      stale_winids[#stale_winids + 1] = winid
    elseif spec.win:is_file_open() then
      local bufnr = api.nvim_win_get_buf(winid)
      if bufnr == attached_buf or (winid == curwin and curwin_shares_tab) then
        restore_window_diff_fold(winid, spec, bufnr, attached_buf, pending_writeback)
      end
    end
  end
  if stale_winids then
    for _, winid in ipairs(stale_winids) do
      clear_diff_fold_winid(winid)
    end
    sync_lsp_fold_autocmd()
  end
end

---Keep a single shared `LspAttach` guard (and manual `OptionSet` detector)
---active while at least one diff window expects diff folding, and remove them
---once none remain.
sync_lsp_fold_autocmd = function()
  if next(diff_fold_wins) ~= nil then
    if not lsp_fold_autocmd_id then
      lsp_fold_autocmd_id = api.nvim_create_autocmd("LspAttach", {
        group = lsp_fold_augroup,
        callback = function(ev)
          local attached_buf = ev.buf
          local curwin = api.nvim_get_current_win()
          local eligible_winids = collect_eligible_winids(attached_buf, curwin)
          local pending_writeback = {}

          buf_attach_in_flight[attached_buf] = (buf_attach_in_flight[attached_buf] or 0) + 1
          for _, winid in ipairs(eligible_winids) do
            pending_manual_override[winid] = nil
            win_attach_in_flight[winid] = (win_attach_in_flight[winid] or 0) + 1
          end

          -- Run immediately to repair synchronous `LspAttach` handlers that ran
          -- before ours, then on two scheduled turns to catch later `LspAttach`
          -- handlers, client `on_attach` callbacks (which Neovim runs after
          -- `LspAttach`), and `vim.schedule` / `vim.schedule_wrap` wrappers.
          local ok, err = pcall(preserve_diff_folds, attached_buf, curwin, pending_writeback)
          local outer_ok = pcall(vim.schedule, function()
            local ok1, err1 = pcall(function()
              preserve_diff_folds(attached_buf, curwin, pending_writeback)
              flush_inactive_fold_writebacks(pending_writeback)
            end)
            local inner_ok = pcall(vim.schedule, function()
              local ok2, err2 = pcall(function()
                preserve_diff_folds(attached_buf, curwin, pending_writeback)
                flush_inactive_fold_writebacks(pending_writeback)
              end)
              dec_attach_in_flight(attached_buf, eligible_winids)
              if not ok2 then
                logger:warn(fmt("Failed to preserve diff folds on LspAttach: %s", err2))
              end
            end)
            if not inner_ok then
              dec_attach_in_flight(attached_buf, eligible_winids)
            end
            if not ok1 then
              logger:warn(fmt("Failed to preserve diff folds on LspAttach: %s", err1))
            end
          end)
          if not outer_ok then
            dec_attach_in_flight(attached_buf, eligible_winids)
          end
          if not ok then
            logger:warn(fmt("Failed to preserve diff folds on LspAttach: %s", err))
          end
        end,
      })
      fold_optionset_autocmd_id = api.nvim_create_autocmd("OptionSet", {
        group = lsp_fold_augroup,
        pattern = { "diff", "foldmethod", "foldexpr" },
        callback = function()
          local winid = api.nvim_get_current_win()
          if (win_attach_in_flight[winid] or 0) > 0 then
            return
          end
          local spec = diff_fold_wins[winid]
          if not spec or not api.nvim_win_is_valid(winid) then
            return
          end
          if not window_mismatches_diff_fold(winid, spec) or pending_manual_override[winid] then
            return
          end
          -- Defer unregistration by one tick so a pre-registered `nested = true`
          -- `LspAttach` callback can claim this window before it is cleared.
          pending_manual_override[winid] = true
          vim.schedule(function()
            if not pending_manual_override[winid] then
              return
            end
            pending_manual_override[winid] = nil
            if (win_attach_in_flight[winid] or 0) > 0 then
              return
            end
            local cur_spec = diff_fold_wins[winid]
            if not cur_spec or not api.nvim_win_is_valid(winid) then
              return
            end
            if window_mismatches_diff_fold(winid, cur_spec) then
              clear_diff_fold_winid(winid)
              sync_lsp_fold_autocmd()
            end
          end)
        end,
      })
    end
  else
    if lsp_fold_autocmd_id then
      pcall(api.nvim_del_autocmd, lsp_fold_autocmd_id)
      lsp_fold_autocmd_id = nil
    end
    if fold_optionset_autocmd_id then
      pcall(api.nvim_del_autocmd, fold_optionset_autocmd_id)
      fold_optionset_autocmd_id = nil
    end
  end
end

---Flush a pending external `BufLeave` repair for `winid` once `winid` has
---finished switching away from its outgoing tracked LOCAL buffer.
---@param winid integer
local function flush_pending_leave(winid)
  local bufnr = pending_leave[winid]
  if not bufnr then
    return
  end
  pending_leave[winid] = nil
  if api.nvim_win_is_valid(winid) and api.nvim_win_get_buf(winid) == bufnr then
    return
  end
  local spec = diff_fold_wins[winid]
  if spec and not spec.win:is_file_open() then
    clear_diff_fold_winid(winid)
    sync_lsp_fold_autocmd()
  end
  if Window.winopt_store[bufnr] then
    writeback_baseline(bufnr, true)
  end
end

---Swap `winid` to `new_bufnr` through `utils.set_win_buf` and synchronously
---repair the outgoing tracked LOCAL buffer's `b_wininfo` after Neovim's swap
---snapshot completes.
---@param winid integer
---@param new_bufnr integer
---@return boolean ok
---@return string? err
---@return boolean recovered
local function swap_win_buf(winid, new_bufnr)
  local old_bufnr = api.nvim_win_is_valid(winid) and api.nvim_win_get_buf(winid) or nil
  if old_bufnr then
    capture_active_hook_for_win(winid, old_bufnr)
  end
  internal_swap[winid] = true
  pending_leave[winid] = nil
  local call_ok, set_ok, set_err, recovered = pcall(utils.set_win_buf, winid, new_bufnr)
  internal_swap[winid] = nil
  if not call_ok then
    error(set_ok)
  end
  if set_ok and old_bufnr and old_bufnr ~= new_bufnr and Window.winopt_store[old_bufnr] then
    writeback_baseline(old_bufnr, true)
  end
  return set_ok, set_err, recovered
end

---Load `File.NULL_FILE` into `winid` and synchronously repair any outgoing
---tracked LOCAL buffer's `b_wininfo`.
---@param winid integer
local function swap_to_null_buf(winid)
  local old_bufnr = api.nvim_win_is_valid(winid) and api.nvim_win_get_buf(winid) or nil
  if old_bufnr then
    capture_active_hook_for_win(winid, old_bufnr)
  end
  internal_swap[winid] = true
  pending_leave[winid] = nil
  local ok, err = pcall(File.load_null_buffer, winid)
  internal_swap[winid] = nil
  if not ok then
    error(err)
  end
  if old_bufnr and old_bufnr ~= File.NULL_FILE.bufnr and Window.winopt_store[old_bufnr] then
    writeback_baseline(old_bufnr, true)
  end
end

---Merge two winopt tables using canonical window option names so short aliases
---and full names (e.g., `winhl` and `winhighlight`) do not coexist and collide
---during `pairs()` iteration in `apply_file_winopts`.
---@param base? table<string, any>
---@param overrides? table<string, any>
---@return table<string, any>
function Window.merge_winopts(base, overrides)
  local merged = {}
  if base then
    for k, v in pairs(base) do
      merged[canonical_win_option(k) or k] = v
    end
  end
  if overrides then
    for k, v in pairs(overrides) do
      merged[canonical_win_option(k) or k] = v
    end
  end
  return merged
end

---Mark `bufnr` as having Diffview window-local options applied so the next
---leave or close repairs its `b_wininfo`.
---@param bufnr integer?
function Window.mark_buf_dirty(bufnr)
  local meta = bufnr and Window._winopt_meta[bufnr]
  if meta then
    meta.dirty = true
  end
end

---Mark every tracked LOCAL buffer currently displayed in `view.cur_layout` as
---dirty because leaving or closing the tabpage re-snapshots those windows into
---`b_wininfo`.
---@param view View
function Window.mark_view_active_bufs_dirty(view)
  local layout = view.cur_layout
  if not layout then
    return
  end
  for _, win in ipairs(layout.windows) do
    if win:is_valid() then
      local bufnr = api.nvim_win_get_buf(win.id)
      capture_active_hook_for_win(win.id, bufnr)
      local meta = Window._winopt_meta[bufnr]
      if meta then
        meta.dirty = true
      end
    end
  end
end

---Repair `b_wininfo` for any active or dirty LOCAL buffers owned by `view`
---when the user leaves `view`'s tabpage.
---@param view View
function Window.on_view_tab_leave(view)
  Window.mark_view_active_bufs_dirty(view)
  if not view._tracked_local_bufs then
    return
  end
  for bufnr in pairs(view._tracked_local_bufs) do
    writeback_baseline(bufnr)
  end
end

---@param view View?
local function mark_view_tracked_bufs_dirty(view)
  if not (view and view._tracked_local_bufs) then
    return
  end
  for bufnr in pairs(view._tracked_local_bufs) do
    Window.mark_buf_dirty(bufnr)
  end
end

---Repair remaining dirty LOCAL buffers and release `view`'s ownership of all
---baselines it tracked. Called by `View:close()` after its tabpage has closed.
---@param view View
function Window.on_view_close(view)
  if not view._tracked_local_bufs then
    return
  end
  for bufnr in pairs(view._tracked_local_bufs) do
    local meta = Window._winopt_meta[bufnr]
    if meta then
      meta.views[view] = nil
      if
        meta.dirty or (WIN_FREE_EVICTS_NULL_WININFO and not is_buf_shown_in_active_view(bufnr))
      then
        writeback_baseline(bufnr, true)
      end
      if not next(meta.views) then
        Window.winopt_store[bufnr] = nil
        Window._winopt_meta[bufnr] = nil
      end
    end
  end
  view._tracked_local_bufs = {}
end

-- Module-level fallback autocmds for user actions outside Diffview's own
-- methods: raw `gf` / `:edit` inside a diff pane (`winfixbuf = false`), raw
-- `:close` on a single diff pane, and buffer wipeout cleanup.
do
  local augroup = api.nvim_create_augroup("diffview.window.winopts", { clear = true })

  api.nvim_create_autocmd("BufLeave", {
    group = augroup,
    callback = function(ev)
      if not Window.winopt_store[ev.buf] then
        return
      end
      local winid = api.nvim_get_current_win()
      local had_active_hook = capture_active_hook_for_win(winid, ev.buf)
      if internal_swap[winid] or (not had_active_hook and not is_live_diff_win(winid)) then
        return
      end
      pending_leave[winid] = ev.buf
      vim.schedule(function()
        flush_pending_leave(winid)
      end)
    end,
  })

  api.nvim_create_autocmd("BufEnter", {
    group = augroup,
    callback = function()
      local winid = api.nvim_get_current_win()
      if pending_leave[winid] then
        flush_pending_leave(winid)
      end
    end,
  })

  api.nvim_create_autocmd("WinClosed", {
    group = augroup,
    callback = function(ev)
      local closed = tonumber(ev.match)
      if not closed then
        return
      end
      pending_leave[closed] = nil
      pending_manual_override[closed] = nil
      win_attach_in_flight[closed] = nil
      if diff_fold_wins[closed] then
        clear_diff_fold_winid(closed)
        sync_lsp_fold_autocmd()
      end
      if not api.nvim_win_is_valid(closed) then
        return
      end
      local bufnr = api.nvim_win_get_buf(closed)
      local had_active_hook = capture_active_hook_for_win(closed, bufnr)
      if internal_close[closed] or (not had_active_hook and not is_live_diff_win(closed)) then
        return
      end
      if WIN_FREE_EVICTS_NULL_WININFO then
        mark_view_tracked_bufs_dirty(lib.tabpage_to_view(api.nvim_win_get_tabpage(closed)))
      end
      if not Window.winopt_store[bufnr] then
        return
      end
      Window.mark_buf_dirty(bufnr)
      -- `WinClosed` fires before `close_buffer` snapshots `w_onebuf_opt` into
      -- `b_wininfo`; defer the writeback until `win_close` finishes.
      vim.schedule(function()
        if Window.winopt_store[bufnr] and not is_buf_shown_in_active_view(bufnr) then
          writeback_baseline(bufnr)
        end
      end)
    end,
  })

  api.nvim_create_autocmd("BufWipeout", {
    group = augroup,
    callback = function(ev)
      local bufnr = ev.buf
      local meta = Window._winopt_meta[bufnr]
      if meta then
        for view in pairs(meta.views) do
          if view._tracked_local_bufs then
            view._tracked_local_bufs[bufnr] = nil
          end
        end
        Window._winopt_meta[bufnr] = nil
      end
      Window.winopt_store[bufnr] = nil
      buf_attach_in_flight[bufnr] = nil
    end,
  })
end

---@class Window.init.opt
---@field id integer
---@field file vcs.File
---@field parent Layout

---@param opt Window.init.opt
function Window:init(opt)
  self.id = opt.id
  self.file = opt.file
  self.parent = opt.parent
  self.emitter = EventEmitter()

  self.emitter:on("post_open", utils.bind(self.post_open, self))
end

function Window:destroy()
  self:cancel_open()
  self:close(true)
end

function Window:clone()
  return Window({ file = self.file })
end

---@return boolean
function Window:is_valid()
  return self.id and api.nvim_win_is_valid(self.id)
end

---@return boolean
function Window:is_file_open()
  return self:is_valid()
    and self.file
    and self.file:is_valid()
    and api.nvim_win_get_buf(self.id) == self.file.bufnr
end

---@param force? boolean
function Window:close(force)
  if self:is_valid() then
    local winid = self.id
    local old_bufnr = api.nvim_win_get_buf(winid)
    capture_active_hook_for_win(winid, old_bufnr)
    local view = WIN_FREE_EVICTS_NULL_WININFO
        and lib.tabpage_to_view(api.nvim_win_get_tabpage(winid))
      or nil
    self:set_diff_fold(nil)
    internal_close[winid] = true
    pending_leave[winid] = nil
    local ok, err = pcall(api.nvim_win_close, winid, not not force)
    internal_close[winid] = nil
    if not ok then
      error(err)
    end
    self:set_id(nil)
    if WIN_FREE_EVICTS_NULL_WININFO then
      mark_view_tracked_bufs_dirty(view)
    end
    if Window.winopt_store[old_bufnr] and not is_buf_shown_in_active_view(old_bufnr) then
      writeback_baseline(old_bufnr, true)
    end
  end
end

function Window:focus()
  if self:is_valid() then
    api.nvim_set_current_win(self.id)
  end
end

function Window:is_focused()
  return self:is_valid() and api.nvim_get_current_win() == self.id
end

function Window:post_open() end

---@param self Window
---@param callback fun(ok: boolean)
Window.load_file = async.wrap(function(self, callback)
  assert(self.file)

  if self.file:is_valid() then
    return callback(true)
  end

  -- Skip loading if the file has been deactivated (e.g., user navigated
  -- away). This avoids queueing unnecessary git jobs during rapid
  -- navigation.
  if not self.file.active then
    return callback(false)
  end

  local ok, err = pawait(self.file.create_buffer, self.file)

  if ok and not self.file:is_valid() then
    -- The buffer may have been destroyed during the await.
    ok = false
    err = "The file buffer is invalid!"
  end

  if not ok then
    -- Suppress error messages for cancelled buffer creation (e.g., user
    -- navigated away during async loading).
    if err and type(err) == "string" and err:find(File.CANCELLED, 1, true) then
      logger:debug("Buffer creation cancelled for: " .. self.file.path)
    else
      logger:error(err)
      utils.err(fmt("Failed to create diff buffer: '%s:%s'", self.file.rev, self.file.path), true)
    end
  end

  callback(ok)
end)

---@private
function Window:open_fallback()
  self.emitter:emit("pre_open")

  self:set_diff_fold(nil)
  swap_to_null_buf(self.id)
  self:apply_null_winopts()
  vim.wo[self.id].winfixbuf = config.get_config().view.winfixbuf

  if self:show_winbar_info() then
    api.nvim_set_option_value("winbar", self.file.winbar, { scope = "local", win = self.id })
  end

  self.emitter:emit("post_open")
end

---Cancel any in-flight `open_file` on this window.
function Window:cancel_open()
  self._open_gen = (self._open_gen or 0) + 1
end

---@param self Window
---@param is_cancelled? fun(): boolean
Window.open_file = async.void(function(self, is_cancelled)
  ---@diagnostic disable: invisible
  assert(self.file)

  local gen = (self._open_gen or 0) + 1
  self._open_gen = gen
  local function cancelled()
    return self._open_gen ~= gen or (is_cancelled ~= nil and is_cancelled())
  end

  if not self:is_valid() or cancelled() then
    return
  end

  if not self.file:is_valid() then
    -- Skip the load entirely if the file was already deactivated by the
    -- time we got here: the user has navigated past this target, so a
    -- fresh `git show` would be wasted work. Once the load is in flight,
    -- `create_buffer` raises `CANCELLED` on its own active checks, which
    -- surfaces as `ok = false` below.
    if not self.file.active then
      return
    end
    local ok = await(self:load_file())
    await(async.scheduler())

    -- Ensure validity and cancellation state after await.
    if not self:is_valid() or cancelled() then
      return
    end

    if not ok then
      self:open_fallback()
      return
    end
  end

  -- The file is loaded; display it regardless of `self.file.active`.
  -- `Layout.open_files` yields on `async.scheduler()` between its load
  -- loop and its open loop, and a rapid navigation in that gap can
  -- deactivate the file. Bailing here on `active=false` used to leave
  -- the window holding the prior `open_null` placeholder while
  -- `file.loaded=true` claimed the buffer was ready. The buffer is already
  -- populated, so setting it in the window is cheap; the next worker
  -- iteration replaces it with the user's actual target.

  self.emitter:emit("pre_open")

  -- Disable context plugins BEFORE the buffer enters the window.
  -- This must happen before BufWinEnter fires, when context plugins decide to show.
  -- Save original state for restoration later (only for LOCAL files that we'll restore).
  if not self.file._context_state_saved then
    self.file._orig_ts_context_disable = vim.b[self.file.bufnr].ts_context_disable
    self.file._orig_context_enabled = vim.b[self.file.bufnr].context_enabled
    self.file._context_state_saved = true
  end
  vim.b[self.file.bufnr].ts_context_disable = true -- nvim-treesitter-context
  vim.b[self.file.bufnr].context_enabled = false -- context.vim

  local conf = config.get_config()
  self:set_diff_fold(nil)
  local set_buf_ok, set_buf_err, recovered = swap_win_buf(self.id, self.file.bufnr)
  if recovered and not Window._set_buf_warned then
    Window._set_buf_warned = true
    utils.warn(
      "An external autocommand failed while opening a Diffview buffer. "
        .. "Diffview retried without window events.",
      true
    )
  end

  if recovered then
    logger:warn(set_buf_err)
  end

  if not set_buf_ok then
    logger:error(set_buf_err)
    self:open_fallback()
    return
  end

  -- On the content side of an added/deleted file `foldmethod=diff`
  -- produces no folds; leave the buffer's own folding alone. See #299.
  local solo_content_side = self:_paired_side_is_null()

  -- Apply the configured foldlevel before `_save_winopts` so the saved
  -- value covers the key we're about to override. Scope this to diff
  -- buffers (where `diff` is not explicitly false), matching the
  -- documented purpose of `view.foldlevel`; non-diff layouts like
  -- `diff1_raw` opt out via `diff = false` and supply their own
  -- foldlevel via the layout winopts.
  if self.file.winopts and self.file.winopts.diff ~= false and not solo_content_side then
    self.file.winopts.foldlevel = conf.view.foldlevel
  end

  if self.file.rev.type == RevType.LOCAL then
    self:_save_winopts({ skip_fold = solo_content_side })
  end

  if self:is_nulled() then
    self:apply_null_winopts()
  else
    self:apply_file_winopts({ skip_fold = solo_content_side })
    if
      not solo_content_side
      and get_win_local_opt(self.id, "diff")
      and get_win_local_opt(self.id, "foldmethod") == "diff"
    then
      self:set_diff_fold({ foldmethod = "diff" })
    end
  end

  -- `winfixbuf` is a policy on the diff window, not part of the buffer's
  -- restored winopts, so apply it after `apply_*_winopts` and let the
  -- window's teardown carry it off. Internal buffer swaps go through
  -- `utils.set_win_buf`, which bypasses this guard.
  vim.wo[self.id].winfixbuf = conf.view.winfixbuf

  local view = lib.get_current_view()
  local view_conf

  if self.file.kind == "conflicting" then
    view_conf = conf.view.merge_tool
  elseif view and FileHistoryView.__get():ancestorof(view) then
    view_conf = conf.view.file_history
  else
    view_conf = conf.view.default
  end

  self.file:attach_buffer(false, {
    keymaps = config.get_layout_keymaps(self.parent),
    disable_diagnostics = view_conf.disable_diagnostics,
    disable_codelens = view_conf.disable_codelens,
    saved_keymaps = {},
  })

  if self:show_winbar_info() then
    api.nvim_set_option_value("winbar", self.file.winbar, { scope = "local", win = self.id })
  end

  self.emitter:emit("post_open")

  local pre_hook_diff = self:is_valid() and get_win_local_opt(self.id, "diff") or nil
  local pre_hook_fm = self:is_valid() and get_win_local_opt(self.id, "foldmethod") or nil
  local pre_hook_fe = self:is_valid() and get_win_local_opt(self.id, "foldexpr") or nil

  self:_emit_diff_buf_win_enter()

  -- Honour any `diff_buf_win_enter` hook that explicitly disabled diff mode or
  -- changed `'foldmethod'` away from `"diff"`, without mistaking an earlier
  -- `BufReadPost` -> `LspAttach` / `on_attach` write (awaiting its scheduled
  -- repair) for a hook override.
  if self._diff_fold_winid then
    if not self:is_valid() then
      self:set_diff_fold(nil)
    else
      local post_hook_diff = get_win_local_opt(self.id, "diff")
      local post_hook_fm = get_win_local_opt(self.id, "foldmethod")
      local post_hook_fe = get_win_local_opt(self.id, "foldexpr")
      local hook_disabled_diff = pre_hook_diff ~= post_hook_diff and not post_hook_diff
      local hook_changed_fm = pre_hook_fm ~= post_hook_fm and post_hook_fm ~= "diff"
      if hook_disabled_diff or hook_changed_fm then
        self:set_diff_fold(nil)
      elseif post_hook_fe ~= pre_hook_fe then
        local spec = diff_fold_wins[self.id]
        if spec then
          spec.last_foldexpr = post_hook_fe
        end
      end
    end
  end
  ---@diagnostic enable: invisible
end)

---Emit `diff_buf_win_enter` (and any synchronous `diff_buf_read` / `User`
---autocmds it triggers) while capturing arbitrary window-local option
---mutations on `LOCAL` buffers into `Window.winopt_store` so they are
---restored when the buffer leaves Diffview instead of leaking into `b_wininfo`.
---@private
function Window:_emit_diff_buf_win_enter()
  local winid = self.id
  local bufnr = self.file.bufnr
  ---@type { bufnr: integer, snapshot: table<string, any> }?
  local active
  if
    bufnr
    and self:is_valid()
    and self.file.rev.type == RevType.LOCAL
    and not self:is_nulled()
    and Window.winopt_store[bufnr] ~= nil
  then
    active = { bufnr = bufnr, snapshot = snapshot_win_local_opts(winid) }
  end
  local prev_active = active and active_hook_snapshot[winid] or nil
  if active then
    active_hook_snapshot[winid] = active
  end

  local ok, err = pcall(api.nvim_win_call, winid, function()
    DiffviewGlobal.emitter:emit("diff_buf_win_enter", bufnr, winid, self:diff_buf_ctx())
  end)

  if active then
    active_hook_snapshot[winid] = prev_active
    local tracked_bufnr = active.bufnr
    if api.nvim_win_is_valid(winid) and api.nvim_win_get_buf(winid) == tracked_bufnr then
      capture_hook_winopts(winid, tracked_bufnr, active.snapshot)
    else
      -- The hook left `tracked_bufnr` or closed `winid` (including under
      -- `:noautocmd` or after an earlier leave-and-return), so the live
      -- `BufLeave` / `WinClosed` capture may have missed some mutations.
      -- Read `tracked_bufnr`'s current `b_wininfo` via a short-lived
      -- floating window (Neovim updates `b_wininfo` synchronously on
      -- buffer switch and window close, including under `:noautocmd`)
      -- and diff it against the pre-hook snapshot to record only options
      -- the hook actually mutated.
      if api.nvim_buf_is_loaded(tracked_bufnr) then
        local baseline = Window.winopt_store[tracked_bufnr]
        if baseline then
          pcall(utils.no_win_event_call, function()
            local tmp = utils.temp_win(tracked_bufnr)
            local changed = false
            for option, prev_val in pairs(active.snapshot) do
              if get_win_local_opt(tmp, option) ~= prev_val then
                changed = true
                if baseline[option] == nil then
                  baseline[option] = prev_val
                end
              end
            end
            if changed then
              Window.mark_buf_dirty(tracked_bufnr)
            end
            if api.nvim_win_is_valid(tmp) then
              api.nvim_win_close(tmp, true)
            end
          end)
        end
      end
      writeback_baseline(tracked_bufnr, true)
    end
  end

  if not ok then
    error(err, 0)
  end
end

---@return boolean
function Window:show_winbar_info()
  if self.file and self.file.winbar then
    local conf = config.get_config()
    local view = lib.get_current_view()

    if self.file.kind == "conflicting" then
      return conf.view.merge_tool.winbar_info
    else
      if view and view.class == FileHistoryView.__get() then
        return conf.view.file_history.winbar_info
      else
        return conf.view.default.winbar_info
      end
    end
  end

  return false
end

---Describe the diff buffer shown in this window, for the `diff_buf_read` and
---`diff_buf_win_enter` hooks and their `User` autocmds.
---@return DiffviewDiffBufCtx
function Window:diff_buf_ctx()
  local file = self.file
  local rev = file.rev
  -- Views without a VCS (`NullAdapter`) have no adapter name and no repository
  -- root; their file paths are absolute.
  local adapter = file.adapter.config_key

  return {
    symbol = file.symbol,
    layout_name = self.parent.name,
    rev = {
      type = RevType[rev.type],
      commit = rev.commit,
      stage = rev.stage,
      tracks_head = rev.track_head,
    },
    path = file.path,
    toplevel = adapter and file.adapter.ctx.toplevel,
    adapter = adapter,
  }
end

function Window:is_nulled()
  return self:is_valid() and api.nvim_win_get_buf(self.id) == File.NULL_FILE.bufnr
end

function Window:open_null()
  self:cancel_open()
  self:set_diff_fold(nil)
  if self:is_valid() then
    self.emitter:emit("pre_open")
    swap_to_null_buf(self.id)
  end
end

function Window:detach_file()
  if self.file then
    -- Restore context plugin state for local files.
    if self.file._context_state_saved and self.file:is_valid() then
      vim.b[self.file.bufnr].ts_context_disable = self.file._orig_ts_context_disable
      vim.b[self.file.bufnr].context_enabled = self.file._orig_context_enabled
    end

    if self.file:is_valid() then
      self.file:detach_buffer()
    end
  end
end

---@param opt? { skip_fold?: boolean }
function Window:_save_winopts(opt)
  -- Deleted or binary LOCAL files share `File.NULL_FILE.bufnr`; skip saving
  -- per-file baselines against the shared null buffer.
  if not self:is_valid() or self:is_nulled() then
    return
  end
  local bufnr = assert(self.file.bufnr)
  local skip_fold = opt and opt.skip_fold or false

  local baseline = ensure_winopt_tracking(self.id, bufnr)

  if self.file.winopts then
    for option in pairs(self.file.winopts) do
      local canon = canonical_win_option(option)
      if
        canon
        and not WIN_ONLY_OPTS[canon]
        and baseline[canon] == nil
        and not (skip_fold and FOLD_OPTS[canon])
      then
        baseline[canon] = get_win_local_opt(self.id, canon)
      end
    end
  end

  -- Save `foldexpr` alongside `foldmethod` (for `diff1_inline`) and local
  -- `winbar` (set by `Window:open_file`) so both restore faithfully instead of
  -- leaking or clobbering user settings.
  if not skip_fold and baseline.foldexpr == nil then
    baseline.foldexpr = get_win_local_opt(self.id, "foldexpr")
  end
  if baseline.winbar == nil then
    baseline.winbar = get_win_local_opt(self.id, "winbar")
  end
end

function Window:_restore_winopts()
  local bufnr = self.file and self.file.bufnr
  if not bufnr or not Window.winopt_store[bufnr] then
    return
  end
  writeback_baseline(bufnr, is_buf_shown_in_active_view(bufnr))
end

---@param opt? { skip_fold?: boolean }
function Window:apply_file_winopts(opt)
  assert(self.file)
  if not self.file.winopts then
    return
  end

  local skip_fold = opt and opt.skip_fold or false
  local filtered = {}
  for k, v in pairs(self.file.winopts) do
    local canon = canonical_win_option(k)
    if canon and not (skip_fold and FOLD_OPTS[canon]) then
      filtered[k] = v
    end
  end
  utils.set_local(self.id, filtered)
  Window.mark_buf_dirty(self.file.bufnr)
end

---True when a sibling window in the parent layout is nulled: the
---content side of an added/deleted file.
---@return boolean
function Window:_paired_side_is_null()
  local windows = self.parent and self.parent.windows
  if not windows then
    return false
  end

  for _, other in ipairs(windows) do
    if other ~= self and other.file and other.file.nulled then
      return true
    end
  end

  return false
end

function Window:apply_null_winopts()
  if File.NULL_FILE.winopts then
    utils.set_local(self.id, File.NULL_FILE.winopts)
  end

  local file_winhl = utils.tbl_access(self, "file.winopts.winhighlight")
    or utils.tbl_access(self, "file.winopts.winhl")
  if file_winhl then
    utils.set_local(self.id, { winhl = file_winhl })
  end
end

---Use the given map of local options. On `LOCAL` buffers, `b_wininfo`-persisted
---options are saved and restored when the buffer leaves Diffview.
---@param opts WindowOptions
function Window:use_winopts(opts)
  if not self:is_file_open() then
    self.emitter:once("post_open", utils.bind(self.use_winopts, self, opts))
    return
  end

  local bufnr = assert(self.file.bufnr)
  local track = self.file.rev.type == RevType.LOCAL and not self:is_nulled()
  local baseline
  local tracked_changed = false
  local diff_fold_changed = false
  self.file.winopts = self.file.winopts or {}

  -- When called from inside a `diff_buf_win_enter` hook that first wrote
  -- some options directly, flush the in-flight hook snapshot so direct
  -- writes contribute their pre-hook baselines instead of the mutated
  -- current values being latched as baselines below.
  if track then
    capture_active_hook_for_win(self.id, bufnr)
  end

  api.nvim_win_call(self.id, function()
    for option, v in pairs(opts) do
      local canon = canonical_win_option(option)
      if canon then
        if canon == "diff" or canon == "foldmethod" or canon == "foldexpr" then
          diff_fold_changed = true
        end

        if track and not WIN_ONLY_OPTS[canon] then
          if not baseline then
            baseline = ensure_winopt_tracking(self.id, bufnr)
          end
          if baseline[canon] == nil then
            baseline[canon] = get_win_local_opt(self.id, canon)
          end
          tracked_changed = true
        end

        for existing in pairs(self.file.winopts) do
          if existing ~= canon and canonical_win_option(existing) == canon then
            self.file.winopts[existing] = nil
          end
        end
        self.file.winopts[canon] = v
        utils.set_local(self.id, { [canon] = v })
      end
    end
  end)

  if tracked_changed then
    Window.mark_buf_dirty(bufnr)
  end

  if diff_fold_changed then
    if
      get_win_local_opt(self.id, "diff") and get_win_local_opt(self.id, "foldmethod") == "diff"
    then
      self:set_diff_fold({ foldmethod = "diff" })
    else
      self:set_diff_fold(nil)
    end
  end
end

---Capture any pending `LspAttach` / `on_attach` folding writes on this window
---into `Window.winopt_store` before a layout (e.g., `Diff1Inline`) overwrites
---the window's diff/fold options ahead of the scheduled preservation pass.
function Window:capture_pending_lsp_fold()
  local winid = self._diff_fold_winid
  if not winid or not self:is_file_open() then
    return
  end
  local spec = diff_fold_wins[winid]
  if not spec then
    return
  end
  local bufnr = api.nvim_win_get_buf(winid)
  if (buf_attach_in_flight[bufnr] or 0) <= 0 then
    return
  end
  local pending_writeback = {}
  restore_window_diff_fold(winid, spec, bufnr, bufnr, pending_writeback)
  if next(pending_writeback) ~= nil then
    vim.schedule(function()
      flush_inactive_fold_writebacks(pending_writeback)
    end)
  end
end

---Register or clear the diff-folding state to preserve on this window across
---`LspAttach` events.
---@param spec? { foldmethod: string, foldexpr?: string }
function Window:set_diff_fold(spec)
  if self._diff_fold_winid then
    clear_diff_fold_winid(self._diff_fold_winid)
  end
  if self.id then
    pending_manual_override[self.id] = nil
  end
  if spec and self:is_valid() then
    diff_fold_wins[self.id] = {
      win = self,
      foldmethod = spec.foldmethod,
      foldexpr = spec.foldexpr,
      last_foldexpr = spec.foldexpr or get_win_local_opt(self.id, "foldexpr"),
    }
    self._diff_fold_winid = self.id
  end
  sync_lsp_fold_autocmd()
end

function Window:set_id(id)
  if self._diff_fold_winid and self._diff_fold_winid ~= id then
    clear_diff_fold_winid(self._diff_fold_winid)
    sync_lsp_fold_autocmd()
  end
  self.id = id
end

function Window:set_file(file)
  self.file = file
end

M.Window = Window
return M
