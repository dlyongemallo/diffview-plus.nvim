local async = require("diffview.async")
local lazy = require("diffview.lazy")
local file_open = require("diffview.scene.file_open")
local FileOpen = file_open.FileOpen

local Diff1 = lazy.access("diffview.scene.layouts.diff_1", "Diff1") ---@type Diff1|LazyModule
local Diff1Raw = lazy.access("diffview.scene.layouts.diff_1_raw", "Diff1Raw") ---@type Diff1Raw|LazyModule
local Diff2 = lazy.access("diffview.scene.layouts.diff_2", "Diff2") ---@type Diff2|LazyModule
local Diff3 = lazy.access("diffview.scene.layouts.diff_3", "Diff3") ---@type Diff3|LazyModule
local Diff4 = lazy.access("diffview.scene.layouts.diff_4", "Diff4") ---@type Diff4|LazyModule
local Panel = lazy.access("diffview.ui.panel", "Panel") ---@type Panel|LazyModule
local View = lazy.access("diffview.scene.view", "View") ---@type View|LazyModule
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
---@field no_panel? boolean # Per-view `--no-panel` override. When set, takes precedence over the panel's `show` config (`nil` means defer to config).
---@field cursor_map table<string, StandardView.CarryState> # Repo-relative path → the cursor and viewport last seen for that path. Consumed the next time the path opens.
---@field steps_through_revisions? boolean # Whether the view lists one file across revisions, so that opening an entry can be a step to another revision of the file just left. See `_is_revision_step`.
---@field package _carry_lnum StandardView.CarryLnum? # A line resolved by a caller that knows it better than a diff between the two revisions can. Consumed once, by the next `restore_main_view`.
---@field package _set_file_in_flight Future? # Active `_set_file` worker; queued callers await this so `await(set_file)` returns only after the latest pending file is opened.
---@field package _set_file_pending FileEntry? # Newest file queued while `_set_file_in_flight` is set; the worker picks it up before terminating.
---@field package _file_open FileOpen? # Shared cancellation context for the current file request.
---@field _close_pending? boolean
---@field _dispose_pending? boolean
local StandardView = oop.create_class("StandardView", View.__get())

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
  self.emitter:on("tab_leave", function()
    self:_cancel_file_opens()
  end)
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
  self.panel:destroy()
  View.close(self)
end

---@override
function StandardView:init_layout()
  local first_init = not vim.t[self.tabpage].diffview_view_initialized
  local curwin = api.nvim_get_current_win()

  self:use_layout(StandardView.get_temp_layout())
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
  for _, context in ipairs(self:_file_open_contexts()) do
    if context.depth > 0 then
      return
    end
  end
  if self.cur_layout then
    self.cur_layout:ensure()
  else
    self:init_layout()
  end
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
    return staged
  end

  staged = layout:clone()
  self.layouts[layout.class] = staged

  staged.pivot_producer = function()
    local was_open = self.panel:is_open()
    local was_only_win = was_open and #utils.tabpage_list_normal_wins(self.tabpage) == 1
    self.panel:close()

    -- If the panel was the only window before closing, then a temp window was
    -- already created by `Panel:close()`.
    local pivot
    local ok, err = pcall(function()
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
    end)
    if not ok then
      -- A panel reopen can fail before the pivot reaches `create_wins`.
      if was_open then
        pcall(self.panel.open, self.panel)
      end
      if pivot and api.nvim_win_is_valid(pivot) then
        pcall(api.nvim_win_close, pivot, true)
      end
      error(err, 0)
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

---Present an entry and restore the prior display after failed installation.
---@param entry FileEntry
---@param prepared Layout.PreparedFiles
---@param context FileOpen
---@return boolean
function StandardView:_present_entry(entry, prepared, context)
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
        vim.tbl_extend("force", entry.layout[sym].file.winopts, self.winopts[layout_key][sym] or {})
    end
  end

  local old_layout = self.cur_layout
  local same_class = entry.layout.class == old_layout.class
  local layout = same_class and old_layout or self:_stage_layout(entry.layout)
  local previous = old_layout:clone()
  local previous_emitter = old_layout.emitter
  local previous_files = old_layout:snapshot_files()
  local panel_was_focused = self.panel:is_focused()
  local was_nulled = self.nulled
  local published = false
  local ok, result = pcall(function()
    return context:run(function()
      if not context:attach(layout) then
        return false
      end
      self:_detach_files_for_next(entry)
      if not context:is_valid() then
        return false
      end
      old_layout:teardown_render()
      layout:bind_entry(entry)
      layout.emitter = entry.layout.emitter
      layout._prepared_files = prepared
      layout._presentation_ok = false
      if same_class then
        layout._presentation_ok = layout:present_files(context, prepared, false)
      else
        local create = layout:create()
        assert(create:is_done(), "Prepared layout creation must not yield!")
        await(create)
      end
      if not context:is_valid() or not layout._presentation_ok then
        return false
      end

      local retired, retire_err = utils.no_win_event_call(function()
        self.cur_layout, self.cur_entry = layout, entry
        self.nulled = false
        published = true
        if not same_class then
          local destroyed, destroy_err = pcall(old_layout.destroy, old_layout)
          if not destroyed then
            self.layouts[old_layout.class] = nil
            DiffviewGlobal.logger:error(destroy_err)
          end
          if not vim.o.equalalways then
            vim.cmd("wincmd =")
          end
          self:restore_focus_after_layout_swap(panel_was_focused)
        end
        if not same_class then
          layout:after_publish()
        end
      end)
      if not retired then
        error(retire_err, 0)
      end
      context.committed = true
      return context:is_valid()
    end)
  end)
  layout._prepared_files = nil

  if not published then
    layout:teardown_render()
    if same_class then
      layout:bind_entry({ layout = previous })
      layout.emitter = previous_emitter
    else
      local cleaned, cleanup_err = utils.no_win_event_call(function()
        layout:destroy()
      end)
      self.layouts[entry.layout.class] = nil
      if not cleaned and ok then
        ok, result = false, cleanup_err
      end
    end
    if
      not context.null_requested
      and not context.close_requested
      and not self.closing:check()
      and old_layout:is_valid()
    then
      local restore = FileOpen(function()
        return old_layout:is_valid() and not self.closing:check()
      end)
      restore.silent = true
      local restored, restore_err = utils.no_win_event_call(function()
        if was_nulled then
          old_layout:open_null()
        else
          api.nvim_win_call(old_layout:get_main_win().id, function()
            restore:run(function()
              return old_layout:present_files(restore, previous_files)
            end)
          end)
        end
      end)
      restore:finish()
      if not restored and ok then
        ok, result = false, restore_err
      end
    end
  end
  if not ok then
    context:cancel()
    if published and not self.closing:check() then
      self:_null_layout()
    end
    error(result, 0)
  end
  if result and context:is_valid() then
    layout.emitter:emit("files_opened")
  end
  return result and context:is_valid()
end

---@param self StandardView
---@param entry FileEntry
---@param context FileOpen
---@param callback fun(opened: boolean)
StandardView._open_entry = async.wrap(function(self, entry, context, callback)
  local source = entry.layout
  local prepared
  repeat
    local ok
    ok, prepared = pawait(source:prepare_files(context))
    await(async.scheduler())
    if not context:is_valid() then
      callback(false)
      return
    end
    if not ok then
      error(prepared)
    end
    if not prepared then
      callback(false)
      return
    end
  until source:prepared_files_valid(prepared)
  callback(self:_present_entry(entry, prepared, context) == true)
end)

---Direct callers share the navigation worker and receive their request's outcome.
---@param self StandardView
---@param entry FileEntry
---@param callback fun(opened: boolean)
StandardView.use_entry = async.wrap(function(self, entry, callback)
  await(self:_set_file(entry))
  callback(self.cur_entry == entry and not self.nulled and not swap_cancelled(self))
end)

---Coalesce navigation and cancel superseded preparation. Awaited callers share
---a worker that settles only after the latest queued target has been handled.
---@param file FileEntry
---@return Future
function StandardView:_set_file(file)
  self._set_file_pending = file
  for _, context in ipairs(self:_file_open_contexts()) do
    if context.depth == 0 and not context.committed then
      context:cancel()
    end
  end
  if self._set_file_in_flight and not self._set_file_in_flight:is_done() then
    return self._set_file_in_flight
  end
  local worker = self:_drain_set_file_pending()
  if not worker:is_done() then
    self._set_file_in_flight = worker
  end
  return worker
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
  -- Publish the worker before any callback can queue another request.
  self._set_file_in_flight = assert(async.current())
  local ok, err = pcall(function()
    local function presenting()
      for _, context in ipairs(self:_file_open_contexts()) do
        if context.depth > 0 then
          return true
        end
      end
      return false
    end
    while presenting() and not swap_cancelled(self) do
      await(async.schedule_now())
    end
    while self._set_file_pending and not swap_cancelled(self) do
      local target = self._set_file_pending --[[@as FileEntry ]]
      self._set_file_pending = nil
      local source = target.layout
      local context = FileOpen(function()
        return not swap_cancelled(self) and target.layout == source
      end)
      context:attach(self)
      local cur_entry = self.cur_entry

      self.panel:render()
      self.panel:redraw()
      vim.cmd("redraw")
      self.emitter:emit("file_open_pre", target, cur_entry)

      local opened = false
      if context:is_valid() then
        opened = await(self:_open_entry(target, context)) == true
      end
      if opened and context:is_valid() then
        self.emitter:emit("file_open_post", target, cur_entry)
        if context:is_valid() and not target.opened then
          target.opened = true
          DiffviewGlobal.emitter:emit("file_open_new", target)
        end
      end
      if
        context.retry_prepare
        and not context.null_requested
        and not context.close_requested
        and not swap_cancelled(self)
        and not self._set_file_pending
      then
        self._set_file_pending = target
        await(async.schedule_now())
      end
      context:finish()
    end
  end)
  if self._file_open then
    self._file_open:cancel()
    self._file_open:finish()
  end
  self._set_file_in_flight = nil
  if not ok then
    error(err, 0)
  end
end)

---@return FileOpen[]
function StandardView:_file_open_contexts()
  local contexts, seen = {}, {}
  local function add_context(context)
    if context and not context.finished and not seen[context] then
      seen[context] = true
      contexts[#contexts + 1] = context
    end
  end
  local function add(owner)
    if not owner then
      return
    end
    add_context(owner._file_open)
    -- Replaced contexts can still own an outer editor API frame.
    for context in pairs(FileOpen.running) do
      if context.owners[owner] then
        add_context(context)
      end
    end
  end
  local function add_layout(layout)
    add(layout)
    for _, win in ipairs(layout and layout.windows or {}) do
      add(win)
    end
  end
  add(self)
  add_layout(self.cur_layout)
  for _, layout in pairs(self.layouts or {}) do
    add_layout(layout)
  end
  return contexts
end

---@param reason? "null_requested"|"close_requested"
---@return FileOpen[]
function StandardView:_cancel_file_opens(reason)
  local contexts = self:_file_open_contexts()
  for _, context in ipairs(contexts) do
    if reason then
      context[reason] = true
    end
    context:cancel()
  end
  return contexts
end

---Defer a close until all nested editor API calls have unwound.
---@param close function
---@return boolean
function StandardView:_defer_close(close)
  local contexts = self:_cancel_file_opens("close_requested")
  local busy = false
  for _, context in ipairs(contexts) do
    busy = busy or context.depth > 0
  end
  if not busy then
    return false
  end
  self._set_file_pending = nil
  self._close_pending = true
  file_open.defer_all(contexts, self, function()
    local ok, err = pcall(close)
    self._close_pending = nil
    if ok and self._dispose_pending then
      self._dispose_pending = nil
      require("diffview.lib").dispose_view(self)
    end
    if not ok then
      error(err, 0)
    end
  end, 2)
  return true
end

---Cancel immediately; null the display after all active API calls return.
function StandardView:_null_layout()
  local contexts = self:_cancel_file_opens("null_requested")
  self._set_file_pending = nil
  self.nulled = true
  file_open.defer_all(contexts, self, function()
    self.cur_entry = nil
    if
      self.closing:check()
      or self._close_pending
      or not api.nvim_tabpage_is_valid(self.tabpage)
    then
      return
    end
    self.cur_layout:teardown_render()
    self.cur_layout:detach_files()
    self.cur_layout:open_null()
  end, 1)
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
