local async = require("diffview.async")
local lazy = require("diffview.lazy")

local EventName = lazy.access("diffview.events", "EventName") ---@type EventName|LazyModule
local RevType = lazy.access("diffview.vcs.rev", "RevType") ---@type RevType|LazyModule
local actions = lazy.require("diffview.actions") --[[@as DiffviewActions ]]
local config = lazy.require("diffview.config") ---@module "diffview.config"
local lib = lazy.require("diffview.lib") ---@module "diffview.lib"
local utils = lazy.require("diffview.utils") ---@module "diffview.utils"
local vcs_utils = lazy.require("diffview.vcs.utils") ---@module "diffview.vcs.utils"

local api = vim.api
local await = async.await

---Find the nearest file that is not excluded, searching forward first.
---@param files FileEntry[]
---@param anchor FileEntry?
---@param excluded fun(file: FileEntry): boolean
---@return FileEntry?
local function find_visible_neighbor(files, anchor, excluded)
  local idx = anchor and utils.vec_indexof(files, anchor) or -1
  if idx == -1 then
    return
  end

  for i = idx + 1, #files do
    if not excluded(files[i]) then
      return files[i]
    end
  end
  for i = idx - 1, 1, -1 do
    if not excluded(files[i]) then
      return files[i]
    end
  end
end

---Find the unmarked or stale file closest to the contiguous block of `anchors` in the
---panel's file list, alternating down then up by increasing distance (ties
---prefer down).
---@param panel FilePanel
---@param anchors FileEntry[]
---@return FileEntry?
local function find_nearest_unmarked(panel, anchors)
  local files = panel:ordered_file_list()
  local anchor_set = {} ---@type table<FileEntry, true>
  for _, f in ipairs(anchors) do
    anchor_set[f] = true
  end
  local lo, hi
  for i, f in ipairs(files) do
    if anchor_set[f] then
      lo = lo or i
      hi = i
    end
  end
  if not lo then
    return
  end

  for d = 1, #files do
    local down, up = files[hi + d], files[lo - d]
    if not down and not up then
      return
    end
    if down and (not panel:is_selected(down) or panel:is_stale(down)) then
      return down
    end
    if up and (not panel:is_selected(up) or panel:is_stale(up)) then
      return up
    end
  end
end

---Trigger context for the `auto_close_on_empty` policy.
---@class AutoCloseOpts
---@field silent? boolean Abort without reporting unsaved stage edits.
---@field conflict_resolved? boolean The user just resolved a merge conflict.

---Move the cursor to the panel's repository path when filtering leaves no
---selectable file rows.
---@param panel FilePanel
local function reconstrain_empty_panel(panel)
  if #panel:ordered_file_list() == 0 then
    panel:reconstrain_cursor()
  end
end

---@param view DiffView
return function(view)
  -- Set while a guarded `auto_close_on_empty` close aborted on a dirty stage
  -- buffer, so the next stage save retries the same gate silently.
  local auto_close_pending = nil
  -- Latched once this view surfaces a conflict, so index-less adapters (where
  -- a resolved file lands in `working` rather than leaving the view) only
  -- auto-close after a merge was actually resolved here.
  local had_conflicts = false
  -- Latched once this view holds at least one file, so `auto_close_on_empty`
  -- only closes views that transitioned to empty rather than views opened
  -- against an already-empty comparison.
  local had_files = false

  ---Run the `auto_close_on_empty` policy. Closes the view when stage buffers
  ---are clean AND either:
  ---  (a) the view holds no files at all. Staged entries are still shown, so
  ---      they keep the view open; or
  ---  (b) `opts.conflict_resolved` on an index-less adapter (jj): the view
  ---      previously surfaced conflicts, i.e. a merge was actually resolved
  ---      here. A resolved file stays in `working` as the resolution
  ---      artifact, so emptiness cannot be the gate for that trigger. Every
  ---      other trigger gates on emptiness for jj too, since the latch stays
  ---      set for the life of the view and would otherwise close it on an
  ---      unrelated refresh.
  ---If the guarded close aborts, flag a retry so the next stage save (via
  ---`buf_write_post`) re-evaluates the gate silently.
  ---
  ---`opts.silent` is for triggers that fire outside the user's control: a
  ---refresh, or the BufWritePost retry, which runs on every save in the
  ---session without buffer context. Those would otherwise report the unsaved
  ---stage edits again on each one while a stage buffer stays dirty.
  ---@param opts? AutoCloseOpts
  local function maybe_auto_close(opts)
    opts = opts or {}
    auto_close_pending = nil

    if not config.get_config().auto_close_on_empty then
      return
    end
    if #view.files.conflicting ~= 0 then
      return
    end
    -- See docstring: a conflict resolved on an index-less adapter gates on
    -- `had_conflicts`, so that an unrelated diff view doesn't auto-close on
    -- the first save; everything else gates on emptiness.
    if opts.conflict_resolved and not view.adapter:has_staging() then
      if not had_conflicts then
        return
      end
    elseif view.files:len() ~= 0 then
      return
    end
    if view:close({ force = false, silent = opts.silent }) ~= false then
      lib.dispose_view(view)
    else
      auto_close_pending = true
    end
  end

  ---Run `maybe_auto_close` once no `set_file` is in flight. Tearing down the
  ---layout while one is running crashes `sync_scroll` on the freed window ids.
  ---@param opts? AutoCloseOpts
  local function close_when_idle(opts)
    local in_flight = view:set_file_in_flight()
    if in_flight and not in_flight:is_done() then
      vim.defer_fn(function()
        close_when_idle(opts)
      end, 20)
      return
    end
    maybe_auto_close(opts)
  end

  return {
    tab_enter = function()
      local file = view.panel.cur_file
      if file then
        -- Suppress highlight_file to avoid expanding collapsed directories;
        -- the panel cursor is restored separately below.
        view:set_file(file, false, false)
      end

      if view.panel.highlight_pending then
        -- The saved row may hold another file now.
        view.panel:highlight_cur_file()
      else
        view:restore_panel_cursor()
      end

      if view.ready then
        view:update_files()
      end
    end,
    tab_leave = function()
      local file = view.panel.cur_file
      view:save_panel_cursor()

      if file then
        file.layout:detach_files()
      end
    end,
    buf_write_post = function()
      -- Saving a stage buffer clears the dirty flag that aborted a previous
      -- guarded auto-close; retry afterwards so `auto_close_on_empty` doesn't
      -- strand the user in an empty view. Use the silent path: the original
      -- action already warned when the close was first deferred, and
      -- BufWritePost fires for every save (any buffer, any tab), so a
      -- non-silent retry would re-warn on every unrelated save until the
      -- stage buffer is finally saved.
      --
      -- The retry must run *after* the `update_files` refresh so a save that
      -- reintroduces file entries (e.g. user edited a tracked file) is
      -- reflected in `view.files` before the gate is re-evaluated; otherwise
      -- the close would fire against pre-refresh state.
      -- Only the staging adapter path can defer: jj has no stage buffers to
      -- be dirty, so `conflict_resolved` never reaches the retry. A plain
      -- silent close is enough to re-evaluate the gate.
      local function retry_auto_close()
        if auto_close_pending then
          maybe_auto_close({ silent = true })
        end
      end

      if view.adapter:has_local(view.left, view.right) then
        view.update_needed = true
        if api.nvim_get_current_tabpage() == view.tabpage then
          view:update_files(nil, retry_auto_close)
          return
        end
      end

      -- No refresh scheduled (different tabpage, or this view's range doesn't
      -- track local). The file list can't change from this save, so a sync
      -- retry is safe.
      retry_auto_close()
    end,
    file_open_new = function(_, entry)
      -- `file_open_new` is bridged via `DiffviewGlobal.emitter` →
      -- current view's emitter, so while multiple views are restoring
      -- in parallel an event from view A can arrive bound to view B's
      -- closure. Drop events that aren't ours.
      if view.cur_entry ~= entry then
        return
      end

      -- Session-restored entries: replay the saved cursor + viewport
      -- instead of jumping to the first hunk. `restore_main_view` is
      -- one-shot, so re-visits in the same nvim run fall through.
      if view:restore_main_view(entry.path) then
        -- Per-invocation `--selected-row` is an explicit "land me here"
        -- request, so it focuses the main diff window on the targeted
        -- file regardless of `focus_diff`. Session restore reuses the
        -- `cursor_map` plumbing but must not yank focus, so we
        -- discriminate by `selected_row`: only the CLI path sets it.
        local opts = view.options
        if opts and opts.selected_row and opts.selected_file == entry.path then
          local win = view.cur_layout and view.cur_layout:get_main_win()
          if win and win.id and api.nvim_win_is_valid(win.id) then
            api.nvim_set_current_win(win.id)
          end
          opts.selected_row = nil
        end
        return
      end
      actions.jump_to_first_change(view)
    end,
    ---@diagnostic disable-next-line: unused-local
    files_updated = function(_, files)
      view.initialized = true
      -- File entries may be replaced on update; prune stale selections.
      view.panel:prune_selections()
      view:refresh_marks()
      -- Latch for the index-less conflict-resolved branch of `maybe_auto_close`.
      if #view.files.conflicting > 0 then
        had_conflicts = true
      end
      if view.files:len() > 0 then
        had_files = true
        return
      end

      if not had_files or not config.get_config().auto_close_on_empty then
        return
      end

      -- Any update can empty the view, e.g., a commit landing while it is
      -- open. The update is still mid-flight here, so the close waits for it
      -- to settle.
      vim.schedule(function()
        close_when_idle({ silent = true })
      end)
    end,
    close = function()
      if view.panel:is_focused() then
        view.panel:close()
      elseif view:is_cur_tabpage() then
        -- Don't close the view if a floating window is focused; the float's
        -- own close listener should handle it.
        local win_conf = api.nvim_win_get_config(0)
        if win_conf.relative == "" then
          view:close({ force = false })
        end
      end
    end,
    select_first_entry = function()
      local files = view.panel:ordered_file_list()
      if files and #files > 0 then
        view:set_file(files[1], false, true)
      end
    end,
    select_last_entry = function()
      local files = view.panel:ordered_file_list()
      if files and #files > 0 then
        view:set_file(files[#files], false, true)
      end
    end,
    select_next_entry = function()
      view:next_file(true)
    end,
    select_prev_entry = function()
      view:prev_file(true)
    end,
    next_entry = function()
      view.panel:highlight_next_file()
    end,
    prev_entry = function()
      view.panel:highlight_prev_file()
    end,
    select_entry = function()
      if view.panel:is_open() then
        ---@type any
        local item = view.panel:get_item_at_cursor()
        if item then
          if type(item.collapsed) == "boolean" then
            view.panel:toggle_item_fold(item)
          else
            view:set_file(item, false)
          end
        end
      end
    end,
    toggle_select_entry = function()
      if not view.panel:is_open() then
        return
      end

      -- Visual-mode: toggle all files in the selected line range.
      local mode = api.nvim_get_mode().mode
      if mode == "v" or mode == "V" or mode == "\22" then
        local start_line = vim.fn.line("v")
        local end_line = vim.fn.line(".")
        local visible_files = view.panel.hide_selected and view.panel:ordered_file_list() or nil
        local cur_file = view.panel.cur_file
        if start_line > end_line then
          start_line, end_line = end_line, start_line
        end

        view.panel:batch_selection(function()
          for line = start_line, end_line do
            local item = view.panel:get_item_at_line(line)
            if item and type(item.collapsed) ~= "boolean" then
              ---@cast item FileEntry
              view.panel:toggle_selection(item)
            end
          end
        end)

        -- Exit visual mode.
        api.nvim_feedkeys(api.nvim_replace_termcodes("<Esc>", true, false, true), "n", false)
        view.panel:render()
        view.panel:redraw()
        if visible_files and cur_file and view.panel:is_hidden(cur_file) then
          local target = find_visible_neighbor(visible_files, cur_file, function(file)
            return view.panel:is_hidden(file)
          end)
          if target then
            view:set_file(target, false, true)
          else
            reconstrain_empty_panel(view.panel)
          end
        else
          reconstrain_empty_panel(view.panel)
        end
        return
      end

      ---@type any
      local item = view.panel:get_item_at_cursor()
      if not item then
        return
      end

      -- Resolve the affected leaves and whether this toggle will SELECT (hide)
      -- or DESELECT (reveal) them. A directory selects-all unless every child
      -- is already selected, in which case it deselects-all. Selecting a stale
      -- file marks it anew.
      local leaves = {} ---@type FileEntry[]
      if type(item.collapsed) == "boolean" then
        ---@cast item DirData
        local node = item._node
        if not node then
          return
        end
        for _, leaf in ipairs(node:leaves()) do
          if leaf.data then
            leaves[#leaves + 1] = leaf.data
          end
        end
      else
        leaves[1] = item --[[@as FileEntry]]
      end

      local will_hide = false
      for _, f in ipairs(leaves) do
        if not view.panel:is_selected(f) or view.panel:is_stale(f) then
          will_hide = true -- at least one unselected or stale -> this toggle selects
          break
        end
      end

      -- In hide mode, pre-compute which file the diff should show afterward,
      -- while the affected files are still present in ordered_file_list().
      local target ---@type FileEntry?
      if view.panel.hide_selected then
        if will_hide then
          -- The affected files vanish on render. Land on the nearest file that
          -- stays visible (searching forward, then backward), skipping the
          -- hidden set so we never land on a sibling that is also disappearing.
          local files = view.panel:ordered_file_list()
          local hidden = {} ---@type table<table, true>
          for _, f in ipairs(leaves) do
            hidden[f] = true
          end
          -- Some directory children may already be selected and therefore
          -- absent from `files`. Use the last affected child that is still
          -- visible as the anchor, rather than blindly using the directory's
          -- last leaf.
          local anchor ---@type FileEntry?
          for _, file in ipairs(files) do
            if hidden[file] then
              anchor = file
            end
          end
          target = find_visible_neighbor(files, anchor, function(file)
            return hidden[file] == true
          end)
        else
          -- Unview: the toggled item reappears in the panel; show it in the
          -- diff rather than jumping elsewhere.
          target = leaves[1]
        end
      end

      view.panel:batch_selection(function()
        for _, f in ipairs(leaves) do
          if will_hide then
            view.panel:select_file(f)
          else
            view.panel:deselect_file(f)
          end
        end
      end)

      if view.panel.hide_selected then
        -- Selection only changes which existing components render a line;
        -- redraw them without rebuilding and retaining another component tree.
        view.panel:render()
        view.panel:redraw()
        if target then
          -- Open the target in the diff so the view never lingers on a file
          -- that just disappeared. set_file() also syncs cur_file + highlight,
          -- so <tab>/<s-tab> navigate from what's actually displayed (no
          -- skipped entry). focus=false keeps the cursor in the panel;
          -- highlight=true moves the panel cursor onto the opened entry.
          view:set_file(target, false, true)
        else
          reconstrain_empty_panel(view.panel)
        end
      else
        view.panel:render()
        view.panel:redraw()
        if will_hide then
          -- Viewing: jump to the nearest still-unviewed file. set_file syncs
          -- cur_file + highlight and keeps focus in the panel.
          local nearest = find_nearest_unmarked(view.panel, leaves)
          if nearest then
            view:set_file(nearest, false, true)
          end
        else
          -- Unviewing: open the just-unmarked file in the diff and keep the
          -- cursor on it (set_file syncs cur_file + highlight, focus stays in
          -- the panel).
          view:set_file(leaves[1], false, true)
        end
      end
    end,
    clear_select_entries = function()
      if not view.panel:is_open() then
        return
      end
      view.panel:clear_selections()
      view.panel:render()
      view.panel:redraw()
    end,
    focus_entry = function()
      if view.panel:is_open() then
        ---@type any
        local item = view.panel:get_item_at_cursor()
        if item then
          if type(item.collapsed) == "boolean" then
            view.panel:toggle_item_fold(item)
          else
            view:set_file(item, true)
          end
        end
      end
    end,
    open_commit_log = function()
      if view.left.type == RevType.STAGE and view.right.type == RevType.LOCAL then
        utils.info("Changes not committed yet. No log available for these changes.")
        return
      end

      local range = view.adapter.Rev.to_range(view.left, view.right)

      if range then
        view.commit_log_panel:update(range)
      end
    end,
    open_commit_log_file = function()
      if view.left.type == RevType.STAGE and view.right.type == RevType.LOCAL then
        utils.info("Changes not committed yet. No log available for these changes.")
        return
      end

      -- `infer_cur_file()` (no arg) already skips `DirData` items, so any
      -- non-nil return is a real file entry.
      local item = view:infer_cur_file()
      if not item then
        return
      end

      local range = view.adapter.Rev.to_range(view.left, view.right)

      if range then
        view.commit_log_panel:update(range, { item.path })
      end
    end,
    toggle_stage_entry = function()
      local right_is_local = view.right.type == RevType.LOCAL

      -- Index-less adapters (jj): resolve by content instead of by staging.
      -- Write the current entry's MERGED buffer to disk and advance; the
      -- refresh observes it leave `conflicting` once the markers are gone,
      -- and `auto_close_on_empty` handles the final close.
      if not view.adapter:has_staging() then
        if not (right_is_local and view.merge_ctx ~= nil) then
          return
        end
        -- Use `cur_entry`, not `infer_cur_file`: the main window's MERGED
        -- buffer belongs to the displayed entry, and a stale panel cursor
        -- must not let us save one path while advancing from another.
        local item = view.cur_entry
        if not item or item.kind ~= "conflicting" then
          return
        end
        -- Panel cursor on a different entry: no buffer for it is displayed,
        -- so warn instead of silently writing `cur_entry`'s MERGED buffer.
        if view.panel:is_focused() then
          local hovered = view.panel:get_item_at_cursor()
          if hovered and hovered ~= item then
            utils.warn("Open the file to resolve its conflicts.")
            return
          end
        end

        local main = view.cur_layout and view.cur_layout:get_main_win()
        if main and main:is_valid() and main.file and main.file:is_valid() then
          local bufnr = main.file.bufnr
          if bufnr and vim.bo[bufnr].modified then
            api.nvim_buf_call(bufnr, function()
              vim.cmd("silent update")
            end)
          end
        end

        -- Defer advance/close until after the refresh: keying off pre-refresh
        -- state (like the git branch's `next_file`) would race with the close
        -- policy when the resolved file was the last conflict.
        local saved_path = item.path
        -- Conflicts as the panel lists them: in its order, without hidden ones.
        local function listed_conflicts(include)
          return vim.tbl_filter(function(e)
            return e.kind == "conflicting"
          end, view.panel:ordered_file_list(include))
        end
        -- Record the successor before refresh so mid-list resolution advances
        -- downward rather than snapping to the first conflict.
        local next_after_path
        do
          local seen_self = false
          for _, e in ipairs(listed_conflicts(item)) do
            if seen_self then
              next_after_path = e.path
              break
            end
            if e.path == saved_path then
              seen_self = true
            end
          end
        end
        view:update_files(
          nil,
          vim.schedule_wrap(function()
            local still_conflicting = false
            for _, e in ipairs(view.files.conflicting) do
              if e.path == saved_path then
                still_conflicting = true
                break
              end
            end
            if not still_conflicting then
              -- Prefer the pre-refresh successor; fall back to the first listed
              -- conflict if it is gone or hidden, or the resolved file was last.
              local conflicts = listed_conflicts()
              local next_entry
              if next_after_path then
                for _, e in ipairs(conflicts) do
                  if e.path == next_after_path then
                    next_entry = e
                    break
                  end
                end
              end
              next_entry = next_entry or conflicts[1]
              if next_entry and view.cur_entry ~= next_entry then
                view:set_file(next_entry, false, true)
              end
            end
            view.panel:highlight_cur_file()
            close_when_idle({ conflict_resolved = true })
          end)
        )
        view.emitter:emit(EventName.FILES_STAGED, view)
        return
      end

      if not (view.left.type == RevType.STAGE and right_is_local) then
        return
      end

      local selected = view.panel:get_selected_files()

      if #selected > 0 then
        -- Batch operation on selected files.
        local to_stage = {}
        local to_unstage = {}

        for _, file in ipairs(selected) do
          if file.kind == "working" or file.kind == "conflicting" then
            to_stage[#to_stage + 1] = file.path
          elseif file.kind == "staged" then
            to_unstage[#to_unstage + 1] = file.path
          end
        end

        if #to_stage == 0 and #to_unstage == 0 then
          return
        end

        local failed = {}

        if #to_stage > 0 then
          if not view.adapter:add_files(to_stage) then
            -- Batch failed; try one at a time to identify which files failed.
            for _, path in ipairs(to_stage) do
              if not view.adapter:add_files({ path }) then
                failed[#failed + 1] = path
              end
            end
          end
        end

        if #to_unstage > 0 then
          if not view.adapter:reset_files(to_unstage) then
            for _, path in ipairs(to_unstage) do
              if not view.adapter:reset_files({ path }) then
                failed[#failed + 1] = path
              end
            end
          end
        end

        if #failed > 0 then
          utils.err(
            ("Failed to stage/unstage %d file(s): %s"):format(#failed, table.concat(failed, ", "))
          )
        end

        view.panel:clear_selections()
      else
        -- Single file operation (existing behaviour).
        local item = view:infer_cur_file(true)
        if not item then
          return
        end

        local success
        if item.kind == "working" or item.kind == "conflicting" then
          success = view.adapter:add_files({ item.path })
        elseif item.kind == "staged" then
          success = view.adapter:reset_files({ item.path })
        end

        if not success then
          utils.err(("Failed to stage/unstage file: '%s'"):format(item.path))
          return
        end

        if type(item.collapsed) == "boolean" then
          ---@cast item DirData
          ---@type FileTree
          local tree

          if item.kind == "conflicting" then
            tree = view.panel.files.conflicting_tree
          elseif item.kind == "working" then
            tree = view.panel.files.working_tree
          else
            tree = view.panel.files.staged_tree
          end

          ---@type Node
          local item_node
          tree.root:deep_some(function(node, _, _)
            if node == item._node then
              item_node = node
              return true
            end
          end)

          if item_node then
            local next_leaf = item_node:next_leaf()
            if next_leaf then
              view:set_file(next_leaf.data)
            else
              view:set_file(view.panel.files[1])
            end
          end
        else
          view.panel:set_cur_file(item)
          view:next_file()
        end
      end

      view:update_files(
        nil,
        vim.schedule_wrap(function()
          view.panel:highlight_cur_file()
          maybe_auto_close()
        end)
      )
      view.emitter:emit(EventName.FILES_STAGED, view)
    end,
    stage_all = function()
      local args = vim.tbl_map(function(file)
        return file.path
      end, utils.vec_join(view.files.working, view.files.conflicting))

      if #args > 0 then
        local success = view.adapter:add_files(args)

        if not success then
          utils.err("Failed to stage files!")
          return
        end

        view:update_files(nil, function()
          view.panel:highlight_cur_file()
          maybe_auto_close()
        end)
        view.emitter:emit(EventName.FILES_STAGED, view)
      end
    end,
    unstage_all = function()
      local success = view.adapter:reset_files()

      if not success then
        utils.err("Failed to unstage files!")
        return
      end

      view:update_files()
      view.emitter:emit(EventName.FILES_STAGED, view)
    end,
    restore_entry = async.void(function()
      if view.right.type ~= RevType.LOCAL then
        utils.err("The right side of the diff is not local! Aborting file restoration.")
        return
      end

      local commit
      if view.left.type ~= RevType.STAGE then
        commit = view.left.commit
      end

      local selected = view.panel:get_selected_files()

      if #selected > 0 then
        -- Batch restore selected files.
        local restored_count = 0
        for _, file in ipairs(selected) do
          local bufid = utils.find_file_buffer(file.path)
          if bufid and vim.bo[bufid].modified then
            utils.warn(("Skipping '%s': file has unsaved changes."):format(file.path))
          else
            await(vcs_utils.restore_file(view.adapter, file.path, file.kind, commit))
            restored_count = restored_count + 1
          end
        end

        view.panel:clear_selections()

        if restored_count > 0 then
          utils.info(("Restored %d file(s)."):format(restored_count))
        end
      else
        -- Single item restore (existing behaviour).
        local item = view:infer_cur_file(true)
        if not item then
          return
        end

        if type(item.collapsed) == "boolean" then
          ---@cast item DirData
          local node = item._node
          if not node then
            return
          end

          local leaves = node:leaves()
          local restored_count = 0
          for _, leaf in ipairs(leaves) do
            local file = leaf.data
            if file and file.path then
              local bufid = utils.find_file_buffer(file.path)
              if bufid and vim.bo[bufid].modified then
                utils.warn(("Skipping '%s': file has unsaved changes."):format(file.path))
              else
                await(vcs_utils.restore_file(view.adapter, file.path, file.kind, commit))
                restored_count = restored_count + 1
              end
            end
          end

          if restored_count > 0 then
            utils.info(("Restored %d file(s)."):format(restored_count))
          end
        else
          local bufid = utils.find_file_buffer(item.path)
          if bufid and vim.bo[bufid].modified then
            utils.err("The file is open with unsaved changes! Aborting file restoration.")
            return
          end

          await(vcs_utils.restore_file(view.adapter, item.path, item.kind, commit))
        end
      end

      view:update_files()
    end),
    listing_style = function()
      if view.panel.listing_style == "list" then
        view.panel.listing_style = "tree"
      else
        view.panel.listing_style = "list"
      end
      view.panel:update_components()
      view.panel:render()
      view.panel:redraw()
    end,
    toggle_flatten_dirs = function()
      view.panel.tree_options.flatten_dirs = not view.panel.tree_options.flatten_dirs
      view.panel:update_components()
      view.panel:render()
      view.panel:redraw()
    end,
    toggle_lfs_smudge = async.void(function()
      local GitAdapter = require("diffview.vcs.adapters.git").GitAdapter
      if not view.adapter:instanceof(GitAdapter) then
        utils.info("LFS smudge toggle is only supported for git repositories.")
        return
      end
      if vim.fn.executable("git-lfs") ~= 1 then
        utils.info("LFS smudge toggle requires `git-lfs` on PATH.")
        return
      end

      local item = view:infer_cur_file()
      if not item or type(item.collapsed) == "boolean" then
        return
      end
      ---@cast item FileEntry

      local git_lfs = require("diffview.vcs.adapters.git.lfs")
      local pl = utils.path
      -- For renames the historical blob lives at `oldpath`; `path_b`
      -- is what the index tracks today.
      local path_a = item.oldpath or item.path
      local path_b = item.path
      local tracked = await(git_lfs.cached_is_tracked(view.adapter, path_b))
      if not tracked then
        -- Historical attribute mismatch: `.gitattributes` doesn't
        -- flag the file today, but a rev may still carry a pointer
        -- blob (e.g., LFS tracking was removed since). Probe each
        -- side's bytes; if at least one looks like a pointer, let
        -- the toggle proceed.
        local function side_is_pointer(p, rev)
          if rev.type == RevType.LOCAL then
            await(async.scheduler())
            local abs = pl:absolute(p, view.adapter.ctx.toplevel)
            -- Stat first so a huge newline-free payload can't be pulled
            -- into a single Lua line by `readfile` before the size guard
            -- runs; `readfile`'s line limit bounds line count, not bytes.
            local stat = pl:stat(abs)
            if stat and git_lfs.MAX_SMUDGE_BYTES > 0 and stat.size > git_lfs.MAX_SMUDGE_BYTES then
              return false
            end
            local ok, sample = pcall(vim.fn.readfile, abs, "", 11)
            return ok and git_lfs.is_pointer(sample)
          end
          local err, data = await(view.adapter:show(p, rev))
          return not err and data and git_lfs.is_pointer(data)
        end
        if not (side_is_pointer(path_a, item.revs.a) or side_is_pointer(path_b, item.revs.b)) then
          await(async.scheduler())
          utils.info("Not an LFS-tracked file; smudge toggle is a no-op.")
          return
        end
        -- Record the fallback decision so `create_buffer` (which
        -- otherwise gates LFS routing on `_lfs_tracked()` alone) takes
        -- the LFS path for every owned File. Without this, LOCAL would
        -- read working-tree bytes raw while the other side rendered a
        -- smudged pointer blob.
        item._lfs_force_route = true
      end
      await(async.scheduler())

      -- Toggling disposes every owned buffer, which force-deletes them;
      -- any unsaved edits in a modifiable buffer (e.g., a pointer-view
      -- stage-0 buffer the user has been typing in) would be silently
      -- dropped. Refuse the toggle until those buffers are saved or
      -- discarded.
      for _, f in ipairs(utils.vec_join(item.layout:owned_files(), item._extra_owned)) do
        if f.bufnr and api.nvim_buf_is_valid(f.bufnr) and vim.bo[f.bufnr].modified then
          utils.info("LFS smudge toggle: buffer has unsaved changes. Save or discard first.")
          return
        end
      end

      -- Generation counter: a second `gl` press across any of the
      -- awaits below bumps `_lfs_toggle_gen`; stale coroutines check
      -- their captured `my_gen` on resume and bail without mutating.
      item._lfs_toggle_gen = (item._lfs_toggle_gen or 0) + 1
      local my_gen = item._lfs_toggle_gen

      local new_state = not item.lfs_smudge
      item.lfs_smudge = new_state

      for _, f in ipairs(utils.vec_join(item.layout:owned_files(), item._extra_owned)) do
        f.lfs_smudge = new_state
        -- Propagate the attribute-mismatch override onto every owned
        -- File so `create_buffer`'s LFS gate sees it. Set unconditionally
        -- (not scoped to the `not tracked` branch) because the item flag
        -- is set only in that branch, and new siblings produced during
        -- the toggle must agree with the already-flipped ones.
        f._lfs_force_route = item._lfs_force_route or nil
        -- Clear cached `binary` so `create_buffer` re-decides for the new
        -- display mode: a smudged binary LFS payload should route to the
        -- null buffer, but the pointer-view (text) must not inherit a
        -- stale `binary=true` from a prior smudged load.
        f.binary = nil
        f:dispose_buffer()
      end

      -- Toggle-on swaps pointer-level stats for content-level stats;
      -- toggle-off restores the cached pointer stats.
      if new_state then
        if item.stats then
          item._lfs_prev_stats = {
            additions = item.stats.additions,
            deletions = item.stats.deletions,
          }
        end
        local stats, status =
          await(git_lfs.recompute_stats(view.adapter, path_a, item.revs.a, path_b, item.revs.b))
        -- `recompute_stats` may resume in libuv's fast event context
        -- (its callbacks chain through `on_exit` handlers). Hop onto
        -- nvim's scheduler before the revert branch below touches
        -- `utils.warn` or buffer disposal, both of which call API
        -- functions that raise `E5560` in fast events.
        await(async.scheduler())
        if item._lfs_toggle_gen == my_gen then
          -- `recompute_stats` doubles as a pre-flight: if any side would
          -- exceed the cap or failed to smudge, revert so a later
          -- `use_entry` reload lands all sides in pointer mode together.
          if status == "too-large" or status == "error" then
            utils.warn(
              status == "too-large"
                  and "LFS smudge: at least one side exceeds MAX_SMUDGE_BYTES. Keeping pointer view."
                or "LFS smudge: `git lfs smudge` failed on at least one side. Keeping pointer view."
            )
            item.lfs_smudge = false
            for _, f in ipairs(utils.vec_join(item.layout:owned_files(), item._extra_owned)) do
              f.lfs_smudge = false
              f.binary = nil
              f:dispose_buffer()
            end
            item._lfs_prev_stats = nil
          elseif status == "binary" then
            -- Smudge stays on so `create_buffer`'s post-smudge binary
            -- check routes both sides to the null buffer; hold the raw
            -- pointer-level numstat because `vim.diff` on binary bytes
            -- would publish nonsense counts.
            utils.info("LFS smudge: content is binary. Keeping pointer-level diff count.")
          elseif stats and item.stats then
            -- `item.stats` may have been nil at the pre-await capture
            -- (first numstat refresh still in flight) and populated with
            -- pointer values during the yield; snapshot them so toggle-
            -- off can still restore.
            if not item._lfs_prev_stats then
              item._lfs_prev_stats = {
                additions = item.stats.additions,
                deletions = item.stats.deletions,
              }
            end
            item.stats.additions = stats.additions
            item.stats.deletions = stats.deletions
          end
        end
      elseif item._lfs_prev_stats and item.stats then
        item.stats.additions = item._lfs_prev_stats.additions
        item.stats.deletions = item._lfs_prev_stats.deletions
        item._lfs_prev_stats = nil
      end

      -- `recompute_stats` resumes in libuv's fast event context; hop
      -- onto nvim's scheduler before touching API-level rendering.
      await(async.scheduler())
      if item._lfs_toggle_gen ~= my_gen then
        return
      end

      view.panel:render()
      view.panel:redraw()

      if view.cur_entry == item and view.cur_layout then
        await(view.cur_layout:use_entry(item))
      end
    end),
    toggle_untracked = function()
      -- Only applicable to working tree comparisons.
      if not (view.left.type == RevType.STAGE and view.right.type == RevType.LOCAL) then
        utils.info("Toggle untracked is only available when comparing staged vs working tree.")
        return
      end

      view.options.show_untracked = not view.options.show_untracked
      local state = view.options.show_untracked and "shown" or "hidden"
      utils.info(("Untracked files: %s"):format(state))
      view:update_files()
    end,
    focus_files = function()
      view.panel:focus()
    end,
    toggle_files = function()
      view.panel:toggle(true)
    end,
    refresh_files = function(_, opts)
      view:update_files(opts)
    end,
    open_all_folds = function()
      if not view.panel:is_focused() or view.panel.listing_style ~= "tree" then
        return
      end

      for _, file_set in ipairs({
        view.panel.components.conflicting.files,
        view.panel.components.working.files,
        view.panel.components.staged.files,
      }) do
        file_set.comp:deep_some(function(comp, _, _)
          if comp.name == "directory" then
            view.panel:set_dir_collapsed(comp.context --[[@as DirData ]], false)
          end
        end)
      end

      view.panel:render()
      view.panel:redraw()
    end,
    close_all_folds = function()
      if not view.panel:is_focused() or view.panel.listing_style ~= "tree" then
        return
      end

      for _, file_set in ipairs({
        view.panel.components.conflicting.files,
        view.panel.components.working.files,
        view.panel.components.staged.files,
      }) do
        file_set.comp:deep_some(function(comp, _, _)
          if comp.name == "directory" then
            view.panel:set_dir_collapsed(comp.context --[[@as DirData ]], true)
          end
        end)
      end

      view.panel:render()
      view.panel:redraw()
    end,
    open_fold = function()
      if not view.panel:is_focused() then
        return
      end
      local dir = view.panel:get_dir_at_cursor()
      if dir then
        view.panel:set_item_fold(dir, true)
      end
    end,
    close_fold = function()
      if not view.panel:is_focused() then
        return
      end
      local dir, comp = view.panel:get_dir_at_cursor()
      if dir and comp then
        if not dir.collapsed then
          view.panel:set_item_fold(dir, false)
        else
          local dir_parent = utils.tbl_access(comp, "parent.parent")
          if dir_parent and dir_parent.name == "directory" then
            view.panel:set_item_fold(dir_parent.context, false)
          end
        end
      end
    end,
    toggle_fold = function()
      if not view.panel:is_focused() then
        return
      end
      local dir = view.panel:get_dir_at_cursor()
      if dir then
        view.panel:toggle_item_fold(dir)
      end
    end,
    toggle_hide_selected = function()
      if not view.panel:is_focused() then
        return
      end
      local files = not view.panel.hide_selected and view.panel:ordered_file_list() or nil
      local cur_file = view.panel.cur_file
      view.panel:toggle_hide_selected()
      view.panel:render()
      view.panel:redraw()
      if files and cur_file and view.panel:is_hidden(cur_file) then
        local target = find_visible_neighbor(files, cur_file, function(file)
          return view.panel:is_hidden(file)
        end)
        if target then
          view:set_file(target, false, true)
        else
          reconstrain_empty_panel(view.panel)
        end
      else
        reconstrain_empty_panel(view.panel)
      end
      local state = view.panel.hide_selected and "hidden" or "shown"
      utils.info(("Reviewed files: %s"):format(state))
      -- Persist the new hide state immediately (if persistence is enabled).
      view:_save_selections_now()
    end,
  }
end
