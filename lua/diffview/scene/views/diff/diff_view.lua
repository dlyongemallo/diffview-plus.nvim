local async = require("diffview.async")
local lazy = require("diffview.lazy")
local oop = require("diffview.oop")

local CommitLogPanel = lazy.access("diffview.ui.panels.commit_log_panel", "CommitLogPanel") ---@type CommitLogPanel|LazyModule
local Diff = lazy.access("diffview.diff", "Diff") ---@type Diff|LazyModule
local Diff1Inline = lazy.access("diffview.scene.layouts.diff_1_inline", "Diff1Inline") ---@type Diff1Inline|LazyModule
local EditToken = lazy.access("diffview.diff", "EditToken") ---@type EditToken|LazyModule
local EventName = lazy.access("diffview.events", "EventName") ---@type EventName|LazyModule
local FileDict = lazy.access("diffview.vcs.file_dict", "FileDict") ---@type FileDict|LazyModule
local FileEntry = lazy.access("diffview.scene.file_entry", "FileEntry") ---@type FileEntry|LazyModule
local FilePanel = lazy.access("diffview.scene.views.diff.file_panel", "FilePanel") ---@type FilePanel|LazyModule
local PerfTimer = lazy.access("diffview.perf", "PerfTimer") ---@type PerfTimer|LazyModule
local StandardView = lazy.access("diffview.scene.views.standard.standard_view", "StandardView") ---@type StandardView|LazyModule
local config = lazy.require("diffview.config") ---@module "diffview.config"
local debounce = lazy.require("diffview.debounce") ---@module "diffview.debounce"
local diff_fingerprint = lazy.require("diffview.diff_fingerprint") ---@module "diffview.diff_fingerprint"
local line_map = lazy.require("diffview.line_map") ---@module "diffview.line_map"
local utils = lazy.require("diffview.utils") ---@module "diffview.utils"
local vcs_utils = lazy.require("diffview.vcs.utils") ---@module "diffview.vcs.utils"
local File = lazy.access("diffview.vcs.file", "File") ---@type vcs.File|LazyModule
local GitAdapter = lazy.access("diffview.vcs.adapters.git", "GitAdapter") ---@type GitAdapter|LazyModule

local api = vim.api
local await = async.await
local fmt = string.format
local logger = DiffviewGlobal.logger
local pl = lazy.access(utils, "path") --[[@as PathLib ]]

local rev_lib = lazy.require("diffview.vcs.rev") ---@module "diffview.vcs.rev"
local RevType = lazy.access("diffview.vcs.rev", "RevType") ---@type RevType|LazyModule

local M = {}

local same_rev = lazy.access(rev_lib, "same_rev") --[[@as fun(a: Rev?, b: Rev?): boolean ]]

---@class DiffViewOptions
---@field show_untracked? boolean
---@field selected_file? string Path to the preferred initially selected file.
---@field selected_row? integer Row to position the cursor on after opening the selected file.
---@field rename_threshold? integer Per-view rename similarity threshold (0-100). Overrides |diffview-config-rename_threshold| for this view.

---@class DiffView : StandardView
---@operator call : DiffView
---@field adapter VCSAdapter
---@field rev_arg string
---@field path_args string[]
---@field left Rev
---@field right Rev
---@field options DiffViewOptions
---@field panel FilePanel
---@field commit_log_panel CommitLogPanel
---@field files FileDict
---@field file_idx integer
---@field merge_ctx? vcs.MergeContext
---@field initialized boolean
---@field valid boolean
---@field update_needed? boolean # Set by external listeners to force a refresh on next redraw.
---@field watcher uv_fs_poll_t # UV fs poll handle.
---@field _mark_baselines table<string, DiffView.MarkBaseline> # Keyed by `FilePanel.selection_key`.
---@field _fingerprint_memos table<string, diffview.DiffFingerprint.Memo> # Keyed by `FilePanel.selection_key`.
---@field _seen_stale table<string, true> # Files last reported as stale or expired, and not marked anew since. Keyed by `FilePanel.selection_key`.
---@field _marks_unchecked? boolean # `_check_marks` skipped a file whose baseline was still pending.
---@field _refreshing_marks? boolean # A `refresh_marks` pass is running.
---@field _refresh_marks_again? boolean # `refresh_marks` was called during a running pass.
---@field _goto_request? integer # Number of the newest `goto_location` call.
local DiffView = oop.create_class("DiffView", StandardView.__get())

---DiffView constructor
function DiffView:init(opt)
  self.valid = false
  self.files = FileDict()
  self.adapter = opt.adapter
  self.path_args = opt.path_args
  self.rev_arg = opt.rev_arg
  self.left = opt.left
  self.right = opt.right
  self.no_panel = opt.no_panel
  self.initialized = false
  self.is_loading = true
  self.options = opt.options or {}
  self.options.selected_file = self.options.selected_file
    and pl:chain(self.options.selected_file):absolute():relative(self.adapter.ctx.toplevel):get()

  self:super({
    panel = FilePanel(
      self.adapter,
      self.files,
      self.path_args,
      self.adapter:rev_to_panel_name(self.rev_arg, self.left, self.right)
    ),
  })

  self.attached_bufs = {}
  DiffView._seed_cursor_map_from_selection(self.cursor_map, self.options)

  self.emitter:on("file_open_post", utils.bind(self.file_open_post, self))
  self:_init_selection_events()
  self.valid = true
end

function DiffView:post_open()
  vim.cmd("redraw")

  self:init_event_listeners()

  self.commit_log_panel = CommitLogPanel(self, self.adapter, {
    name = fmt("diffview://%s/log/%d/%s", self.adapter.ctx.dir, self.tabpage, "commit_log"),
  })

  if config.get_config().watch_index and self.adapter:instanceof(GitAdapter.__get()) then
    local index_path = self.adapter.ctx.dir .. "/index"
    self.watcher = assert(vim.uv.new_fs_poll(), "Failed to create fs poll handle!")

    -- The git index always ends with a SHA-1 (20B) or SHA-256 (32B) checksum
    -- of the preceding content, so reading its trailing bytes gives a cheap
    -- content fingerprint. We use it to short-circuit spurious mtime updates
    -- where the index was rewritten but its content didn't actually change
    -- (e.g., another process touching the file, or git refreshing an empty
    -- stat diff). Without this guard, the 1 s poll can drive `update_files`
    -- repeatedly even when nothing of interest has changed, causing visible
    -- panel/diff flicker.
    local function read_index_trailer()
      local fd = vim.uv.fs_open(index_path, "r", 0)
      if not fd then
        return nil
      end
      local stat = vim.uv.fs_fstat(fd)
      if not stat then
        vim.uv.fs_close(fd)
        return nil
      end
      local offset = math.max(0, stat.size - 32)
      local data = vim.uv.fs_read(fd, 32, offset)
      vim.uv.fs_close(fd)
      return data
    end

    local last_trailer = read_index_trailer()
    local refreshing = false
    local change_during_refresh = false

    -- Snapshot the trailer *after* our own refresh completes so any writes
    -- the refresh triggered (e.g., `git diff --name-status` refreshing stat
    -- info on a dirty worktree) don't re-fire this watcher on the next
    -- tick and drive a 1 Hz feedback loop. Without this, an external
    -- process that modifies a tracked file (a backup/sync/auto-save tool)
    -- only has to dirty the worktree once: every subsequent diff refresh
    -- writes the index, which trips the watcher, which schedules another
    -- refresh, which writes the index again, indefinitely.
    --
    -- If a poll observed a *new* trailer while a refresh was in flight,
    -- `change_during_refresh` is set; in that case we must not absorb the
    -- post-refresh trailer (it may belong to an external write the UI
    -- hasn't reflected yet), so we re-schedule another refresh.
    local on_completion, start_refresh

    start_refresh = function()
      refreshing = true
      self:update_files(nil, function(err)
        -- `update_files_impl` invokes its callback with an `err` table on
        -- cancellation (view closing / off-tabpage) or git failure, and
        -- does *not* emit "files_updated" in those paths. Leaving
        -- `last_trailer` unchanged ensures the next poll tick re-detects
        -- the change and retries, instead of absorbing a trailer whose
        -- contents never made it to the UI.
        if err then
          refreshing = false
          change_during_refresh = false
          return
        end
        on_completion()
      end)
    end

    on_completion = function()
      -- `update_files_impl` emits "files_updated" *and* invokes the callback
      -- on success, so this fires twice per refresh. The `not refreshing`
      -- guard makes the second call a no-op.
      if not refreshing then
        return
      end
      refreshing = false
      if change_during_refresh then
        change_during_refresh = false
        -- Defer the follow-up via `vim.schedule` so the second `on_completion`
        -- call (whichever of the callback or emitter fires last) sees
        -- `refreshing = false` and hits the no-op guard above, instead of the
        -- synchronous `start_refresh()` flipping it back to true.
        vim.schedule(function()
          if not self.closing:check() and self:is_cur_tabpage() then
            start_refresh()
          end
        end)
      else
        last_trailer = read_index_trailer()
      end
    end

    -- "files_updated" fires on any successful refresh, not just the ones
    -- we initiated via `start_refresh`. We need to handle both:
    --
    --   * Watcher-initiated refreshes: route through `on_completion` so
    --     the `change_during_refresh` race is honoured. This also acts as
    --     belt-and-suspenders for `update_files`'s `debounce_trailing(100,
    --     ...)`, which silently drops intermediate calls' callbacks when
    --     several invocations coalesce within the debounce window.
    --   * Other refresh paths (the initial `self:update_files()` in the
    --     `vim.schedule` block below, the GitSignsChanged autocmd): these
    --     can rewrite the index and change the trailer, so we must absorb
    --     it here. Otherwise `last_trailer` stays stale and the next poll
    --     tick observes a "new" trailer, scheduling a redundant refresh.
    --
    -- The emitter passes a `FileDict`, which we drop via the wrapper;
    -- error/cancellation paths never emit "files_updated" and are handled
    -- by the `start_refresh` callback above.
    self.emitter:on("files_updated", function()
      if refreshing then
        on_completion()
      else
        last_trailer = read_index_trailer()
      end
    end)

    self.watcher:start(
      index_path,
      1000,
      vim.schedule_wrap(function(err)
        if err then
          return
        end
        local new_trailer = read_index_trailer()
        if new_trailer == last_trailer then
          return
        end
        if refreshing then
          -- An external change landed mid-refresh. Don't absorb it on
          -- completion; `on_completion` will chase it with another
          -- refresh.
          change_during_refresh = true
          return
        end
        if self:is_cur_tabpage() then
          start_refresh()
        else
          -- Off-tabpage: `update_files` would no-op anyway, so just absorb
          -- the new fingerprint to avoid re-firing on the same change until
          -- the user returns and triggers their own refresh.
          last_trailer = new_trailer
        end
      end)
    )

    -- Listen for gitsigns repository-changing actions (hunk stage/unstage/reset)
    -- to refresh the panel immediately instead of waiting for index polling.
    -- Unlike GitSignsUpdate (which fires on every buffer enter and caused
    -- spurious refreshes), GitSignsChanged only fires on actual repo changes.
    self._gitsigns_augroup =
      api.nvim_create_augroup("diffview_gitsigns_" .. self.tabpage, { clear = true })
    api.nvim_create_autocmd("User", {
      group = self._gitsigns_augroup,
      pattern = "GitSignsChanged",
      callback = function()
        if not self.closing:check() and self:is_cur_tabpage() then
          self:update_files()
        end
      end,
    })
  end

  vim.schedule(function()
    self:file_safeguard()
    if self.files:len() == 0 then
      self:update_files()
    else
      -- Files were pre-populated (e.g., by an integrating plugin via
      -- CDiffView). Clear the loading state so the panel can render.
      self.is_loading = false
      self.panel.is_loading = false
      self.panel:update_components()
      self.panel:render()
      self.panel:redraw()
      self.emitter:emit("files_updated", self.files)
    end
    self.ready = true
  end)
end

---@param e Event
---@param new_entry FileEntry
---@param old_entry FileEntry
---@diagnostic disable-next-line: unused-local
function DiffView:file_open_post(e, new_entry, old_entry)
  if new_entry.layout:is_nulled() then
    return
  end
  if new_entry.kind == "conflicting" then
    local file = new_entry.layout:get_main_win().file

    local count_conflicts = vim.schedule_wrap(function()
      local conflicts = vcs_utils.parse_conflicts(api.nvim_buf_get_lines(file.bufnr, 0, -1, false))

      new_entry.stats = new_entry.stats or {}
      new_entry.stats.conflicts = #conflicts

      self.panel:render()
      self.panel:redraw()
    end)

    count_conflicts()

    if file.bufnr and not self.attached_bufs[file.bufnr] then
      self.attached_bufs[file.bufnr] = true

      local work = debounce.throttle_trailing(
        1000,
        true,
        vim.schedule_wrap(function()
          if not self:is_cur_tabpage() or self.cur_entry ~= new_entry then
            self.attached_bufs[file.bufnr] = false
            return
          end

          count_conflicts()
        end)
      )

      api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
        buffer = file.bufnr,
        callback = function()
          if not self.attached_bufs[file.bufnr] then
            work:close()
            return true
          end

          work()
        end,
      })
    end
  end
end

---What a file's changes were when it was marked.
---@class DiffView.MarkBaseline
---@field fingerprint? string # `nil` while pending.
---@field stale? boolean # Whether the file was last found to be stale.

---Add baselines from the selection store, keeping any already recorded.
---@param fingerprints table<string, string>
function DiffView:_load_mark_baselines(fingerprints)
  self._mark_baselines = self._mark_baselines or {}
  for key, fingerprint in pairs(fingerprints) do
    if self.panel.selected_files[key] and not self._mark_baselines[key] then
      self._mark_baselines[key] = { fingerprint = fingerprint }
    end
  end
end

---Compute a fingerprint, treating an error like unreadable content.
---@param self DiffView
---@param request diffview.DiffFingerprint.Request
---@param memo diffview.DiffFingerprint.Memo?
---@param callback fun(fingerprint: string?, memo: diffview.DiffFingerprint.Memo?)
DiffView._compute_fingerprint = async.wrap(function(self, request, memo, callback)
  local ok, fingerprint, new_memo =
    async.pawait(diff_fingerprint.compute, self.adapter, request, memo)
  if not ok then
    logger:error("[DiffView] Failed to fingerprint a file: " .. tostring(fingerprint))
    callback(nil)
    return
  end
  callback(fingerprint, new_memo)
end, 4)

---@param self DiffView
---@param pending { key: string, baseline: DiffView.MarkBaseline, request: diffview.DiffFingerprint.Request }[]
DiffView._record_mark_baselines = async.void(function(self, pending)
  self._fingerprint_memos = self._fingerprint_memos or {}
  for _, item in ipairs(pending) do
    -- Reusing a memo would skip noticing a replacement, unless the content is
    -- too large to compare anyway. A file left without a baseline is queued
    -- again on each change of the marks.
    local memo = self._fingerprint_memos[item.key]
    local large = memo and not memo.fingerprint and memo or nil
    local fingerprint, new_memo = await(self:_compute_fingerprint(item.request, large))
    if new_memo and not new_memo.fingerprint then
      self._fingerprint_memos[item.key] = new_memo
    end
    item.baseline.fingerprint = fingerprint
    if not fingerprint and self._mark_baselines[item.key] == item.baseline then
      -- Let the next refresh adopt a baseline.
      self._mark_baselines[item.key] = nil
    end
  end
  await(async.scheduler())
  if self._marks_unchecked and not self.closing:check() then
    self._marks_unchecked = nil
    self:refresh_marks()
  end
  if self._save_selections then
    self._save_selections()
  elseif self.closing:check() and self._selection_scope_key then
    self:_save_late_fingerprints(pending)
  end
end)

---Save fingerprints that were still being computed when the view closed. The
---store may have changed since, so only add what it lacks.
---@param recorded { key: string, baseline: DiffView.MarkBaseline }[]
function DiffView:_save_late_fingerprints(recorded)
  local selection_store = require("diffview.selection_store")
  local keys, hide, fingerprints = selection_store.load(self._selection_scope_key)
  local added = false
  for _, item in ipairs(recorded) do
    if
      item.baseline.fingerprint
      -- The file may have been marked anew since.
      and self._mark_baselines[item.key] == item.baseline
      and not fingerprints[item.key]
      and vim.tbl_contains(keys, item.key)
    then
      fingerprints[item.key] = item.baseline.fingerprint
      added = true
    end
  end
  if added then
    selection_store.save(self._selection_scope_key, keys, hide, fingerprints)
  end
end

---Record what newly marked files look like, and forget unmarked ones. A
---baseline found stale whose flag was cleared belongs to a file marked anew.
function DiffView:_update_mark_baselines()
  local baselines = self._mark_baselines or {}
  self._mark_baselines = baselines
  self._seen_stale = self._seen_stale or {}
  local selected = self.panel.selected_files
  local stale_files = self.panel.stale_files
  for key, baseline in pairs(baselines) do
    if not selected[key] or (baseline.stale and not stale_files[key]) then
      baselines[key] = nil
      stale_files[key] = nil
    end
  end

  local pending = {}
  for _, file in self.panel.files:iter() do
    local key = FilePanel.selection_key(file)
    if selected[key] and not baselines[key] then
      -- The buffer holds what was reviewed. The file on disk may already have
      -- been rewritten. Once the user was told so, a buffer that is not on
      -- display no longer counts.
      local request = diff_fingerprint.request(file, {
        unmodified = self._seen_stale[key] and "displayed" or "loaded",
        marking = true,
      })
      self._seen_stale[key] = nil
      if request then
        baselines[key] = {}
        pending[#pending + 1] = { key = key, baseline = baselines[key], request = request }
      end
    end
  end
  if #pending > 0 then
    self:_record_mark_baselines(pending)
  end
end

---@class DiffView.MarkCheck
---@field file FileEntry
---@field key string
---@field baseline DiffView.MarkBaseline
---@field stale boolean

---Compare the marked files' changes with what they were when marked. Files that
---cannot be compared are left out.
---@param self DiffView
---@param callback fun(checks: DiffView.MarkCheck[])
DiffView._check_marks = async.wrap(function(self, callback)
  self._mark_baselines = self._mark_baselines or {}
  self._fingerprint_memos = self._fingerprint_memos or {}
  self._marks_unchecked = nil
  local checks = {}

  for _, file in ipairs(self.panel:get_selected_files()) do
    if self.closing:check() then
      break
    end
    local key = FilePanel.selection_key(file)
    local baseline = self._mark_baselines[key]
    local request = diff_fingerprint.request(file)
    if request and baseline and not baseline.fingerprint then
      self._marks_unchecked = true
    end
    if request and (baseline == nil or baseline.fingerprint) then
      local fingerprint, memo =
        await(self:_compute_fingerprint(request, self._fingerprint_memos[key]))
      await(async.scheduler())
      -- Kept even if this pass is superseded, so that the next one is faster.
      self._fingerprint_memos[key] = memo
      if self._refresh_marks_again then
        break
      end

      if fingerprint and self.panel.selected_files[key] then
        if baseline then
          checks[#checks + 1] = {
            file = file,
            key = key,
            baseline = baseline,
            stale = baseline.fingerprint ~= fingerprint,
          }
        elseif not self._mark_baselines[key] then
          -- A mark saved without a fingerprint: count from now.
          self._mark_baselines[key] = { fingerprint = fingerprint }
          if self._save_selections then
            self._save_selections()
          end
        end
      end
    end
  end

  callback(checks)
end)

---Act on checked marks: flag the stale ones, or unmark them when
---`file_panel.expire_marks` is set.
---@param checks DiffView.MarkCheck[]
function DiffView:_apply_mark_checks(checks)
  local expire = config.get_config().file_panel.expire_marks
  local stale_files = self.panel.stale_files
  local seen_stale = self._seen_stale or {}
  self._seen_stale = seen_stale
  local changed, expired = false, {}

  self.panel:batch_selection(function()
    for _, check in ipairs(checks) do
      -- The file may have been marked anew while others were checked.
      if self._mark_baselines[check.key] == check.baseline then
        seen_stale[check.key] = check.stale or nil
        if check.stale and expire then
          self.panel:deselect_file(check.file)
          expired[#expired + 1] = check.file.path
        elseif check.stale ~= (stale_files[check.key] or false) then
          stale_files[check.key] = check.stale or nil
          check.baseline.stale = check.stale
          changed = true
        end
      end
    end
  end)

  if (changed or #expired > 0) and self.panel:buf_loaded() then
    self.panel:render()
    self.panel:redraw()
    if self.panel.hide_selected then
      self.panel:reconstrain_cursor()
    end
  end
  if #expired > 0 then
    utils.info(("Changed since marked: %s"):format(table.concat(expired, ", ")))
  elseif changed then
    DiffviewGlobal.emitter:emit("selection_changed", self)
  end
end

---Update which marked files are stale.
---@param self DiffView
DiffView.refresh_marks = async.void(function(self)
  if self._refreshing_marks then
    self._refresh_marks_again = true
    return
  end
  self._refreshing_marks = true

  repeat
    self._refresh_marks_again = false
    local ok, checks = async.pawait(self._check_marks, self)
    await(async.scheduler())

    if not ok then
      logger:error("[DiffView] Failed to check marked files: " .. tostring(checks))
    elseif not (self.closing:check() or self._refresh_marks_again) then
      self:_apply_mark_checks(checks)
    end
  until not self._refresh_marks_again or self.closing:check()

  self._refreshing_marks = false
end)

---Wire up selection change events and, when enabled, persistence.
function DiffView:_init_selection_events()
  local conf = config.get_config()
  local persist = conf.persist_selections and conf.persist_selections.enabled

  if persist then
    local selection_store = require("diffview.selection_store")
    self._selection_scope_key = selection_store.scope_key(self.adapter.ctx.toplevel, self.rev_arg)

    -- Load previously saved selections and hide state.
    local saved, saved_hide, fingerprints = selection_store.load(self._selection_scope_key)
    for _, key in ipairs(saved) do
      self.panel.selected_files[key] = true
    end
    self:_load_mark_baselines(fingerprints)
    if saved_hide then
      self.panel.hide_selected = true
    end

    -- Debounced save (500ms trailing).
    self._save_selections = debounce.debounce_trailing(500, false, function()
      self:_save_selections_now()
    end)
  end

  -- Always wire the panel callback so the User event fires regardless of
  -- whether persistence is enabled.
  self.panel.on_selection_changed = function(_)
    self:_update_mark_baselines()
    if self._save_selections then
      self._save_selections()
    end
    DiffviewGlobal.emitter:emit("selection_changed", self)
  end
end

---Immediately persist current selections and hide state to disk.
function DiffView:_save_selections_now()
  if not self._selection_scope_key then
    return
  end
  local selection_store = require("diffview.selection_store")
  local keys = vim.tbl_keys(self.panel.selected_files)
  table.sort(keys)
  local fingerprints = {}
  for key, baseline in pairs(self._mark_baselines or {}) do
    if self.panel.selected_files[key] then
      fingerprints[key] = baseline.fingerprint
    end
  end
  selection_store.save(self._selection_scope_key, keys, self.panel.hide_selected, fingerprints)
end

---Replace the revision range for this view in-place and refresh the file
---list.  Existing file selections are preserved for files whose paths
---still appear in the new diff.
---
---NOTE: The underlying `update_files()` is gated on the view's tabpage
---being focused.  If this view is not in the current tabpage the state
---(rev_arg, left, right, scope key) will be updated immediately but the
---file list refresh will be deferred until the view regains focus.
---
---@param new_rev_arg string New revision argument (e.g. "abc123..def456").
---@param opts? { cached?: boolean, imply_local?: boolean, merge_base?: boolean }
function DiffView:set_revs(new_rev_arg, opts)
  opts = opts or {}
  local new_left, new_right = self.adapter:parse_revs(new_rev_arg, opts)
  if not (new_left and new_right) then
    logger:error("[DiffView] Failed to parse new rev arg: " .. tostring(new_rev_arg))
    return
  end

  -- Persist selections under the old scope key before switching.
  if self._save_selections then
    self:_save_selections_now()
  end

  -- Update the view identity.
  self.rev_arg = new_rev_arg
  self.left = new_left
  self.right = new_right
  self.panel.rev_pretty_name = self.adapter:rev_to_panel_name(new_rev_arg, self.left, self.right)

  -- Migrate selection persistence to the new scope key.
  if self._selection_scope_key then
    local selection_store = require("diffview.selection_store")
    local old_scope = self._selection_scope_key
    self._selection_scope_key = selection_store.scope_key(self.adapter.ctx.toplevel, new_rev_arg)

    -- If the new scope already has saved selections, merge them with the
    -- current in-memory set so nothing is lost.
    if old_scope ~= self._selection_scope_key then
      local saved, saved_hide, fingerprints = selection_store.load(self._selection_scope_key)
      for _, key in ipairs(saved) do
        self.panel.selected_files[key] = true
      end
      self:_load_mark_baselines(fingerprints)
      self.panel.hide_selected = saved_hide

      -- Persist under the new scope key so selections survive a restart.
      -- The update_files() machinery will trigger another save via
      -- prune_selections if any stale entries need removing.
      self:_save_selections_now()
    end
  end

  -- Refresh files.  The existing update_files machinery diffs old entries
  -- against new ones and replaces those whose revisions changed, which
  -- disposes stale buffers and lazily loads new content.
  self:update_files()
end

---Collect paths of file entries whose STAGE-rev sub-buffers have unsaved
---edits. `can_close` aborts a guarded close while any exist, so that an
---auto-close never discards edits the user has yet to apply to the index.
---@return string[]
function DiffView:_modified_stage_paths()
  local paths = {}
  for _, file in self.files:iter() do
    for _, f in ipairs(file.layout:files()) do
      if
        f.rev.type == RevType.STAGE
        and f.bufnr
        and api.nvim_buf_is_loaded(f.bufnr)
        and vim.bo[f.bufnr].modified
      then
        paths[#paths + 1] = file.path
        break
      end
    end
  end
  return paths
end

---Pre-flight gate for `close`: returns whether a guarded close would be
---allowed to proceed *now*, surfacing the same warning as `close` would on
---abort. Use this from callers that have visible side effects which must be
---ordered around the close (e.g. `goto_file_edit_close` navigates first and
---would otherwise strand the user if the close aborts).
---
---`opts.silent` suppresses that warning, for callers driven by events outside
---the user's control, which would otherwise report it on every one.
---@param opts? diffview.View.CloseOpts
---@return boolean ok
function DiffView:can_close(opts)
  opts = opts or {}
  local force = opts.force
  if force == nil then
    force = true
  end
  if force then
    return true
  end

  local modified = self:_modified_stage_paths()
  if #modified > 0 then
    if not opts.silent then
      utils.err(
        ("Stage buffer(s) have unsaved changes: %s. Use :DiffviewClose! to discard, or :write to apply to the index."):format(
          table.concat(modified, ", ")
        )
      )
    end
    return false
  end
  return true
end

---@override
---@param opts? diffview.View.CloseOpts # `force = true` (default) bypasses the
---unsaved-stage-edit check, mirroring the `:DiffviewClose!` semantics.
---`silent = true` aborts without reporting the unsaved edits.
---@return boolean closed # `false` if the close was aborted.
function DiffView:close(opts)
  if not self:can_close(opts) then
    return false
  end

  if not self.closing:check() then
    self.closing:send()

    -- Final save and clean up the debounced handle.
    if self._save_selections then
      self:_save_selections_now()
      self._save_selections:close()
      self._save_selections = nil
    end

    if self.watcher then
      self.watcher:stop()
      self.watcher:close()
    end

    if self._gitsigns_augroup then
      api.nvim_del_augroup_by_id(self._gitsigns_augroup)
    end

    for _, file in self.files:iter() do
      file:destroy()
    end

    -- Clean up LOCAL buffers created by diffview that the user didn't have open before.
    if config.get_config().clean_up_buffers then
      for bufnr, _ in pairs(File.created_bufs) do
        if api.nvim_buf_is_valid(bufnr) and not vim.bo[bufnr].modified then
          -- Only delete if not displayed in a window outside this tabpage.
          local dominated = true
          for _, winid in ipairs(utils.win_find_buf(bufnr, 0)) do
            if api.nvim_win_get_tabpage(winid) ~= self.tabpage then
              dominated = false
              break
            end
          end

          if dominated then
            pcall(api.nvim_buf_delete, bufnr, { force = false })
          end
        end

        File.created_bufs[bufnr] = nil
      end
    end

    self.commit_log_panel:destroy()
    DiffView.super_class.close(self)
  end
  return true
end

---Open the next file.
---@param highlight? boolean Bring the cursor to the file entry in the panel.
---@return FileEntry?
function DiffView:next_file(highlight)
  self:ensure_layout()

  if self:file_safeguard() then
    return
  end

  if self.files:len() > 1 or self.nulled then
    local cur = self.panel:next_file()

    if cur then
      if highlight or not self.panel:is_focused() then
        self.panel:highlight_file(cur)
      end

      self:_set_file(cur)

      return cur
    end
  end
end

---Open the previous file.
---@param highlight? boolean Bring the cursor to the file entry in the panel.
---@return FileEntry?
function DiffView:prev_file(highlight)
  self:ensure_layout()

  if self:file_safeguard() then
    return
  end

  if self.files:len() > 1 or self.nulled then
    local cur = self.panel:prev_file()

    if cur then
      if highlight or not self.panel:is_focused() then
        self.panel:highlight_file(cur)
      end

      self:_set_file(cur)

      return cur
    end
  end
end

---Set the active file.
---@param self DiffView
---@param file FileEntry
---@param focus? boolean Bring focus to the diff buffers.
---@param highlight? boolean|nil true=force highlight, false=suppress, nil=auto (highlight when panel not focused).
DiffView.set_file = async.void(function(self, file, focus, highlight)
  ---@diagnostic disable: invisible
  self:ensure_layout()

  if self:file_safeguard() or not file then
    return
  end

  for _, f in self.files:iter() do
    if f == file then
      self.panel:set_cur_file(file)

      if highlight ~= false and (highlight or not self.panel:is_focused()) then
        self.panel:highlight_file(file)
      end

      await(self:_set_file(file))

      if focus and not self.nulled and not self.closing:check() and self:is_cur_tabpage() then
        self.cur_layout:get_main_win():focus()
      end
    end
  end
  ---@diagnostic enable: invisible
end)

---Set the active file.
---@param self DiffView
---@param path string
---@param focus? boolean Bring focus to the diff buffers.
---@param highlight? boolean Bring the cursor to the file entry in the panel.
DiffView.set_file_by_path = async.void(function(self, path, focus, highlight)
  ---@type FileEntry
  for _, file in self.files:iter() do
    if file.path == path then
      await(self:set_file(file, focus, highlight))
      return
    end
  end
end)

---@class DiffView.GotoLocationOpts
---@field side? string # The symbol of the layout window to go to. Defaults to `"b"`, the new side.
---@field line? integer # 1-based. Defaults to 1.
---@field kind? vcs.FileKind # Defaults to the first section that lists the file.
---@field focus? boolean # Move focus to the window. Defaults to true.

---@class DiffView.Location
---@field winid integer
---@field bufnr integer
---@field line integer # Where the cursor was put.
---@field exact boolean # `false` when the requested line isn't shown, so that `line` is only the nearest place to it.

---Resolve a line of `side` to a window of the current layout.
---@param side string
---@param line integer
---@return DiffView.Location?
function DiffView:_resolve_location(side, line)
  local layout = self.cur_layout --[[@as Diff1Inline|Diff2 ]]
  local entry_layout = self.cur_entry.layout --[[@as Diff1Raw ]]
  local exact = true

  if entry_layout._b_substituted then
    -- The only window, `b`, shows the old side of a deleted file.
    if side ~= "a" then
      return nil
    end
    side = "b"
  elseif side == "a" and not layout.a then
    -- The inline layout has no window for the old side, whose deleted lines
    -- are virtual text. Go to where the line is, or was, in the new side.
    local old_lines = layout._cached_old_lines ---@type string[]?
    local main = layout:get_main_win()
    if not (old_lines and #old_lines > 0 and main.file and main.file:is_valid()) then
      return nil
    end
    local new_lines = main.file.nulled and {}
      or api.nvim_buf_get_lines(main.file.bufnr --[[@as integer ]], 0, -1, false)
    line = line_map.between(old_lines, new_lines, math.min(line, #old_lines))
    side, exact = "b", false
  end

  if not vim.tbl_contains(layout.symbols, side) then
    return nil
  end
  local win = layout[side] ---@type Window?
  if not (win and win.id and api.nvim_win_is_valid(win.id)) then
    return nil
  end
  -- The null buffer also stands in for binary content and failed loads.
  if not win.file or (win:is_nulled() and (exact or not win.file.nulled)) then
    return nil
  end

  local bufnr = api.nvim_win_get_buf(win.id)
  local clamped = math.max(1, math.min(line, api.nvim_buf_line_count(bufnr)))
  return { winid = win.id, bufnr = bufnr, line = clamped, exact = exact and clamped == line }
end

---Open a file and put the cursor on a line of one of its sides.
---@param self DiffView
---@param path string
---@param opts DiffView.GotoLocationOpts
---@param callback fun(location?: DiffView.Location, err?: string)
DiffView.goto_location = async.void(function(self, path, opts, callback)
  if self.closing:check() or not self:is_cur_tabpage() then
    callback(nil, ("The diff view is not current, so could not open: %s"):format(path))
    return
  end

  local target ---@type FileEntry?
  for _, file in self.files:iter() do
    if file.path == path and (opts.kind == nil or file.kind == opts.kind) then
      target = file
      break
    end
  end
  if not target then
    callback(nil, ("Not in this diff: %s"):format(path))
    return
  end

  -- Requests for the same file share one open, and may resume in any order.
  local request = (self._goto_request or 0) + 1
  self._goto_request = request

  -- `set_file` leaves the panel cursor alone while the panel has focus.
  local take_focus = opts.focus ~= false
  local ok, err = async.pawait(self.set_file, self, target, false, take_focus or nil)
  await(async.scheduler())
  if not ok then
    logger:error(err)
    callback(nil, ("Could not open: %s"):format(path))
    return
  end
  -- Opening a file is abandoned when another is requested meanwhile, or the
  -- view is closed or left.
  if
    self._goto_request ~= request
    or self.closing:check()
    or not self:is_cur_tabpage()
    or self.cur_entry ~= target
  then
    callback(nil, ("Could not open: %s"):format(path))
    return
  end

  local side = opts.side or "b"
  local location = self:_resolve_location(side, opts.line or 1)
  if not location then
    callback(nil, ("Side '%s' is not shown for: %s"):format(side, path))
    return
  end

  api.nvim_win_call(location.winid, function()
    api.nvim_win_set_cursor(0, { location.line, 0 })
    vim.cmd("normal! zvzz")
  end)
  if take_focus then
    api.nvim_set_current_win(location.winid)
  end
  callback(location)
end)

---Get an updated list of files.
---@param self DiffView
---@param callback fun(err?: string[], files: FileDict)
DiffView.get_updated_files = async.wrap(function(self, callback)
  vcs_utils.diff_file_list(self.adapter, self.left, self.right, self.path_args, self.options, {
    default_layout = DiffView.get_default_layout(),
    merge_layout = DiffView.get_default_merge_layout(),
  }, callback)
end)

---Seed `cursor_map` from `--selected-row`/`--selected-file` so the first-open
---listener handles it the same as session-restored state. `winrestview` (the
---consumer in `restore_main_view`) clamps the upper bound; we clamp the
---lower at 1 so non-positive rows don't reach `nvim_win_set_cursor`.
---@param cursor_map table<string, StandardView.CarryState>
---@param options DiffViewOptions
function DiffView._seed_cursor_map_from_selection(cursor_map, options)
  if options.selected_row and options.selected_file then
    cursor_map[options.selected_file] = { winview = { lnum = math.max(1, options.selected_row) } }
  end
end

---Determine whether to focus the diff window on initial open.
---@param next_file FileEntry?
---@return boolean
function DiffView:_should_focus_diff(next_file)
  if self.initialized then
    return false
  end
  local conf = config.get_config()
  local view_conf = next_file and next_file.kind == "conflicting" and conf.view.merge_tool
    or conf.view.default
  return view_conf.focus_diff
end

-- Update the file list, including stats and status for all files.
--
-- When `opts.force` is true, entries that would otherwise be updated in place
-- are replaced (destroyed and recreated) when they include a STAGE-rev side,
-- discarding any unsaved edits in those stage buffers. This powers
-- `actions.refresh_files({ force = true })`. LOCAL working-tree buffers are
-- unaffected.
local update_files_impl = debounce.debounce_trailing(
  100,
  true,
  ---@param self DiffView
  ---@param opts { force?: boolean }
  ---@param callback fun(err?: string[])
  async.wrap(function(self, opts, callback)
    -- Never update if the view is closing (prevents coroutine failure from race conditions).
    if self.closing:check() then
      callback({ "The update was cancelled." })
      return
    end

    await(async.scheduler())

    -- Never update unless the view is in focus
    if self.closing:check() or self.tabpage ~= api.nvim_get_current_tabpage() then
      callback({ "The update was cancelled." })
      return
    end

    ---@type PerfTimer
    local perf = PerfTimer("[DiffView] Status Update")
    self:ensure_layout()

    local new_left, new_right = self.adapter:refresh_revs(self.rev_arg, self.left, self.right)
    if new_left and new_right then
      self.left = new_left
      self.right = new_right
    end
    perf:lap("refreshed revs")

    -- If left is tracking HEAD: Update HEAD rev.  This applies regardless
    -- of the right side's type, since a cached/staged view (right = STAGE)
    -- also needs its left refreshed when HEAD moves.
    local new_head
    if self.left.track_head then
      new_head = self.adapter:head_rev()
      if new_head and self.left.commit ~= new_head.commit then
        self.left = new_head
      else
        new_head = nil
      end
      perf:lap("updated head rev")
    end

    -- Recompute the panel label unconditionally: adapter-resolved metadata
    -- (e.g., a jj change description) can shift even when `left`/`right`
    -- are structurally unchanged, e.g., `jj describe` on `@` rewrites the
    -- description but leaves the LOCAL rev's `object_name()` fixed at
    -- "UNKNOWN", so `refresh_revs` returns nil for that case. Placed after
    -- the head-rev update so a HEAD move is reflected in the label too.
    self.panel.rev_pretty_name = self.adapter:rev_to_panel_name(self.rev_arg, self.left, self.right)
    perf:lap("updated rev label")

    local index_stat = pl:stat(pl:join(self.adapter.ctx.dir, "index"))

    ---@type string[]?, FileDict
    local err, new_files = await(self:get_updated_files())
    await(async.scheduler())

    if err then
      utils.err("Failed to update files in a diff view!", true)
      logger:error("[DiffView] Failed to update files!")
      self.is_loading = false
      self.panel.is_loading = false
      self.panel:render()
      self.panel:redraw()
      callback(err)
      return
    end

    -- Stop the update if the view is closing or no longer in focus.
    if self.closing:check() or self.tabpage ~= api.nvim_get_current_tabpage() then
      callback({ "The update was cancelled." })
      return
    end

    perf:lap("received new file list")

    local prev_cur_file = self.panel.cur_file

    local files = {
      { cur_files = self.files.conflicting, new_files = new_files.conflicting },
      { cur_files = self.files.working, new_files = new_files.working },
      { cur_files = self.files.staged, new_files = new_files.staged },
    }

    for _, v in ipairs(files) do
      -- We diff the old file list against the new file list in order to find
      -- the most efficient way to morph the current list into the new. This
      -- way we avoid having to discard and recreate buffers for files that
      -- exist in both lists.
      ---@param aa FileEntry
      ---@param bb FileEntry
      local diff = Diff(v.cur_files, v.new_files, function(aa, bb)
        return aa.path == bb.path and aa.oldpath == bb.oldpath
      end)

      local script = diff:create_edit_script()
      local ai = 1
      local bi = 1

      for _, opr in ipairs(script) do
        if opr == EditToken.NOOP then
          local old_file = v.cur_files[ai]
          local new_file = v.new_files[bi]

          -- Guard against nil entries that can occur during async race conditions (#395).
          if old_file and new_file then
            local replace_noop = self.adapter:force_entry_refresh_on_noop(self.left, self.right)

            -- Force-refresh recreates buffers for entries that include a
            -- STAGE-rev side. STAGE buffers are diffview-virtual: edits to
            -- them only apply to the index when the user runs `:write`, so
            -- discarding unsaved edits here matches the documented
            -- semantics of `actions.refresh_files({ force = true })`.
            -- LOCAL buffers are intentionally excluded (the user can
            -- `:edit!` them via the standard Vim mechanism), and
            -- COMMIT/HEAD buffers have no editable state to drop.
            if not replace_noop and opts.force then
              for _, f in ipairs(old_file.layout:all_files()) do
                if f.rev.type == RevType.STAGE then
                  replace_noop = true
                  break
                end
              end
            end

            -- Even with a stable path, rev endpoints can change on refresh
            -- (e.g. symbolic revs like `master...@`). Replace the entry so
            -- the displayed content comes from the latest rev pair.
            if not replace_noop then
              replace_noop = not (
                same_rev(utils.tbl_access(old_file, "revs.a"), utils.tbl_access(new_file, "revs.a"))
                and same_rev(
                  utils.tbl_access(old_file, "revs.b"),
                  utils.tbl_access(new_file, "revs.b")
                )
                and same_rev(
                  utils.tbl_access(old_file, "revs.c"),
                  utils.tbl_access(new_file, "revs.c")
                )
                and same_rev(
                  utils.tbl_access(old_file, "revs.d"),
                  utils.tbl_access(new_file, "revs.d")
                )
              )
            end

            -- A status change can flip a side's nulled state even when the
            -- revs are identical (e.g. unstaging a newly added file: the
            -- working entry goes "M" -> "?" and its a-side no longer has a
            -- stage-0 blob). The NOOP path only copies `status` onto the old
            -- entry; the Files' `nulled` flags are fixed at construction, so
            -- the old a-side would keep showing — and try to reload — a blob
            -- that no longer exists. Replace the entry instead.
            if not replace_noop then
              for _, sym in ipairs({ "a", "b", "c", "d" }) do
                local of = old_file.layout:get_file_for(sym)
                local nf = new_file.layout:get_file_for(sym)

                if (of and of.nulled or false) ~= (nf and nf.nulled or false) then
                  replace_noop = true
                  break
                end
              end
            end

            if replace_noop then
              -- Preserve the user's cycled/set layout across the refresh:
              -- `get_updated_files` always builds new entries with the config
              -- default, so without this the layout silently resets to the
              -- default whenever `force_entry_refresh_on_noop` fires (jj on
              -- any LOCAL-touching range: every tab_enter, focus_gained, poll,
              -- or explicit `R` refresh).
              if new_file.layout.class ~= old_file.layout.class then
                new_file:convert_layout(old_file.layout.class --[[@as Layout ]])
              end

              if self.panel.cur_file == old_file then
                self.panel:set_cur_file(new_file)
              end

              old_file:destroy(true)
              v.cur_files[ai] = new_file
            else
              -- Update status and stats
              local a_stats = old_file.stats
              local b_stats = new_file.stats

              if a_stats then
                old_file.stats = vim.tbl_extend("force", a_stats, b_stats or {})
              else
                old_file.stats = new_file.stats
              end

              -- An LFS smudge toggle replaces `stats.{additions,deletions}`
              -- with content-level counts. The merge above would clobber
              -- those with the fresh raw pointer-level numstat while the
              -- buffers remain smudged, so re-overwrite with the smudged
              -- counts and promote the new raw numstat to the toggle-off
              -- baseline. Content-level stats will drift from the actual
              -- buffer contents until the next explicit toggle; refreshing
              -- them in place would require re-running `recompute_stats`
              -- here, which is out of scope.
              if old_file.lfs_smudge and a_stats and old_file.stats then
                old_file.stats.additions = a_stats.additions
                old_file.stats.deletions = a_stats.deletions
                if b_stats then
                  old_file._lfs_prev_stats = {
                    additions = b_stats.additions,
                    deletions = b_stats.deletions,
                  }
                end
              end

              old_file.status = new_file.status

              -- Propagate verified conflict-stage metadata so a subsequent
              -- `conflict_choose_side` can authorize deletion when the
              -- initial `tracked_files` probe missed a nulled side (e.g.
              -- an unmerged-stage probe failure that `File:create_buffer`
              -- later filled in via the fallback stage check). The entry
              -- is reused only when per-file `nulled` flags still agree,
              -- so `nulled_sides` and `_stage_verified` are the metadata
              -- that can go from stale to fresh without triggering a
              -- replace.
              old_file.nulled_sides = new_file.nulled_sides
              for _, sym in ipairs({ "a", "b", "c", "d" }) do
                local of = old_file.layout:get_file_for(sym)
                local nf = new_file.layout:get_file_for(sym)
                if of and nf then
                  of._stage_verified = nf._stage_verified
                end
              end

              old_file:validate_stage_buffers(index_stat)

              if new_head then
                old_file:update_heads(new_head)
              end

              -- Give the adapter a chance to refresh LOCAL buffer content in
              -- place. Jj rewrites working-copy files even when the LOCAL
              -- rev's `object_name()` is stable (it's always "UNKNOWN"), so
              -- `refresh_revs` can't catch that drift and the NOOP branch
              -- would otherwise leave the LOCAL side showing stale content.
              -- `on_local_buffer_reused` is a no-op for adapters that don't
              -- rewrite working-copy files (git, hg).
              for _, f in ipairs(old_file.layout:all_files()) do
                if f.rev.type == RevType.LOCAL and f.bufnr and api.nvim_buf_is_valid(f.bufnr) then
                  -- LOCAL buffers routed through `diffview://` (LFS
                  -- pointer-view, or `_lfs_smudge_from_pointer`, or
                  -- oversized-smudged fallback) are cached snapshots:
                  -- `on_local_buffer_reused` doesn't repopulate them, so
                  -- the pointer `oid`/`size` or the smudged content keeps
                  -- showing stale after a working-tree edit. Dispose so
                  -- the next `create_buffer` regenerates fresh bytes.
                  if vim.b[f.bufnr].diffview_loaded then
                    f:dispose_buffer()
                  else
                    self.adapter:on_local_buffer_reused(f.bufnr)
                  end
                end
              end
            end
          end

          ai = ai + 1
          bi = bi + 1
        elseif opr == EditToken.DELETE then
          local cur_file = v.cur_files[ai]
          if cur_file then
            if self.panel.cur_file == cur_file then
              local file_list = self.panel:ordered_file_list()
              if file_list[1] == self.panel.cur_file then
                self.panel:set_cur_file(nil)
              else
                self.panel:set_cur_file(self.panel:prev_file())
              end
            end

            cur_file:destroy()
            table.remove(v.cur_files, ai)
          end
        elseif opr == EditToken.INSERT then
          local new_file = v.new_files[bi]
          if new_file then
            table.insert(v.cur_files, ai, new_file)
            ai = ai + 1
          end
          bi = bi + 1
        elseif opr == EditToken.REPLACE then
          local cur_file = v.cur_files[ai]
          local new_file = v.new_files[bi]

          if cur_file then
            if self.panel.cur_file == cur_file then
              local file_list = self.panel:ordered_file_list()
              if file_list[1] == self.panel.cur_file then
                self.panel:set_cur_file(nil)
              else
                self.panel:set_cur_file(self.panel:prev_file())
              end
            end

            cur_file:destroy()
          end

          if new_file then
            v.cur_files[ai] = new_file
          end
          ai = ai + 1
          bi = bi + 1
        end
      end
    end

    perf:lap("updated file list")

    self.merge_ctx = next(new_files.conflicting) and self.adapter:get_merge_context() or nil

    if self.merge_ctx then
      for _, entry in ipairs(self.files.conflicting) do
        entry:update_merge_context(self.merge_ctx)
      end
    end

    FileEntry.update_index_stat(self.adapter, index_stat)
    self.files:update_file_trees()
    self.panel:update_components()
    -- Clear the loading state before rendering so the first paint shows
    -- the file list directly rather than another frame of "Fetching
    -- changes...". `redraw()` (via `renderer.render()`) then populates
    -- the file components' `lstart`/`lend`/`height` fields that
    -- `reconstrain_cursor` (below) relies on to clamp the cursor row.
    self.is_loading = false
    self.panel.is_loading = false
    self.panel:render()
    self.panel:redraw()
    perf:lap("panel redrawn")
    self.panel:reconstrain_cursor()

    local prev_panel_cur_file = self.panel.cur_file

    if utils.vec_indexof(self.panel:ordered_file_list(), self.panel.cur_file) == -1 then
      self.panel:set_cur_file(nil)
    end

    -- Set initially selected file
    if not self.initialized and self.options.selected_file then
      for _, file in self.files:iter() do
        if file.path == self.options.selected_file then
          self.panel:set_cur_file(file)
          break
        end
      end
    end

    -- Re-render only when the two blocks above actually changed `cur_file`,
    -- so the panel's active-file highlight matches the file `set_file` is
    -- about to open. In the common refresh path `cur_file` is unchanged
    -- and the earlier render still reflects the correct state.
    if self.panel.cur_file ~= prev_panel_cur_file then
      self.panel:render()
      self.panel:redraw()
    end

    local next_file = self.panel.cur_file or self.panel:next_file()

    -- Only re-open the current entry when something actually changed:
    -- first init, cur_file identity changed, or buffers were invalidated.
    local needs_reopen = not self.initialized
      or next_file ~= prev_cur_file
      or next_file ~= self.cur_entry
      or self.nulled
      or not (self.cur_layout and self.cur_layout:is_valid() and self.cur_layout:is_files_loaded())

    if needs_reopen then
      local focus = self:_should_focus_diff(next_file)
      self:set_file(next_file, focus, not self.initialized or nil)
    elseif self.cur_layout and self.cur_layout:instanceof(Diff1Inline.__get()) then
      local layout = self.cur_layout --[[@as Diff1Inline ]]
      layout:reload_old_side()
    end

    -- Cursor positioning lives in the `file_open_new` listener; setting
    -- it here races the async file open and gets overwritten.

    self.update_needed = false
    perf:time()
    logger:lvl(5):debug(perf)
    logger:fmt_info(
      "[%s] Completed update for %d files successfully (%.3f ms)",
      self.class:name(),
      self.files:len(),
      perf.final_time
    )
    self.emitter:emit("files_updated", self.files)

    callback()
  end)
)

---Refresh the file list. See `update_files_impl` above for the heavy lifting.
---
---Normalizes args so legacy `update_files(callback)` callers don't trip the
---new `(opts, callback)` shape: a function in the `opts` slot is treated as
---the callback, and any non-table `opts` is coerced to an empty table.
---@param opts? { force?: boolean }|fun(err?: string[])
---@param callback? fun(err?: string[])
function DiffView:update_files(opts, callback)
  if type(opts) == "function" and callback == nil then
    opts, callback = nil, opts
  end
  if type(opts) ~= "table" then
    opts = {}
  end
  return update_files_impl(self, opts, callback)
end

---Ensures there are files to load, and loads the null buffer otherwise.
---@return boolean
function DiffView:file_safeguard()
  if self.files:len() == 0 then
    local cur = self.panel.cur_file

    if cur then
      cur.layout:detach_files()
    end

    self:_null_layout()

    return true
  end
  return false
end

function DiffView:on_files_staged(callback)
  self.emitter:on(EventName.FILES_STAGED, callback)
end

function DiffView:init_event_listeners()
  local listeners = require("diffview.scene.views.diff.listeners")(self)
  for event, callback in pairs(listeners) do
    self.emitter:on(event, callback)
  end

  -- Forward to global emitter so the User autocmd bridge can pick it up.
  self.emitter:on(EventName.FILES_STAGED, function(_, view)
    DiffviewGlobal.emitter:emit("files_staged", view)
  end)
end

---Infer the current selected file. If the file panel is focused: return the
---file entry under the cursor. Otherwise return the file open in the view.
---Returns nil if no file is open in the view, or there is no entry under the
---cursor in the file panel.
---@param allow_dir? boolean Allow directory nodes from the file tree.
---@return (FileEntry|DirData)?
function DiffView:infer_cur_file(allow_dir)
  if self.panel:is_focused() then
    ---@type any
    local item = self.panel:get_item_at_cursor()
    if not item then
      return
    end
    if not allow_dir and type(item.collapsed) == "boolean" then
      return
    end

    return item
  else
    return self.panel.cur_file
  end
end

---Check whether or not the instantiation was successful.
---@return boolean
function DiffView:is_valid()
  return self.valid
end

M.DiffView = DiffView

return M
