local config = require("diffview.config")
local async = require("diffview.async")
local helpers = require("diffview.tests.helpers")
local lib = require("diffview.lib")
local File = require("diffview.vcs.file").File
local Window = require("diffview.scene.window").Window

describe("shared null-buffer keymaps", function()
  local original_config
  local orig_load_file

  before_each(function()
    original_config = vim.deepcopy(config.get_config())
    orig_load_file = Window.load_file
    config.setup({
      use_icons = false,
      keymaps = {
        view = { { "n", "<Space>s", require("diffview.actions").toggle_stage_entry } },
      },
    })
  end)

  after_each(function()
    Window.load_file = orig_load_file
    config.setup(original_config)
  end)

  for _, status in ipairs({ "D", "A", "M" }) do
    it(
      "preserves staging on a "
        .. (status == "D" and "deleted" or status == "A" and "new" or "binary")
        .. " file when an old entry is destroyed",
      helpers.async_test(function()
        local repo = helpers.make_repo()
        local view
        local paths = { "a.txt", "b.txt" }
        local ok, err = pcall(function()
          for _, path in ipairs(paths) do
            helpers.write(repo, path, { status == "M" and "\0old" or "contents of " .. path })
          end
          if status ~= "A" then
            helpers.commit(repo, "files to change")
            for _, path in ipairs(paths) do
              if status == "D" then
                assert.equals(0, vim.fn.delete(repo .. "/" .. path))
              else
                helpers.write(repo, path, { "\0new" })
              end
            end
          end

          view = assert(lib.diffview_open({ "-C" .. repo }))
          view:open()
          assert.True(vim.wait(5000, function()
            return view.ready and #view.files.working == #paths
          end, 10))
          local previous = view.files.working[1]
          async.await(view:set_file(previous))
          async.await(view:set_file(view.files.working[2]))
          local layout = view.cur_layout --[[@as Diff2 ]]
          local win = status == "A" and layout.a or layout.b
          vim.api.nvim_set_current_win(win.id)
          assert.equals(File.NULL_FILE.bufnr, vim.api.nvim_get_current_buf())
          assert.is_function(vim.fn.maparg(" s", "n", false, true).callback)

          if status == "M" then
            assert.equals(File.NULL_FILE.bufnr, layout.a.file.bufnr)
            -- Detaching one binary side preserves the other's mappings;
            -- the last detach cleans up even though both files remain valid.
            layout.a.file:detach_buffer()
            layout.a.file:detach_buffer()
            assert.is_function(vim.fn.maparg(" s", "n", false, true).callback)
            layout.b.file:detach_buffer()
            assert.is_nil(File.attached[File.NULL_FILE.bufnr])
            assert.is_nil(vim.fn.maparg(" s", "n", false, true).callback)
            async.await(layout:open_files())
          end

          -- A staging refresh can remove the previous entry after navigation
          -- has already attached the next entry to the shared null buffer.
          previous:destroy()
          assert.False(vim.bo.modifiable)
          assert.is_function(vim.fn.maparg(" s", "n", false, true).callback)
          vim.api.nvim_feedkeys(" s", "mtx", false)
          assert.True(
            vim.wait(5000, function()
              return #view.files.staged == 1
            end, 10),
            "Could not stage b.txt from the empty pane"
          )
          -- The view's staged list is populated from one `git diff --cached`
          -- subprocess inside `tracked_files`; the assertion below is a
          -- separate subprocess reading the same index. Poll until the two
          -- agree so we don't race the index write between the two reads.
          local expected = status .. "\tb.txt"
          local actual
          assert.True(
            vim.wait(5000, function()
              actual = helpers.run({ "git", "diff", "--cached", "--name-status" }, repo)
              return actual == expected
            end, 50),
            ("git index did not reflect the stage of b.txt; last read: %q"):format(actual or "")
          )
        end)

        helpers.close_view(view)
        helpers.cleanup_repo(repo)
        if not ok then
          error(err)
        end
        assert.is_nil(File.attached[File.NULL_FILE.bufnr])
      end)
    )
  end

  -- Regression: on a dirty -> clean refresh, `file_safeguard` detaches the
  -- old entries and swaps both windows to the shared null buffer via
  -- `open_null`. The first `attach_buffer` call on the null buffer must set
  -- up the view keymaps.
  it(
    "attaches view keymaps to the null buffer after a dirty -> clean refresh",
    helpers.async_test(function()
      local repo = helpers.make_repo()
      local view
      local ok, err = pcall(function()
        helpers.write(repo, "a.txt", { "a" })
        helpers.commit(repo, "base")
        helpers.write(repo, "a.txt", { "a", "b" })

        view = assert(lib.diffview_open({ "-C" .. repo }))
        view:open()
        assert.True(vim.wait(5000, function()
          return view.ready and view.files:len() == 1
        end, 10))

        helpers.run({ "git", "checkout", "--", "." }, repo)

        view:update_files()
        assert.True(vim.wait(5000, function()
          return view.nulled and view.files:len() == 0
        end, 10))

        local layout = view.cur_layout --[[@as Diff2 ]]
        for _, win in ipairs({ layout.a, layout.b }) do
          local buf = vim.api.nvim_win_get_buf(win.id)
          assert.equals(File.NULL_FILE.bufnr, buf)
          local arg = vim.api.nvim_buf_call(buf, function()
            return vim.fn.maparg(" s", "n", false, true)
          end)
          assert.is_function(arg.callback)
        end
      end)

      helpers.close_view(view)
      helpers.cleanup_repo(repo)
      if not ok then
        error(err)
      end
    end)
  )

  -- Regression: a dirty -> clean refresh running `file_safeguard` while an
  -- async file load is parked in `Layout.open_files` must not let the stale
  -- open overwrite the null buffer or emit post-open events.
  it(
    "keeps the null buffer when a dirty -> clean refresh races an in-flight file load",
    helpers.async_test(function()
      local repo = helpers.make_repo()
      local view
      local ok, err = pcall(function()
        helpers.write(repo, "a.txt", { "a" })
        helpers.commit(repo, "base")
        helpers.write(repo, "a.txt", { "a", "b" })

        view = assert(lib.diffview_open({ "-C" .. repo }))
        view:open()
        assert.True(vim.wait(5000, function()
          return view.ready and view.files:len() == 1
        end, 10))
        local entry = view.files.working[1]
        async.await(view:set_file(entry))

        -- Dispose buffers so the next open must reload asynchronously.
        for _, f in ipairs(entry.layout:files()) do
          f:dispose_buffer()
        end

        local resume
        Window.load_file = async.wrap(function(self, callback)
          local loaded = async.await(orig_load_file(self))
          if self.file == entry.layout.a.file and not resume then
            resume = function()
              callback(loaded)
            end
          else
            callback(loaded)
          end
        end)

        local post_events = 0
        view.emitter:on("file_open_post", function()
          post_events = post_events + 1
        end)

        local opening = view:_set_file(entry)
        assert.True(vim.wait(3000, function()
          return resume ~= nil
        end, 10))

        -- Revert and refresh to empty while the load is suspended.
        helpers.run({ "git", "checkout", "--", "." }, repo)
        view:update_files()
        assert.True(vim.wait(5000, function()
          return view.nulled and view.files:len() == 0
        end, 10))

        Window.load_file = orig_load_file
        resume()
        async.await(opening)

        assert.True(view.nulled)
        assert.is_nil(view.cur_entry)
        assert.equals(0, post_events)
        local layout = view.cur_layout --[[@as Diff2 ]]
        for _, win in ipairs({ layout.a, layout.b }) do
          assert.True(win:is_valid())
          assert.equals(File.NULL_FILE.bufnr, vim.api.nvim_win_get_buf(win.id))
        end
      end)

      helpers.close_view(view)
      helpers.cleanup_repo(repo)
      if not ok then
        error(err)
      end
    end)
  )

  -- Regression: queueing a new file after `file_safeguard` nulls the view
  -- while an older open is still suspended must drain the new file without
  -- emitting stale post-open events for the cancelled target, even if
  -- `view.nulled` is cleared before the old load resumes.
  for _, clear_nulled in ipairs({ false, true }) do
    it(
      "drains a newly queued file after nulling without stale events"
        .. (clear_nulled and " when `nulled` is cleared early" or ""),
      helpers.async_test(function()
        local repo = helpers.make_repo()
        local view
        local ok, err = pcall(function()
          helpers.write(repo, "a.txt", { "a1" })
          helpers.write(repo, "b.txt", { "b1" })
          helpers.commit(repo, "base")
          helpers.write(repo, "a.txt", { "a1", "a2" })
          helpers.write(repo, "b.txt", { "b1", "b2" })

          view = assert(lib.diffview_open({ "-C" .. repo }))
          view:open()
          assert.True(vim.wait(5000, function()
            return view.ready and view.files:len() == 2
          end, 10))
          local entry_a = view.files.working[1]
          local entry_b = view.files.working[2]
          async.await(view:set_file(entry_a))

          for _, f in ipairs(entry_a.layout:files()) do
            f:dispose_buffer()
          end

          local resume
          Window.load_file = async.wrap(function(self, callback)
            local loaded = async.await(orig_load_file(self))
            if self.file == entry_a.layout.a.file and not resume then
              resume = function()
                callback(loaded)
              end
            else
              callback(loaded)
            end
          end)

          local opened_paths = {}
          view.emitter:on("file_open_post", function(_, target)
            opened_paths[#opened_paths + 1] = target.path
          end)

          local first_open = view:_set_file(entry_a)
          assert.True(vim.wait(3000, function()
            return resume ~= nil
          end, 10))

          -- Null the view while `entry_a` is parked, then queue `entry_b`.
          view:_null_layout()
          if clear_nulled then
            view.nulled = false
          end
          local second_open = view:_set_file(entry_b)
          assert.are.equal(first_open, second_open)

          Window.load_file = orig_load_file
          resume()
          async.await(second_open)

          assert.False(view.nulled)
          assert.are.equal(entry_b, view.cur_entry)
          assert.same({ "b.txt" }, opened_paths)
          local layout = view.cur_layout --[[@as Diff2 ]]
          for _, win in ipairs({ layout.a, layout.b }) do
            assert.equals(win.file.bufnr, vim.api.nvim_win_get_buf(win.id))
          end
        end)

        helpers.close_view(view)
        helpers.cleanup_repo(repo)
        if not ok then
          error(err)
        end
      end)
    )
  end

  -- Regression: if `open_null` lands while `Window.open_file` itself is
  -- suspended in `load_file`, resuming must not overwrite the null buffer.
  it(
    "keeps the null buffer when `open_null` lands during `Window.open_file` load",
    helpers.async_test(function()
      local repo = helpers.make_repo()
      local view
      local ok, err = pcall(function()
        helpers.write(repo, "a.txt", { "a1" })
        helpers.commit(repo, "base")
        helpers.write(repo, "a.txt", { "a1", "a2" })

        view = assert(lib.diffview_open({ "-C" .. repo }))
        view:open()
        assert.True(vim.wait(5000, function()
          return view.ready and view.files:len() == 1
        end, 10))
        local entry = view.files.working[1]
        async.await(view:set_file(entry))

        local layout = view.cur_layout --[[@as Diff2 ]]
        layout.a.file:dispose_buffer()

        local resume
        Window.load_file = async.wrap(function(self, callback)
          local loaded = async.await(orig_load_file(self))
          if self == layout.a and not resume then
            resume = function()
              callback(loaded)
            end
          else
            callback(loaded)
          end
        end)

        local opening = layout.a:open_file()
        assert.True(vim.wait(3000, function()
          return resume ~= nil
        end, 10))

        layout:open_null()
        Window.load_file = orig_load_file
        resume()
        async.await(opening)

        assert.equals(File.NULL_FILE.bufnr, vim.api.nvim_win_get_buf(layout.a.id))
      end)

      helpers.close_view(view)
      helpers.cleanup_repo(repo)
      if not ok then
        error(err)
      end
    end)
  )

  -- Regression: cancelling a cross-class swap via `file_safeguard` must keep
  -- `cur_layout`'s windows intact and nulled, without leaving staged windows
  -- or overwriting `cur_entry`.
  it(
    "preserves the current layout when `file_safeguard` cancels a cross-class swap",
    helpers.async_test(function()
      local repo = helpers.make_repo()
      local view
      local ok, err = pcall(function()
        helpers.write(repo, "a.txt", { "a1" })
        helpers.commit(repo, "base")
        helpers.write(repo, "a.txt", { "a1", "a2" })
        helpers.write(repo, "added.txt", { "new line" })

        view = assert(lib.diffview_open({ "-C" .. repo }))
        view:open()
        assert.True(vim.wait(5000, function()
          return view.ready and view.files:len() == 2
        end, 10))

        local entry_a = view.files.working[1]
        local entry_added = view.files.working[2]
        local Diff1Raw = require("diffview.scene.layouts.diff_1_raw").Diff1Raw
        entry_added:convert_layout(Diff1Raw)
        async.await(view:set_file(entry_a))

        local cur_layout = view.cur_layout
        local cur_win_ids = vim.tbl_map(function(w)
          return w.id
        end, cur_layout.windows)
        local win_count_before = #vim.api.nvim_tabpage_list_wins(view.tabpage)

        for _, f in ipairs(entry_added.layout:files()) do
          f:dispose_buffer()
        end

        local resume
        Window.load_file = async.wrap(function(self, callback)
          local loaded = async.await(orig_load_file(self))
          if self.file == entry_added.layout.b.file and not resume then
            resume = function()
              callback(loaded)
            end
          else
            callback(loaded)
          end
        end)

        local opening = view:_set_file(entry_added)
        assert.True(vim.wait(3000, function()
          return resume ~= nil
        end, 10))

        -- Null the view while the cross-class swap is parked in flight.
        view:_null_layout()
        Window.load_file = orig_load_file
        resume()
        async.await(opening)

        assert.True(view.nulled)
        assert.is_nil(view.cur_entry)
        assert.are.equal(cur_layout, view.cur_layout)
        assert.equals(win_count_before, #vim.api.nvim_tabpage_list_wins(view.tabpage))
        for i, win in ipairs(cur_layout.windows) do
          assert.equals(cur_win_ids[i], win.id)
          assert.True(win:is_valid())
          assert.equals(File.NULL_FILE.bufnr, vim.api.nvim_win_get_buf(win.id))
        end
      end)

      helpers.close_view(view)
      helpers.cleanup_repo(repo)
      if not ok then
        error(err)
      end
    end)
  )
end)
