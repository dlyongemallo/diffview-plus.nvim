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
          return view.ready and view.initialized and view.files:len() == 1
        end, 10))
        if view:set_file_in_flight() then
          async.await(view:set_file_in_flight())
        end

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

  -- Park after the `n`th `Window.load_file` completes so a refresh can land
  -- before the buffer is installed in the window.
  local function park_nth_load(n)
    local resume
    local load_calls = 0
    local orig = orig_load_file
    Window.load_file = async.wrap(function(self, callback)
      local load_ok = async.await(orig(self))
      load_calls = load_calls + 1
      if load_calls == n then
        resume = function()
          callback(load_ok)
        end
        return
      end
      callback(load_ok)
    end)
    return function()
      return resume
    end
  end

  -- Regression: if a dirty -> clean refresh runs `file_safeguard` while an
  -- earlier `set_file` is still yielded inside `Layout.open_files`, resuming
  -- the stale load must not overwrite the null buffer with the old LOCAL file.
  it(
    "keeps the null buffer when a dirty -> clean refresh races an in-flight file load",
    helpers.async_test(function()
      local repo = helpers.make_repo()
      local view
      local ok, err = pcall(function()
        helpers.write(repo, "a.txt", { "a" })
        helpers.commit(repo, "base")
        helpers.write(repo, "a.txt", { "a", "b" })

        local get_resume = park_nth_load(2)

        view = assert(lib.diffview_open({ "-C" .. repo }))
        local file_open_post_calls = 0
        view.emitter:on("file_open_post", function()
          file_open_post_calls = file_open_post_calls + 1
        end)
        view:open()

        assert.True(vim.wait(5000, function()
          return get_resume() ~= nil
        end, 10))
        local in_flight = assert(view:set_file_in_flight())

        helpers.run({ "git", "checkout", "--", "." }, repo)
        view:update_files()
        assert.True(vim.wait(5000, function()
          return view.nulled and view.files:len() == 0
        end, 10))

        -- Release the parked load and wait for the worker to finish draining.
        get_resume()()
        async.await(in_flight)

        assert.True(view.nulled)
        assert.equals(0, file_open_post_calls)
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

  for _, clear_nulled_before_resume in ipairs({ false, true }) do
    -- Regression: if a new file is queued after `file_safeguard` nulls the
    -- layout while the prior `use_entry` is still parked, resuming the
    -- cancelled worker must suppress stale post-open emissions for the old
    -- target (even if the caller cleared `view.nulled`, as `FileHistoryView`
    -- does) and keep draining so the newly queued file actually opens.
    it(
      "drains a newly queued file after nulling without stale events"
        .. (clear_nulled_before_resume and " when `nulled` is cleared early" or ""),
      helpers.async_test(function()
        local repo = helpers.make_repo()
        local view
        local ok, err = pcall(function()
          helpers.write(repo, "a.txt", { "a" })
          helpers.write(repo, "b.txt", { "b" })
          helpers.commit(repo, "base")
          helpers.write(repo, "a.txt", { "a", "modified" })

          local get_resume = park_nth_load(2)

          view = assert(lib.diffview_open({ "-C" .. repo }))
          local post_paths = {}
          view.emitter:on("file_open_post", function(_, target)
            post_paths[#post_paths + 1] = target.path
          end)
          view:open()

          assert.True(vim.wait(5000, function()
            return get_resume() ~= nil
          end, 10))
          local stale_entry = assert(view.panel.cur_file)
          local in_flight = assert(view:set_file_in_flight())

          -- Dirty -> clean triggers `file_safeguard` while `a.txt` is parked.
          helpers.run({ "git", "checkout", "--", "." }, repo)
          view:update_files()
          assert.True(vim.wait(5000, function()
            return view.nulled and view.files:len() == 0
          end, 10))

          -- Clean -> dirty queues `b.txt` on the still-live worker before
          -- `a.txt`'s parked load resumes.
          helpers.write(repo, "b.txt", { "b", "modified" })
          view:update_files()
          assert.True(vim.wait(5000, function()
            return view.files:len() == 1 and view._set_file_pending ~= nil
          end, 10))

          if clear_nulled_before_resume then
            -- Mirror `FileHistoryView:set_file`/`next_item`/`prev_item`, which
            -- clear `self.nulled` synchronously before calling `_set_file`.
            view.nulled = false
          end

          get_resume()()
          async.await(in_flight)

          assert.False(view.nulled)
          assert.False(stale_entry.opened)
          assert.same({ "b.txt" }, post_paths)
          assert.equals("b.txt", view.cur_entry.path)
          local layout = view.cur_layout --[[@as Diff2 ]]
          assert.are_not.equals(File.NULL_FILE.bufnr, vim.api.nvim_win_get_buf(layout.b.id))
        end)

        helpers.close_view(view)
        helpers.cleanup_repo(repo)
        if not ok then
          error(err)
        end
      end)
    )
  end

  -- Regression: if `Window.open_file` yields on its own `load_file` path and
  -- `open_null` runs during that yield, resuming `open_file` must not install
  -- the stale buffer over the null buffer.
  it(
    "keeps the null buffer when `open_null` lands during `Window.open_file` load",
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
          return view.ready and view.initialized and view.files:len() == 1
        end, 10))
        if view:set_file_in_flight() then
          async.await(view:set_file_in_flight())
        end

        local layout = view.cur_layout --[[@as Diff2 ]]
        layout.b.file:dispose_buffer()
        layout.b.file.active = true

        local get_resume = park_nth_load(1)
        local open_fut = layout.b:open_file()
        assert.True(vim.wait(5000, function()
          return get_resume() ~= nil
        end, 10))

        layout:open_null()
        get_resume()()
        async.await(open_fut)

        assert.equals(File.NULL_FILE.bufnr, vim.api.nvim_win_get_buf(layout.b.id))
      end)

      helpers.close_view(view)
      helpers.cleanup_repo(repo)
      if not ok then
        error(err)
      end
    end)
  )

  -- Preparing a different layout class must leave the displayed layout intact.
  -- Cancellation must prevent both window creation and stale buffer hooks.
  it(
    "preserves the current layout when `file_safeguard` cancels cross-class preparation",
    helpers.async_test(function()
      config.setup({
        use_icons = false,
        view = {
          default = { layout = "diff2_horizontal", focus_diff = false },
          one_sided_layout = "raw",
        },
        keymaps = {
          view = { { "n", "<Space>s", require("diffview.actions").toggle_stage_entry } },
        },
      })

      local repo = helpers.make_repo()
      local view
      local on_win_enter
      local ok, err = pcall(function()
        helpers.write(repo, "a.txt", { "a" })
        helpers.commit(repo, "base")
        helpers.write(repo, "a.txt", { "a", "modified" })
        helpers.write(repo, "new.txt", { "brand new" })

        view = assert(lib.diffview_open({ "-C" .. repo }))
        view:open()
        assert.True(vim.wait(5000, function()
          return view.ready and view.initialized and view.files:len() == 2
        end, 10))
        if view:set_file_in_flight() then
          async.await(view:set_file_in_flight())
        end

        local mod_entry, raw_entry
        for _, f in view.files:iter() do
          if f.path == "a.txt" then
            mod_entry = f
          elseif f.path == "new.txt" then
            raw_entry = f
          end
        end
        assert.is_not_nil(mod_entry)
        assert.is_not_nil(raw_entry)
        async.await(view:set_file(mod_entry, false, false))

        local win_enter_bufs = {}
        on_win_enter = function(_, bufnr)
          win_enter_bufs[#win_enter_bufs + 1] = bufnr
        end
        DiffviewGlobal.emitter:on("diff_buf_win_enter", on_win_enter)

        local old_layout = view.cur_layout
        local old_windows = vim.api.nvim_tabpage_list_wins(view.tabpage)
        local get_resume = park_nth_load(1)
        local swap_fut = view:_set_file(raw_entry)
        assert.True(vim.wait(5000, function()
          return get_resume() ~= nil
        end, 10))

        assert.are.equal(old_layout, view.cur_layout)
        assert.same(old_windows, vim.api.nvim_tabpage_list_wins(view.tabpage))
        helpers.run({ "git", "checkout", "--", "." }, repo)
        assert.equals(0, vim.fn.delete(repo .. "/new.txt"))
        view:update_files()
        assert.True(vim.wait(5000, function()
          return view.nulled and view.files:len() == 0
        end, 10))

        assert.True(old_layout:is_valid())

        get_resume()()
        async.await(swap_fut)

        assert.True(view.nulled)
        assert.same({}, win_enter_bufs)
        local layout = view.cur_layout --[[@as Diff2 ]]
        assert.True(layout:is_valid())
        for _, win in ipairs({ layout.a, layout.b }) do
          assert.equals(File.NULL_FILE.bufnr, vim.api.nvim_win_get_buf(win.id))
        end
      end)

      if on_win_enter then
        DiffviewGlobal.emitter:off(on_win_enter)
      end
      helpers.close_view(view)
      helpers.cleanup_repo(repo)
      if not ok then
        error(err)
      end
    end)
  )
end)
