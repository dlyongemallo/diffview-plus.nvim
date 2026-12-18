local async = require("diffview.async")
local lazy = require("diffview.lazy")

local Diff1 = lazy.access("diffview.scene.layouts.diff_1", "Diff1") ---@type Diff1|LazyModule
local Diff1Raw = lazy.access("diffview.scene.layouts.diff_1_raw", "Diff1Raw") ---@type Diff1Raw|LazyModule
local Diff2 = lazy.access("diffview.scene.layouts.diff_2", "Diff2") ---@type Diff2|LazyModule
local Diff3 = lazy.access("diffview.scene.layouts.diff_3", "Diff3") ---@type Diff3|LazyModule
local Diff4 = lazy.access("diffview.scene.layouts.diff_4", "Diff4") ---@type Diff4|LazyModule
local Panel = lazy.access("diffview.ui.panel", "Panel") ---@type Panel|LazyModule
local View = lazy.access("diffview.scene.view", "View") ---@type View|LazyModule
local Window = lazy.access("diffview.scene.window", "Window") ---@type Window|LazyModule
local config = lazy.require("diffview.config") ---@module "diffview.config"
local line_map = lazy.require("diffview.line_map") ---@module "diffview.line_map"
local oop = lazy.require("diffview.oop") ---@module "diffview.oop"
local utils = lazy.require("diffview.utils") ---@module "diffview.utils"

local api = vim.api
local await, pawait = async.await, async.pawait

local M = {}

---Predicate matching `DiffView.update_files_impl`'s cancellation guard.
---True when the view is closing or the user has navigated to another
---tabpage while a yielded coroutine was suspended. Keep this identical
---to the inline check in `update_files_impl` so the two async pipelines
---can't drift apart on the definition.
---@param view StandardView
---@return boolean
local function swap_cancelled(view)
  return view.closing:check() or view.tabpage ~= api.nvim_get_current_tabpage()
end

---@class StandardView : View
---@field panel Panel
---@field winopts table
---@field nulled boolean
---@field cur_layout Layout
---@field cur_entry FileEntry
---@field layouts table<Layout, Layout>
---@field private _resize_pending? boolean
---@field no_panel? boolean # Per-view `--no-panel` override. When set, takes precedence over the panel's `show` config (`nil` means defer to config).
---@field cursor_map table<string, StandardView.CarryState> # Repo-relative path → the cursor and viewport last seen for that path. Consumed the next time the path opens.
---@field steps_through_revisions? boolean # Whether the view lists one file across revisions, so that opening an entry can be a step to another revision of the file just left. See `_is_revision_step`.
---@field package _carry_lnum StandardView.CarryLnum? # A line resolved by a caller that knows it better than a diff between the two revisions can. Consumed once, by the next `restore_main_view`.
---@field package _set_file_in_flight Future? # Active `_set_file` worker; queued callers await this so `await(set_file)` returns only after the latest pending file is opened.
---@field package _set_file_pending FileEntry? # Newest file queued while `_set_file_in_flight` is set; the worker picks it up before terminating.
---@field package _open_gen? integer # Monotonic generation bumped by `_null_layout` to cancel in-flight opens.
---@field package _staged_layout? Layout # Incoming layout staged during a cross-class swap so `_null_layout` can cancel it.
local StandardView = oop.create_class("StandardView", View.__get())

StandardView.manages_scrollopt = true

---Exposed for the file-history walk, whose reads yield the same way the
---swap does and must stop for the same reasons.
StandardView.swap_cancelled = swap_cancelled

---The key the arriving entry will look its state up under, when a rename links
---it to the entry being left. `--follow` lists a file under its old name in
---every commit older than the rename, so a step across that commit leaves one
---path and arrives at another while the code stays the same. Only the entry
---for the renaming commit carries both names.
---@param from FileEntry # The entry being left.
---@param to FileEntry? # The entry being opened.
---@return string?
function StandardView._rename_alias(from, to)
  if not (to and to.path) then
    return nil
  end
  -- `oldpath` also names the source of a copy (status `C`), where the two
  -- paths are two files rather than one file under two names. Line-trace
  -- entries carry no status at all, so exclude copies rather than demand a
  -- rename.
  if from.oldpath == to.path and from.status ~= "C" then
    return to.path
  end
  if to.oldpath == from.path and to.status ~= "C" then
    return to.path
  end
  return nil
end

---Whether opening `to` after `from` steps to another revision of the same
---file. Only such a step reveals the carried cursor: switching to another
---file, or coming back to one, restores the cursor and leaves folds alone.
---@param from FileEntry # The entry being left.
---@param to FileEntry? # The entry being opened.
---@param alias string? # From `_rename_alias`, or the path a caller followed the file to.
---@return boolean
function StandardView._is_revision_step(from, to, alias)
  if not to or to == from then
    return false
  end
  -- Refreshes rebuild entries, including the working-tree entry with a `nil` hash.
  if from.commit and to.commit and from.commit.hash == to.commit.hash then
    return false
  end
  return to.path == from.path or alias ~= nil
end

---StandardView constructor
function StandardView:init(opt)
  opt = opt or {}
  self:super(opt)
  self.nulled = utils.sate(opt.nulled, false)
  self.panel = opt.panel or Panel()
  self.layouts = opt.layouts or {}
  self.winopts = opt.winopts
    or {
      diff1 = { a = {} },
      -- Force `diff` and diff folding off for Diff1Raw's single window,
      -- and drop only the diff remaps that `vcs.File` prepended so the
      -- buffer reads like a normal file without clobbering any other
      -- winhl entries the user inherited from the tab/window (#515).
      -- Scroll/cursor binding are irrelevant with only one window, but
      -- explicit `false` avoids inheriting stale binding state when the
      -- layout class swaps mid-session.
      diff1_raw = {
        b = {
          diff = false,
          scrollbind = false,
          cursorbind = false,
          foldmethod = "manual",
          foldenable = true,
          foldcolumn = "0",
          foldlevel = 99,
          winhl = {
            "DiffAdd:DiffviewDiffAdd",
            "DiffDelete:DiffviewDiffDelete",
            "DiffChange:DiffviewDiffChange",
            "DiffText:DiffviewDiffText",
            opt = { method = "remove" },
          },
        },
      },
      diff2 = { a = {}, b = {} },
      diff3 = { a = {}, b = {}, c = {} },
      diff4 = { a = {}, b = {}, c = {}, d = {} },
    }

  self.cursor_map = opt.cursor_map or {}

  -- Snapshot the leaving file's view state on every swap, so mid-navigation
  -- saves keep cursor + viewport for every visited file.
  self.emitter:on("file_open_pre", function(_, target, cur_entry)
    if cur_entry and cur_entry.path then
      local alias = StandardView._rename_alias(cur_entry, target)
      -- A caller that resolved a line for `target` followed the file there
      -- itself, across whatever renames lie between, so the two names hold
      -- one file even when neither entry lists the other's.
      if not alias and target and target.path ~= cur_entry.path and self:has_carry_lnum(target) then
        alias = target.path
      end
      local reveal = self.steps_through_revisions
        and StandardView._is_revision_step(cur_entry, target, alias)
      self:snapshot_main_view(cur_entry.path, alias, reveal)
    end
  end)

  -- A re-visited entry gets no `file_open_new`, so a step back would keep the
  -- cursor the last visit left behind. `opened` is still false on a first
  -- open, leaving those to `file_open_new` and its default placement.
  self.emitter:on("file_open_post", function(_, entry)
    if entry and entry.opened and entry.path then
      self:restore_main_view(entry.path)
    end
  end)

  self.emitter:on("post_layout", utils.bind(self.post_layout, self))
  for _, event in ipairs({ "tab_enter", "post_layout", "file_open_post" }) do
    self.emitter:on(event, function()
      self:_flush_resize()
    end)
  end
end

---Record a terminal resize and apply it when this view's layout is available.
function StandardView:request_resize()
  if config.get_config().view.auto_resize and not self.closing:check() then
    self._resize_pending = true
    self:_flush_resize()
  end
end

---Apply a pending terminal resize to the current view's valid layout.
---@private
function StandardView:_flush_resize()
  if not config.get_config().view.auto_resize then
    self._resize_pending = nil
    return
  end

  -- Defer inactive views and layouts whose windows are still being created.
  if
    not self._resize_pending
    or self.closing:check()
    or not self:is_cur_tabpage()
    or not self.cur_layout
    or not self.cur_layout:is_valid()
  then
    return
  end

  self._resize_pending = nil
  if #self.cur_layout.windows > 1 then
    vim.cmd("wincmd =")
  end
end

---@class StandardView.CarryLnum
---@field file FileEntry # The entry the line was resolved against. The line means nothing in any other revision, so a restore for a different entry ignores it.
---@field lnum integer # A line in `file`'s main revision.

---@class StandardView.CarryState
---@field winview table # A `winsaveview()` dict.
---@field bufnr? integer # The buffer `winview` was captured in. Missing on a state restored from a session sidecar.
---@field bufname? string # The name `bufnr` carried at capture time.
---@field reveal? boolean # Open the folds hiding the cursor on restore. Set only for a step to another revision of the same file. See `_is_revision_step`.

---@param winid integer
---@return StandardView.CarryState?
local function capture_winview(winid)
  local ok, winview = pcall(api.nvim_win_call, winid, function()
    return vim.fn.winsaveview()
  end)
  if not (ok and type(winview) == "table") then
    return nil
  end
  local bufnr = api.nvim_win_get_buf(winid)
  return { winview = winview, bufnr = bufnr, bufname = api.nvim_buf_get_name(bufnr) }
end

---Open the folds hiding the cursor line in `winid`.
---
---With `'foldlevel'` at its default of 0 a diff buffer arrives with every
---unchanged region closed, which is exactly where a carried cursor tends to
---land: the line it followed is context in the commit being opened, not part
---of its diff. A cursor inside a closed fold tells the reader nothing about
---where it went.
---
---Only the main window is revealed, for the same reason only it is placed.
---Doing it in the layout's other windows instead drags the main cursor off its
---line, because `'cursorbind'` syncs on the move `zv` makes there. The other
---panes come out revealed anyway, which `file_history_cursor_carry_spec`
---asserts. `pcall` because a pane may hold a null buffer, or have folding
---switched off entirely.
---@param winid integer
local function reveal_cursor_line(winid)
  pcall(api.nvim_win_call, winid, function()
    vim.cmd("normal! zv")
  end)
end

---Rewrite `winview` to sit on `lnum`, keeping the cursor at the screen offset
---it had instead of outside the replayed window.
---@param winview table # A `winsaveview()` dict.
---@param lnum integer
---@return table
local function winview_at(winview, lnum)
  local out = vim.deepcopy(winview)
  out.lnum = lnum

  if type(out.topline) == "number" then
    out.topline = math.max(1, out.topline + (lnum - winview.lnum))
  end

  return out
end

---Translate `state` into the window's current buffer, then apply it.
---@param winid integer
---@param state StandardView.CarryState
---@param lnum integer? # A line in the window's current buffer, already resolved by the caller. Given one, nothing is diffed and the cursor goes there.
---@return boolean # `true` when `winrestview` ran without error.
local function apply_winview(winid, state, lnum)
  local target

  if lnum then
    target = winview_at(state.winview, lnum)
  else
    local from_buf = state.bufnr
    -- Neovim can hand a wiped buffer's handle to another file. Diffing against
    -- that file would place the cursor on an unrelated line.
    if
      from_buf
      and not (api.nvim_buf_is_valid(from_buf) and api.nvim_buf_get_name(from_buf) == state.bufname)
    then
      from_buf = nil
    end

    target = StandardView._translate_winview(state.winview, from_buf, api.nvim_win_get_buf(winid))
  end

  return (pcall(api.nvim_win_call, winid, function()
    vim.fn.winrestview(target)
  end))
end

---Rewrite a `winsaveview` dict so its cursor points at the same code in
---`to_buf` as it did in `from_buf`. Returns `winview` unchanged whenever the
---translation can't be computed, which is the untranslated behaviour.
---@param winview table # `winsaveview()` dict.
---@param from_buf integer? # Buffer `winview` was captured in.
---@param to_buf integer # Buffer `winview` is about to be applied in.
---@return table
function StandardView._translate_winview(winview, from_buf, to_buf)
  if type(winview.lnum) ~= "number" or from_buf == nil or from_buf == to_buf then
    return winview
  end
  if not (api.nvim_buf_is_valid(from_buf) and api.nvim_buf_is_loaded(from_buf)) then
    return winview
  end

  local lnum = line_map.between(
    api.nvim_buf_get_lines(from_buf, 0, -1, false),
    api.nvim_buf_get_lines(to_buf, 0, -1, false),
    winview.lnum
  )

  if lnum == winview.lnum then
    return winview
  end

  return winview_at(winview, lnum)
end

---Snapshot the main diff window's cursor + viewport into
---`self.cursor_map[path]`, along with the buffer it was taken in. The buffer
---is what lets `restore_main_view` translate the line number instead of
---replaying it raw. No-op if the main window is unavailable.
---@param path string repo-relative file path; the map key.
---@param alias? string A second key holding the same state, for a file the
---next entry lists under another name. See `_rename_alias`.
---@param reveal? boolean See `StandardView.CarryState.reveal`.
function StandardView:snapshot_main_view(path, alias, reveal)
  local layout = self.cur_layout
  local main = layout and layout:get_main_win()
  if not (main and main.id and api.nvim_win_is_valid(main.id)) then
    return
  end

  local entry = capture_winview(main.id)
  if entry then
    entry.reveal = reveal or nil
    -- Replacing either key expires `reveal` on its aliases without losing their cursors.
    local prev = self.cursor_map[path]
    if prev then
      prev.reveal = nil
    end
    self.cursor_map[path] = entry
    if alias and alias ~= path then
      prev = self.cursor_map[alias]
      if prev then
        prev.reveal = nil
      end
      self.cursor_map[alias] = entry
    end
  end
end

---Hand the next `restore_main_view` a line the caller resolved itself, in
---`file`'s revision. See `StandardView.CarryLnum`.
---@param file FileEntry
---@param lnum integer
function StandardView:set_carry_lnum(file, lnum)
  self._carry_lnum = { file = file, lnum = lnum }
end

---Whether a caller has resolved a line for `file` that the next open consumes.
---@param file FileEntry
---@return boolean
function StandardView:has_carry_lnum(file)
  return self._carry_lnum ~= nil and self._carry_lnum.file == file
end

---Pop and apply the saved view state for `path`. Diffing the snapshotted
---buffer against the arriving one moves the cursor line with its code, so a
---step lands on the same line of code rather than the same line number.
---A successful apply drops the entry; the next swap away from `path` puts a
---fresh one back. A failed apply (no main window, or `winrestview` errors)
---keeps the entry for a later attempt.
---
---A caller that resolved the line itself, via `_carry_lnum`, overrides that
---diff. It is keyed on the arriving `FileEntry` rather than on `path`, because
---the line only means anything in the revision it was resolved against, and a
---superseded `set_file` can leave one behind for a later open of the same path.
---@param path string repo-relative file path.
---@return boolean # `true` when a saved state was applied successfully.
function StandardView:restore_main_view(path)
  -- One-shot, popped before any early return: a line held over past the open it
  -- was resolved for is a line resolved against the wrong revision.
  local carried = self._carry_lnum
  self._carry_lnum = nil

  local target = self.cursor_map[path]
  if target == nil then
    return false
  end
  local layout = self.cur_layout
  local win = layout and layout:get_main_win()
  if not (win and win.id and api.nvim_win_is_valid(win.id)) then
    return false
  end

  if type(target.winview) ~= "table" then
    return false
  end

  local lnum
  if carried and carried.file == self.cur_entry then
    lnum = carried.lnum
  end

  -- We place only the main window. The layout's other windows follow it
  -- through `'cursorbind'`.
  local ok = apply_winview(win.id, target, lnum)

  if ok then
    if target.reveal then
      -- Rename aliases share this state and should only reveal the cursor once.
      target.reveal = nil
      reveal_cursor_line(win.id)
    end
    self.cursor_map[path] = nil
  end
  return ok
end

---@override
function StandardView:close()
  if self.cur_layout then
    self.cur_layout:teardown_render()
  end
  -- Inactive cached layouts were already destroyed on layout swap; avoid
  -- re-running buffer-wide teardown (such as `Diff1Inline`'s `detach`) that
  -- could clear render state owned by another live view sharing a buffer.
  for _, layout in pairs(self.layouts) do
    if layout ~= self.cur_layout and layout.ribbons then
      layout.ribbons:destroy()
      layout.ribbons = nil
    end
  end
  self.panel:destroy()
  View.close(self)
end

---@override
function StandardView:init_layout()
  local first_init = not vim.t[self.tabpage].diffview_view_initialized
  local curwin = api.nvim_get_current_win()

  self:use_layout(StandardView.get_temp_layout())
  -- Apply per-view global option overrides (e.g., `'diffopt'` and
  -- `'scrollopt'`) before `cur_layout:create()` opens windows and renders
  -- ribbons.
  self:apply_diffopt()
  self:apply_scrollopt()
  self.cur_layout:create()
  vim.t[self.tabpage].diffview_view_initialized = true

  if first_init then
    api.nvim_win_close(curwin, false)
  end

  self.panel:focus(not self:should_show_panel())
  self.emitter:emit("post_layout")
end

---Apply a per-view `--no-panel` override (`self.no_panel`) to a config
---default. When the flag is unset the config value is used as-is.
---@param config_default boolean
---@return boolean
function StandardView:resolve_panel_visibility(config_default)
  if self.no_panel ~= nil then
    return not self.no_panel
  end
  return config_default
end

---Whether the view's panel should be opened on view init. Subclasses bound
---to a specific panel type (DiffView → file_panel, FileHistoryView →
---file_history_panel) override this to read their own config block. A per-view
---`--no-panel` flag takes precedence over the config (see
---`resolve_panel_visibility`).
---@return boolean
function StandardView:should_show_panel()
  return self:resolve_panel_visibility(config.get_config().file_panel.show)
end

function StandardView:post_layout()
  if config.get_config().enhanced_diff_hl then
    self.winopts.diff2.a.winhl = {
      "DiffAdd:DiffviewDiffAddAsDelete",
      "DiffDelete:DiffviewDiffDeleteDim",
      "DiffChange:DiffviewDiffChange",
      "DiffText:DiffviewDiffText",
    }
    self.winopts.diff2.b.winhl = {
      "DiffDelete:DiffviewDiffDeleteDim",
      "DiffAdd:DiffviewDiffAdd",
      "DiffChange:DiffviewDiffChange",
      "DiffText:DiffviewDiffText",
    }
  end

  DiffviewGlobal.emitter:emit("view_post_layout", self)
end

---@override
---Ensure both left and right windows exist in the view's tabpage.
function StandardView:ensure_layout()
  if self.cur_layout then
    self.cur_layout:ensure()
  else
    self:init_layout()
  end
  self:_flush_resize()
end

---Clone `layout`, cache the clone in `self.layouts`, and attach a
---`pivot_producer` to it — without touching `self.cur_layout`. Reuses
---an existing cache entry for the same class so pinned variants keep
---their file identities across swaps.
---@param layout Layout
---@return Layout
function StandardView:_stage_layout(layout)
  local staged = self.layouts[layout.class]
  if staged then
    staged.ribbons_enabled = self._connector_ribbons_enabled
    return staged
  end

  staged = layout:clone()
  staged.ribbons_enabled = self._connector_ribbons_enabled
  self.layouts[layout.class] = staged

  staged.pivot_producer = function()
    local was_open = self.panel:is_open()
    local was_only_win = was_open and #utils.tabpage_list_normal_wins(self.tabpage) == 1
    self.panel:close()

    -- If the panel was the only window before closing, then a temp window was
    -- already created by `Panel:close()`.
    local pivot
    if not was_only_win then
      local first_win = utils.tabpage_list_normal_wins(self.tabpage)[1]
      if first_win then
        api.nvim_win_call(first_win, function()
          vim.cmd("aboveleft vsp")
          pivot = api.nvim_get_current_win()
        end)
      end
    else
      pivot = api.nvim_get_current_win()
    end

    if was_open then
      self.panel:open()
    end

    return pivot
  end

  return staged
end

---@param layout Layout
function StandardView:use_layout(layout)
  self.cur_layout = self:_stage_layout(layout)
end

---Save the panel cursor position for later restoration.
function StandardView:save_panel_cursor()
  if self.panel:is_open() then
    local winid = self.panel.winid
    if winid and api.nvim_win_is_valid(winid) then
      self.panel_cursor = api.nvim_win_get_cursor(winid)
    end
  end
end

---Restore the panel cursor position saved by save_panel_cursor.
function StandardView:restore_panel_cursor()
  if self.panel_cursor and self.panel:is_open() then
    local winid = self.panel.winid
    if winid and api.nvim_win_is_valid(winid) then
      pcall(api.nvim_win_set_cursor, winid, self.panel_cursor)
    end
  end
end

---@param panel_was_focused boolean
function StandardView:restore_focus_after_layout_swap(panel_was_focused)
  if panel_was_focused then
    self.panel:focus(true)
  elseif self.cur_layout:is_focused() then
    self.cur_layout:get_main_win():focus()
  end
end

---@param self StandardView
---@param entry FileEntry
---@param is_cancelled? fun(): boolean
StandardView.use_entry = async.void(function(self, entry, is_cancelled)
  local gen = self._open_gen or 0
  local function entry_cancelled()
    return swap_cancelled(self)
      or (self._open_gen or 0) ~= gen
      or (is_cancelled ~= nil and is_cancelled())
  end

  local layout_key

  -- Check Diff1Raw before Diff1 since it's a subclass.
  if entry.layout:instanceof(Diff1Raw.__get()) then
    layout_key = "diff1_raw"
  elseif entry.layout:instanceof(Diff1.__get()) then
    layout_key = "diff1"
  elseif entry.layout:instanceof(Diff2.__get()) then
    layout_key = "diff2"
  elseif entry.layout:instanceof(Diff3.__get()) then
    layout_key = "diff3"
  elseif entry.layout:instanceof(Diff4.__get()) then
    layout_key = "diff4"
  end

  for _, sym in ipairs({ "a", "b", "c", "d" }) do
    if entry.layout[sym] then
      entry.layout[sym].file.winopts =
        Window.merge_winopts(entry.layout[sym].file.winopts, self.winopts[layout_key][sym])
    end
  end

  local old_layout = self.cur_layout
  local old_entry = self.cur_entry
  local panel_was_focused = self.panel:is_focused()
  self.cur_entry = entry

  if entry.layout.class == self.cur_layout.class then
    self.cur_layout.emitter = entry.layout.emitter
    await(self.cur_layout:use_entry(entry, entry_cancelled))

    -- Bail if the view closed, switched tabpages, or was nulled while
    -- `use_entry` was yielded. The drain loop also re-checks after this
    -- returns; the guard here keeps post-await work from touching editor
    -- state that no longer belongs to this open.
    if entry_cancelled() then
      return
    end
  else
    -- Atomic swap: `self.cur_layout` must always expose a valid,
    -- fully-created layout, since observers can read it at any point
    -- (notably `update_files_impl`'s debounced `ensure_layout` and any
    -- autocmd that `Window:close` fires synchronously during teardown).
    -- So: build the incoming layout off to the side, publish it only
    -- once `create` has resolved, and destroy the old one only after
    -- publishing. A concurrent `Layout:ensure` then never sees a
    -- half-built or half-destroyed layout and cannot trip `recover`
    -- against one.
    --
    -- Destroying the old layout AFTER the new create also lets
    -- `find_pivot` split one of the old windows for the new layout's
    -- pivot, anchoring the new windows inside the current diff area
    -- rather than the null split `Panel:close` fabricates on a
    -- last-window close.
    local new_layout = self:_stage_layout(entry.layout)
    new_layout.emitter = entry.layout.emitter
    self._staged_layout = new_layout

    -- Capture the outgoing layout's ribbons (if any) so we can suspend their
    -- autocmd-driven refreshes while `sync_diffopt` juggles `'diffopt'` for
    -- the incoming layout. Without this, restoring `filler`/`linematch:*`
    -- for a non-ribbon incoming layout fires `OptionSet` on the still-live
    -- outgoing instance, schedules a render, and emits a spurious filler
    -- warning before `old_layout:destroy()` tears the instance down.
    local old_ribbons = old_layout and old_layout.ribbons or nil

    -- Guard the staging phase: if `use_entry` or `create` errors
    -- part-way through, any windows `create_wins` already made would
    -- linger as orphans and the half-built `new_layout` would stay in
    -- `self.layouts` for the next swap to reuse. Tear it down and drop
    -- the cache entry before rethrowing so `_stage_layout` re-clones
    -- next time.
    --
    -- Cancellation cleanup (also below) mirrors the error path:
    -- destroy the staged layout and drop the cache entry so the next
    -- real swap re-clones from `entry.layout` instead of inheriting
    -- whatever partial state the cancelled attempt left behind.
    -- Deliberately does NOT destroy `old_layout`: if `closing` fired,
    -- `DiffView:close` is already tearing down the diff tabpage; if
    -- only `tabpage` flipped, the diff tabpage is still there and its
    -- outgoing layout should stay intact until the user comes back.
    -- Also skips the post-swap `wincmd =` / focus restore, which would
    -- otherwise run against someone else's tabpage.
    -- Also reverts `self.cur_entry` unless `_null_layout` cleared it:
    -- neither the cancellation nor the error path publishes `new_layout`,
    -- so `cur_layout` is still the outgoing one and `cur_entry` must
    -- follow it, or later actions (e.g., `view.cur_entry.layout:files()`)
    -- would act on the wrong entry.
    local function stage_cleanup()
      if self._staged_layout == new_layout then
        self._staged_layout = nil
      end
      new_layout:destroy()
      self.layouts[entry.layout.class] = nil
      if not self.nulled then
        self.cur_entry = old_entry
      end
      self:sync_diffopt(self.cur_layout)
      -- Revert the suspend from below so the outgoing layout keeps responding
      -- to `OptionSet`/`WinScrolled` after the swap aborts. Only resume when
      -- the layout still owns the same ribbon instance (not replaced by a
      -- concurrent `set_ribbons_enabled`/destroy).
      if old_ribbons and old_layout and old_layout.ribbons == old_ribbons then
        old_ribbons:resume()
      end
    end

    -- Apply the incoming layout's `'diffopt'` overrides (e.g., stripping
    -- `filler` when swapping from `diff1_inline`/`diff1_raw`/`diff2_vertical`
    -- into a horizontal ribbon layout) before `new_layout:create()` opens diff
    -- buffers and renders ribbons.
    if old_ribbons then
      old_ribbons:suspend()
    end
    self:sync_diffopt(new_layout)

    -- Check between `use_entry` and `create`. `Layout.use_entry` on a
    -- cached layout with still-valid windows takes the
    -- `await(open_files())` branch and yields; the pre-`create` guard
    -- catches a close/tabnew/null that lands during that yield so
    -- `create()` never runs `pivot_producer` / `create_wins` against
    -- the wrong tabpage. Cancellation is checked before the error
    -- path so a close that races with a `pawait` failure is swallowed
    -- silently (the user asked for the close, not for an error).
    local ok, err = pawait(new_layout:use_entry(entry, entry_cancelled))
    if entry_cancelled() then
      stage_cleanup()
      return
    end
    if not ok then
      stage_cleanup()
      error(err)
    end

    -- Load files before creating staged windows so a cancelled swap never
    -- flashes extra splits while waiting on async VCS fetches.
    for _, win in ipairs(new_layout.windows) do
      if win.file and not win.file:is_valid() then
        local load_ok, load_err = pawait(win.load_file, win)
        if entry_cancelled() then
          stage_cleanup()
          return
        end
        if not load_ok then
          stage_cleanup()
          error(load_err)
        end
      end
    end

    await(async.scheduler())
    if entry_cancelled() then
      stage_cleanup()
      return
    end

    ok, err = pawait(new_layout:create())
    if entry_cancelled() then
      stage_cleanup()
      return
    end
    if not ok then
      stage_cleanup()
      error(err)
    end

    if self._staged_layout == new_layout then
      self._staged_layout = nil
    end
    self.cur_layout = new_layout
    old_layout:destroy()
    self:sync_diffopt()

    if not vim.o.equalalways then
      vim.cmd("wincmd =")
    end

    if new_layout.ribbons then
      new_layout.ribbons:invalidate()
      new_layout.ribbons:render()
    end

    self:restore_focus_after_layout_swap(panel_was_focused)
  end
end)

---Set the active file. Coalesces rapid navigation: if a previous
---`_set_file` is still running (e.g., user mashing `<Tab>` faster than
---the async HEAD~ git fetch can complete), only the newest pending file
---is kept; the in-flight worker picks it up after finishing its current
---target. Without this guard, two concurrent `_set_file` coroutines
---share the same windows: the second's `Layout.use_entry` overwrites
---`win.file`, and the first's `open_file` then runs `set_win_buf`
---against the second file's bufnr while its content is still loading,
---placing an empty buffer in the window so `]c` in
---`jump_to_first_change` finds no changes and leaves the cursor at line
---1.
---
---This is a plain (non-async) function so non-awaited callers (rapid
---`next_file`/`prev_file` taps) don't spawn a wrapper task per call;
---they just update the pending slot and reuse the existing worker
---Future. Awaited callers (e.g., `set_file` from conflict resolution)
---can still `await(view:_set_file(item))` and resume only once the view
---has actually switched to the latest pending file.
---@param file FileEntry
---@return Future
function StandardView:_set_file(file)
  self._set_file_pending = file
  if self._set_file_in_flight and not self._set_file_in_flight:is_done() then
    return self._set_file_in_flight
  end
  self._set_file_in_flight = self:_drain_set_file_pending()
  return self._set_file_in_flight
end

---The currently-running `_set_file` worker, or `nil` if none is outstanding.
---Exposed so external policy code (e.g., `maybe_auto_close`) can defer teardown
---until a queued file swap has finished, without reaching into `_set_file_in_flight`.
---@return Future?
function StandardView:set_file_in_flight()
  return self._set_file_in_flight
end

---@param self StandardView
StandardView._drain_set_file_pending = async.void(function(self)
  while self._set_file_pending do
    -- Bail if the view closed while a previous drain iteration was
    -- suspended. Supersession itself is already handled by the loop
    -- re-reading `_set_file_pending` at the top; this predicate only
    -- covers the close-during-supersession case.
    if swap_cancelled(self) then
      break
    end

    local target = self._set_file_pending --[[@as FileEntry]]
    self._set_file_pending = nil
    local gen = self._open_gen or 0
    local function entry_cancelled()
      return swap_cancelled(self) or (self._open_gen or 0) ~= gen
    end

    self.panel:render()
    self.panel:redraw()
    vim.cmd("redraw")

    self:_detach_files_for_next(target)
    local cur_entry = self.cur_entry
    self.emitter:emit("file_open_pre", target, cur_entry)
    if not entry_cancelled() then
      self.nulled = false
      await(self:use_entry(target, entry_cancelled))
    end

    -- NOTE: Do NOT set foldmethod=manual on these diff windows. The
    -- combination of diff=true and foldmethod=manual triggers a Neovim bug
    -- where the screen redraw enters an infinite loop for certain buffer
    -- pairs, permanently freezing the editor. Neovim's built-in
    -- foldmethod=diff already folds unchanged regions in the diff.
    -- See: sindrets/diffview.nvim#552

    -- The critical guard: `use_entry` yields on file loads and git
    -- blob fetches, so the view may have closed or the user may have
    -- switched tabpages by the time it returns. Skip `file_open_post`
    -- (listeners assume a live view) and the `file_open_new` emit
    -- (which would mark a superseded entry as opened) in that case.
    if swap_cancelled(self) then
      break
    end

    -- If `_null_layout` cancelled this target, suppress stale post-open
    -- hooks without exiting the worker so any target queued afterwards
    -- is still drained on the next iteration.
    if not entry_cancelled() then
      self.emitter:emit("file_open_post", target, cur_entry)

      if not entry_cancelled() and self.cur_entry and not self.cur_entry.opened then
        self.cur_entry.opened = true
        DiffviewGlobal.emitter:emit("file_open_new", target)
      end
    end
  end
  self._set_file_in_flight = nil
end)

---Cancel any in-flight file opens and switch the current layout to the null buffer.
function StandardView:_null_layout()
  self._open_gen = (self._open_gen or 0) + 1
  self._set_file_pending = nil
  self.nulled = true
  self.cur_entry = nil
  if self._staged_layout then
    self._staged_layout:cancel_open()
  end
  if self.cur_layout then
    self.cur_layout:teardown_render()
    self.cur_layout:detach_files()
    self.cur_layout:open_null()
  end
end

---Detach files from the current layout before switching to `next_file`.
---Subclasses override when the swap semantics differ (e.g., pinned
---layouts in `FileHistoryView` keep specific windows bound across the
---swap).
---@param next_file FileEntry
function StandardView:_detach_files_for_next(next_file) ---@diagnostic disable-line: unused-local
  self.cur_layout:detach_files()
end

M.StandardView = StandardView

return M
