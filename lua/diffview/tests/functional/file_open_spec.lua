local async = require("diffview.async")
local config = require("diffview.config")
local helpers = require("diffview.tests.helpers")
local lib = require("diffview.lib")
local File = require("diffview.vcs.file").File
local Window = require("diffview.scene.window").Window
local inline_diff = require("diffview.scene.inline_diff")
local FileOpen = require("diffview.scene.file_open").FileOpen

describe("file opening lifecycle", function()
  local original_config
  local original_load_file

  before_each(function()
    original_config = vim.deepcopy(config.get_config())
    original_load_file = Window.load_file
    config.setup({
      use_icons = false,
      view = {
        default = { layout = "diff2_horizontal", focus_diff = false },
        one_sided_layout = "raw",
      },
    })
  end)

  after_each(function()
    Window.load_file = original_load_file
    config.setup(original_config)
  end)

  local function with_view(callback)
    local repo = helpers.make_repo()
    local view
    local ok, err = pcall(function()
      helpers.write(repo, "a.txt", { "a" })
      helpers.commit(repo, "base")
      helpers.write(repo, "a.txt", { "a", "modified" })
      helpers.write(repo, "new.txt", { "new" })
      view = assert(lib.diffview_open({ "-C" .. repo }))
      view:open()
      assert.True(vim.wait(5000, function()
        return view.ready and view.initialized and view.files:len() == 2
      end, 10))
      local in_flight = view:set_file_in_flight()
      if in_flight then
        async.await(in_flight)
      end
      local modified, raw
      for _, entry in view.files:iter() do
        if entry.path == "a.txt" then
          modified = entry
        else
          raw = entry
        end
      end
      async.await(view:set_file(modified, false, false))
      callback(view, modified, raw, repo)
    end)
    helpers.close_view(view)
    helpers.cleanup_repo(repo)
    if not ok then
      error(err)
    end
  end

  it(
    "restores a pre-existing null display after cancellation",
    helpers.async_test(function()
      with_view(function(view, modified)
        view:_null_layout()
        view.cur_layout.b.emitter:once("pre_open", function()
          view._file_open:cancel()
        end)
        async.await(view:_set_file(modified))
        assert.True(view.nulled)
        assert.is_nil(view.cur_entry)
        assert.True(view.cur_layout:is_nulled())
      end)
    end)
  )

  it(
    "cancels a layout reload before replacing its context",
    helpers.async_test(function()
      with_view(function(view, _, raw)
        local layout = view.cur_layout
        raw:convert_layout(layout.class)
        local original = layout.prepare_files
        local resume
        layout.prepare_files = async.wrap(function(self, context, callback)
          local prepared = async.await(original(self, context))
          resume = function()
            callback(prepared)
          end
        end)
        local stale = layout:open_files()
        assert.True(vim.wait(3000, function()
          return resume ~= nil
        end))
        layout.prepare_files = original
        async.await(view:_set_file(raw))
        resume()
        assert.False(async.await(stale))
        assert.are.equal(raw, view.cur_entry)
        for _, win in ipairs(layout.windows) do
          assert.equals(win.file.bufnr, vim.api.nvim_win_get_buf(win.id))
        end
      end)
    end)
  )

  it(
    "cancels a window reload even when its file identity stays the same",
    helpers.async_test(function()
      with_view(function(view, modified)
        local win = view.cur_layout.b
        win.file:dispose_buffer()
        win.file.active = true
        local resume
        Window.load_file = async.wrap(function(self, callback)
          local loaded = async.await(original_load_file(self))
          resume = function()
            callback(loaded)
          end
        end)
        local stale = win:open_file()
        assert.True(vim.wait(3000, function()
          return resume ~= nil
        end))
        Window.load_file = original_load_file
        async.await(view:_set_file(modified))
        resume()
        assert.False(async.await(stale))
        assert.equals(win.file.bufnr, vim.api.nvim_win_get_buf(win.id))
      end)
    end)
  )

  it(
    "tracks direct view opens through nulling and releases all participants",
    helpers.async_test(function()
      with_view(function(view, _, raw)
        local resume
        Window.load_file = async.wrap(function(self, callback)
          local loaded = async.await(original_load_file(self))
          resume = function()
            callback(loaded)
          end
        end)
        local stale = view:use_entry(raw)
        assert.True(vim.wait(3000, function()
          return resume ~= nil
        end))
        local context = assert(view._file_open)
        view:_null_layout()
        resume()
        assert.False(async.await(stale))
        assert.True(view.cur_layout:is_nulled())
        assert.True(context.finished)
        assert.is_nil(context.guard)
        assert.same({}, context.owners)
        assert.is_nil(view._file_open)
        assert.is_nil(raw.layout._file_open)
        for _, win in ipairs(view.cur_layout.windows) do
          assert.is_nil(win._file_open)
        end
      end)
    end)
  )

  for _, whole_layout in ipairs({ false, true }) do
    it(
      "preserves terminal teardown when nulling follows destruction"
        .. (whole_layout and " for layouts" or " for windows"),
      helpers.async_test(function()
        with_view(function(view)
          local target = whole_layout and view.cur_layout or view.cur_layout.b
          local context = FileOpen()
          context:attach(target)
          context:run(function()
            target:destroy()
            target:open_null()
            return false
          end)
          context:finish()
          assert.False(target:is_valid() or false)
        end)
      end)
    )
  end

  for _, target_kind in ipairs({ "view", "layout", "window" }) do
    it(
      "defers public close and disposal during " .. target_kind .. " presentation",
      helpers.async_test(function()
        with_view(function(view, modified)
          view.cur_layout.b:open_null()
          local tabpage = view.tabpage
          local autocmd = vim.api.nvim_create_autocmd("BufWinEnter", {
            buffer = modified.layout.b.file.bufnr,
            once = true,
            callback = function()
              assert.True(require("diffview").close())
              assert.True(view.closing:check())
              assert.True(lib.has_view(view))
              assert.True(vim.api.nvim_tabpage_is_valid(tabpage))
            end,
          })
          local ok, err = pcall(function()
            local opening
            if target_kind == "view" then
              opening = view:_set_file(modified)
            elseif target_kind == "layout" then
              opening = view.cur_layout:open_files()
            else
              opening = view.cur_layout.b:open_file()
            end
            async.await(opening)
            assert.False(vim.api.nvim_tabpage_is_valid(tabpage))
            assert.False(lib.has_view(view))
          end)
          pcall(vim.api.nvim_del_autocmd, autocmd)
          if not ok then
            error(err)
          end
        end)
      end)
    )
  end

  it(
    "defers teardown until a replaced outer presentation also unwinds",
    helpers.async_test(function()
      with_view(function(view)
        local win = view.cur_layout.b
        local tabpage = view.tabpage
        win.emitter:once("pre_open", function()
          async.await(win:open_file())
          assert.is_nil(win._file_open)
          assert.True(require("diffview").close())
          assert.True(vim.api.nvim_tabpage_is_valid(tabpage))
          assert.True(lib.has_view(view))
        end)
        assert.False(async.await(win:open_file()))
        assert.False(vim.api.nvim_tabpage_is_valid(tabpage))
        assert.False(lib.has_view(view))
        assert.same({}, FileOpen.running)
      end)
    end)
  )

  it(
    "queues view presentation until an independent window callback returns",
    helpers.async_test(function()
      with_view(function(view, modified, raw)
        local opening
        view.cur_layout.b.emitter:once("pre_open", function()
          opening = view:_set_file(raw)
          assert.are.equal(modified, view.cur_entry)
          assert.is_nil(view._file_open)
        end)
        async.await(view.cur_layout.b:open_file())
        async.await(opening)
        assert.are.equal(raw, view.cur_entry)
        assert.equals(#view.cur_layout.windows + 1, #vim.api.nvim_tabpage_list_wins(view.tabpage))
      end)
    end)
  )

  it(
    "does not touch another tab when a layout load resumes after leaving",
    helpers.async_test(function()
      with_view(function(view)
        local layout = view.cur_layout
        local original = layout.prepare_files
        local resume
        layout.prepare_files = async.wrap(function(self, context, callback)
          local prepared = async.await(original(self, context))
          resume = function()
            callback(prepared)
          end
        end)
        local opening = layout:open_files()
        assert.True(vim.wait(3000, function()
          return resume ~= nil
        end))
        vim.cmd("tabnew")
        local other_tab = vim.api.nvim_get_current_tabpage()
        vim.wo.diff = true
        resume()
        assert.False(async.await(opening))
        assert.True(vim.wo.diff)
        assert.equals(other_tab, vim.api.nvim_get_current_tabpage())
        layout.prepare_files = original
        view.ready = false
        vim.cmd("tabclose")
      end)
    end)
  )

  it(
    "reloads a prepared buffer invalidated while another side is loading",
    helpers.async_test(function()
      with_view(function(view, _, raw)
        raw:convert_layout(view.cur_layout.class)
        raw.layout.a.file:dispose_buffer()
        raw.layout.a.file.nulled = false
        raw.layout.a.file.binary = false
        raw.layout.a.file.get_data = function()
          return { "left" }
        end
        local resume
        Window.load_file = async.wrap(function(self, callback)
          local loaded = async.await(original_load_file(self))
          if self.file == raw.layout.b.file then
            resume = function()
              callback(loaded)
            end
          else
            callback(loaded)
          end
        end)
        local opening = view:_set_file(raw)
        assert.True(vim.wait(3000, function()
          return resume ~= nil
        end))
        local old_bufnr = raw.layout.a.file.bufnr
        raw.layout.a.file:dispose_buffer()
        Window.load_file = original_load_file
        resume()
        async.await(opening)
        assert.are.equal(raw, view.cur_entry)
        assert.are_not.equal(old_bufnr, raw.layout.a.file.bufnr)
        for _, win in ipairs(view.cur_layout.windows) do
          assert.equals(win.file.bufnr, vim.api.nvim_win_get_buf(win.id))
        end
      end)
    end)
  )

  it(
    "stages layouts without borrowing active window IDs during normal navigation",
    helpers.async_test(function()
      with_view(function(view, modified, raw)
        local original_stage = view._stage_layout
        local checked = 0
        view._stage_layout = function(self, layout)
          local staged = original_stage(self, layout)
          checked = checked + 1
          for _, candidate in ipairs(staged.windows) do
            for _, active in ipairs(self.cur_layout.windows) do
              assert.False(candidate.id ~= nil and candidate.id == active.id)
            end
          end
          return staged
        end
        for _ = 1, 3 do
          async.await(view:set_file(raw, false, false))
          async.await(view:set_file(modified, false, false))
        end
        assert.equals(6, checked)
      end)
    end)
  )

  it(
    "does not emit completion hooks for superseded preparation",
    helpers.async_test(function()
      with_view(function(view, modified, raw)
        local resume
        local paths = {}
        Window.load_file = async.wrap(function(self, callback)
          local loaded = async.await(original_load_file(self))
          resume = function()
            callback(loaded)
          end
        end)
        view.emitter:on("file_open_post", function(_, entry)
          paths[#paths + 1] = entry.path
        end)
        local opening = view:_set_file(raw)
        assert.True(vim.wait(3000, function()
          return resume ~= nil
        end))
        view:_set_file(modified)
        Window.load_file = original_load_file
        resume()
        async.await(opening)
        assert.False(raw.opened)
        assert.same({ modified.path }, paths)
      end)
    end)
  )

  it(
    "closes its pivot if creating a split fails",
    helpers.async_test(function()
      with_view(function(view, modified, raw)
        local windows = vim.api.nvim_tabpage_list_wins(view.tabpage)
        local original_cmd = vim.cmd
        local splits = 0
        vim.cmd = function(command)
          if command == "aboveleft vsp" then
            splits = splits + 1
            if splits == 2 then
              error("Injected split failure.")
            end
          end
          return original_cmd(command)
        end
        local ok = async.pawait(view:_set_file(raw))
        vim.cmd = original_cmd
        assert.False(ok)
        assert.are.equal(modified, view.cur_entry)
        local owned = { [view.panel.winid] = true }
        for _, win in ipairs(view.cur_layout.windows) do
          assert.True(win:is_valid())
          owned[win.id] = true
        end
        local current = vim.api.nvim_tabpage_list_wins(view.tabpage)
        assert.equals(#windows, #current)
        for _, winid in ipairs(current) do
          assert.True(owned[winid])
        end
      end)
    end)
  )

  it(
    "does not inherit outgoing window bars or highlight overrides",
    helpers.async_test(function()
      config.setup({ use_icons = false, view = { default = { winbar_info = false } } })
      with_view(function(view, _, raw)
        for _, win in ipairs(view.cur_layout.windows) do
          vim.wo[win.id].winbar = "Outgoing window."
          vim.wo[win.id].winhl = "Normal:Error"
        end
        async.await(view:_set_file(raw))
        local winid = view.cur_layout:get_main_win().id
        assert.equals(vim.go.winbar, vim.wo[winid].winbar)
        assert.is_nil(vim.wo[winid].winhl:find("Normal:Error", 1, true))
      end)
    end)
  )

  it(
    "does not load files for an incomplete layout",
    helpers.async_test(function()
      local Diff2 = require("diffview.scene.layouts.diff_2_hor").Diff2Hor
      local file = {
        is_valid = function()
          return false
        end,
      }
      local layout = Diff2({ a = file })
      Window.load_file = function()
        error("An incomplete layout must not load files.")
      end
      local context = FileOpen()
      local prepared = async.await(layout:prepare_files(context))
      context:finish()
      assert.True(prepared.incomplete)
      assert.same({}, prepared.buffers)
    end)
  )

  for _, operation in ipairs({ "use_entry", "create" }) do
    it(
      "loads inline old-side data once during direct " .. operation,
      helpers.async_test(function()
        with_view(function(view, modified)
          local Inline = require("diffview.scene.layouts.diff_1_inline").Diff1Inline
          modified:convert_layout(Inline)
          local layout = modified.layout:clone()
          local loads = 0
          layout._load_old_lines = async.wrap(function(_, callback)
            loads = loads + 1
            callback({ "a" })
          end)
          layout.pivot_producer = view.cur_layout.pivot_producer
          if operation == "use_entry" then
            layout.b:set_id(view.cur_layout.b.id)
            async.await(layout:use_entry(modified))
            layout.b:set_id(nil)
          else
            async.await(layout:create())
            layout:destroy()
          end
          assert.equals(1, loads)
        end)
      end)
    )
  end

  it(
    "repaints full-width inline deletions after retiring the old layout",
    helpers.async_test(function()
      config.setup({ use_icons = false, view = { inline = { deletion_highlight = "full_width" } } })
      with_view(function(view, modified)
        local Inline = require("diffview.scene.layouts.diff_1_inline").Diff1Inline
        modified:convert_layout(Inline)
        local original_stage = view._stage_layout
        local widths = {}
        view._stage_layout = function(self, source)
          local layout = original_stage(self, source)
          local render, repaint = layout.prepare_render, layout._repaint
          layout.prepare_render = function(target, prepared)
            widths.prepared = vim.api.nvim_win_get_width(target.b.id)
            render(target, prepared)
          end
          layout._repaint = function(target)
            widths.final = vim.api.nvim_win_get_width(target.b.id)
            repaint(target)
          end
          return layout
        end
        async.await(view:_set_file(modified))
        assert.equals(vim.api.nvim_win_get_width(view.cur_layout.b.id), widths.final)
        assert.True(widths.final > widths.prepared)
      end)
    end)
  )

  it(
    "cleans staged windows before restoring a failed presentation",
    helpers.async_test(function()
      with_view(function(view, modified, raw)
        local old_layout = view.cur_layout
        local original_present = old_layout.present_files
        local original_stage = view._stage_layout
        local restored = false
        old_layout.present_files = function(self, context, prepared, notify)
          if context.silent then
            restored = true
            assert.equals(#old_layout.windows + 1, #vim.api.nvim_tabpage_list_wins(view.tabpage))
          end
          return original_present(self, context, prepared, notify)
        end
        view._stage_layout = function(self, source)
          local layout = original_stage(self, source)
          layout.b.install_file = function()
            error("Injected installation failure.")
          end
          return layout
        end
        assert.False(async.pawait(view:_set_file(raw)))
        assert.True(restored)
        assert.are.equal(modified, view.cur_entry)
      end)
    end)
  )

  it(
    "finishes retirement when an outgoing window destructor fails",
    helpers.async_test(function()
      with_view(function(view, _, raw)
        local old_layout = view.cur_layout
        old_layout.a.destroy = function()
          error("Injected outgoing destructor failure.")
        end
        async.await(view:_set_file(raw))
        assert.are.equal(raw, view.cur_entry)
        assert.True(raw.opened)
        assert.False(old_layout:is_valid())
        assert.is_nil(view.layouts[old_layout.class])
        assert.equals(#view.cur_layout.windows + 1, #vim.api.nvim_tabpage_list_wins(view.tabpage))
      end)
    end)
  )

  for _, cancellation in ipairs({ "null", "tab", "close" }) do
    it(
      "keeps history state and focus consistent after " .. cancellation .. " cancellation",
      helpers.async_test(function()
        local repo = helpers.make_repo()
        helpers.write(repo, "init.txt", { "updated" })
        helpers.commit(repo, "Update history fixture.")
        local view, other_tab, resume
        local ok, err = pcall(function()
          view = assert(lib.file_history(nil, { "-C" .. repo, "init.txt" }))
          view:open()
          assert.True(vim.wait(5000, function()
            return view.ready and #view.panel.entries >= 2 and not view:set_file_in_flight()
          end))
          local target = view.panel.entries[2].files[1]
          view:_null_layout()
          for _, file in ipairs(target.layout:owned_files()) do
            file:dispose_buffer()
          end
          Window.load_file = async.wrap(function(self, callback)
            local loaded = async.await(original_load_file(self))
            resume = function()
              callback(loaded)
            end
          end)
          local opening = view:set_file(target, true)
          assert.True(vim.wait(3000, function()
            return resume ~= nil
          end))
          assert.True(view.nulled)
          if cancellation == "null" then
            view:_null_layout()
          elseif cancellation == "tab" then
            vim.cmd("tabnew")
            other_tab = vim.api.nvim_get_current_tabpage()
          else
            view:close()
          end
          Window.load_file = original_load_file
          resume()
          resume = nil
          async.await(opening)
          if other_tab then
            assert.equals(other_tab, vim.api.nvim_get_current_tabpage())
          elseif cancellation == "null" then
            assert.True(view.nulled)
            assert.True(view.cur_layout:is_nulled())
          else
            assert.False(vim.api.nvim_tabpage_is_valid(view.tabpage))
          end
        end)
        Window.load_file = original_load_file
        if resume then
          pcall(resume)
        end
        if other_tab and vim.api.nvim_tabpage_is_valid(other_tab) then
          vim.cmd("tabclose " .. vim.api.nvim_tabpage_get_number(other_tab))
        end
        helpers.close_view(view)
        helpers.cleanup_repo(repo)
        if not ok then
          error(err)
        end
      end)
    )
  end

  it(
    "keeps the null buffer if cancellation runs inside pre_open",
    helpers.async_test(function()
      with_view(function(view)
        local layout = view.cur_layout
        local win = layout.b
        win:open_null()
        local canceled = false
        local function cancel()
          if not canceled then
            canceled = true
            view:_null_layout()
          end
        end
        win.emitter:on("pre_open", cancel)
        local ok, err = pcall(function()
          async.await(win:open_file())
          assert.True(canceled)
          assert.True(view.nulled)
          assert.equals(File.NULL_FILE.bufnr, vim.api.nvim_win_get_buf(win.id))
        end)
        win.emitter:off(cancel)
        if not ok then
          error(err)
        end
      end)
    end)
  )

  it(
    "suppresses stale buffer hooks if cancellation runs inside BufWinEnter",
    helpers.async_test(function()
      with_view(function(view)
        local win = view.cur_layout.b
        win:open_null()
        local canceled = false
        local stale_events = 0
        local function on_enter(_, _, winid)
          if winid == win.id and canceled then
            stale_events = stale_events + 1
          end
        end
        DiffviewGlobal.emitter:on("diff_buf_win_enter", on_enter)
        local autocmd = vim.api.nvim_create_autocmd("BufWinEnter", {
          buffer = win.file.bufnr,
          once = true,
          callback = function()
            canceled = true
            view:_null_layout()
          end,
        })
        local ok, err = pcall(function()
          async.await(win:open_file())
          assert.True(canceled)
          assert.True(view.nulled)
          assert.equals(File.NULL_FILE.bufnr, vim.api.nvim_win_get_buf(win.id))
          assert.equals(0, stale_events)
        end)
        pcall(vim.api.nvim_del_autocmd, autocmd)
        DiffviewGlobal.emitter:off(on_enter)
        if not ok then
          error(err)
        end
      end)
    end)
  )

  it(
    "does not borrow windows when cloning a displayed layout",
    helpers.async_test(function()
      with_view(function(view)
        local layout = view.cur_layout
        local clone = layout:clone()
        for _, win in ipairs(clone.windows) do
          assert.is_nil(win.id)
        end
        clone:destroy()
        assert.True(layout:is_valid())
      end)
    end)
  )

  it(
    "retains displayed bindings throughout asynchronous preparation",
    helpers.async_test(function()
      with_view(function(view, modified, raw)
        local layout = view.cur_layout
        local buffers = {}
        for _, win in ipairs(layout.windows) do
          buffers[#buffers + 1] = vim.api.nvim_win_get_buf(win.id)
        end
        local resume
        Window.load_file = async.wrap(function(self, callback)
          local loaded = async.await(original_load_file(self))
          resume = function()
            callback(loaded)
          end
        end)
        local worker = view:_set_file(raw)
        assert.True(vim.wait(3000, function()
          return resume ~= nil
        end))
        assert.are.equal(modified, view.cur_entry)
        assert.are.equal(layout, view.cur_layout)
        for i, win in ipairs(layout.windows) do
          assert.equals(buffers[i], vim.api.nvim_win_get_buf(win.id))
          assert.are.equal(modified.layout[layout.symbols[i]].file, win.file)
        end
        Window.load_file = original_load_file
        resume()
        async.await(worker)
        assert.are.equal(raw, view.cur_entry)
      end)
    end)
  )

  for _, change_id in ipairs({ false, true }) do
    it(
      "cancels a suspended window open when its " .. (change_id and "ID" or "file") .. " changes",
      helpers.async_test(function()
        with_view(function(view, modified, raw)
          local win = Window({ id = view.cur_layout.b.id, file = raw.layout.b.file })
          local resume
          Window.load_file = async.wrap(function(self, callback)
            local loaded = async.await(original_load_file(self))
            resume = function()
              callback(loaded)
            end
          end)
          local opening = win:open_file()
          assert.True(vim.wait(3000, function()
            return resume ~= nil
          end))
          if change_id then
            win:set_id(view.cur_layout.a.id)
          else
            win:set_file(modified.layout.b.file)
          end
          local bufnr = vim.api.nvim_win_get_buf(win.id)
          resume()
          assert.False(async.await(opening))
          assert.equals(bufnr, vim.api.nvim_win_get_buf(win.id))
        end)
      end)
    )
  end

  it(
    "discards preparation for a replaced layout and drains the replacement request",
    helpers.async_test(function()
      with_view(function(view, _, raw)
        local resume
        Window.load_file = async.wrap(function(self, callback)
          local loaded = async.await(original_load_file(self))
          resume = function()
            callback(loaded)
          end
        end)
        local posts = 0
        view.emitter:on("file_open_post", function()
          posts = posts + 1
        end)
        local worker = view:_set_file(raw)
        assert.True(vim.wait(3000, function()
          return resume ~= nil
        end))
        local replacement = view.cur_layout.class
        raw:convert_layout(replacement)
        assert.are.equal(worker, view:_set_file(raw))
        Window.load_file = original_load_file
        resume()
        async.await(worker)
        assert.are.equal(raw, view.cur_entry)
        assert.are.equal(replacement, view.cur_layout.class)
        assert.equals(1, posts)
      end)
    end)
  )

  it(
    "honours cancellation from file_open_pre before preparing or displaying a file",
    helpers.async_test(function()
      with_view(function(view, _, raw)
        local post_calls = 0
        view.emitter:once("file_open_pre", function()
          view:_null_layout()
        end)
        view.emitter:on("file_open_post", function()
          post_calls = post_calls + 1
        end)
        async.await(view:_set_file(raw))
        assert.True(view.nulled)
        assert.is_nil(view.cur_entry)
        assert.False(raw.opened)
        assert.equals(0, post_calls)
        assert.True(view.cur_layout:is_nulled())
      end)
    end)
  )

  for _, cross_class in ipairs({ false, true }) do
    it(
      "cancels presentation inside BufWinEnter" .. (cross_class and " across layout classes" or ""),
      helpers.async_test(function()
        with_view(function(view, modified, raw)
          local target = cross_class and raw or modified
          async.await(target.layout.b:load_file())
          local old_layout = view.cur_layout
          local post_calls = 0
          view.emitter:on("file_open_post", function()
            post_calls = post_calls + 1
          end)
          if not cross_class then
            old_layout.b:open_null()
          end
          local autocmd = vim.api.nvim_create_autocmd("BufWinEnter", {
            once = true,
            callback = function()
              view:_null_layout()
            end,
          })
          local ok, err = pcall(function()
            async.await(view:_set_file(target))
            assert.True(view.nulled)
            assert.is_nil(view.cur_entry)
            assert.are.equal(old_layout, view.cur_layout)
            assert.True(old_layout:is_valid())
            assert.True(old_layout:is_nulled())
            assert.equals(0, post_calls)
            assert.equals(#old_layout.windows + 1, #vim.api.nvim_tabpage_list_wins(view.tabpage))
          end)
          pcall(vim.api.nvim_del_autocmd, autocmd)
          if not ok then
            error(err)
          end
        end)
      end)
    )
  end

  it(
    "coalesces navigation requested by a synchronous pre-open callback",
    helpers.async_test(function()
      with_view(function(view, modified, raw)
        local joined
        view.emitter:once("file_open_pre", function()
          joined = view:_set_file(modified)
        end)
        local worker = view:_set_file(raw)
        async.await(worker)
        assert.are.equal(worker, joined)
        assert.are.equal(modified, view.cur_entry)
        assert.True(view.cur_layout:is_valid())
        assert.is_nil(view:set_file_in_flight())
      end)
    end)
  )

  it(
    "suppresses file_open_new after a post-open listener cancels the request",
    helpers.async_test(function()
      with_view(function(view, _, raw)
        view.emitter:once("file_open_post", function()
          view:_null_layout()
        end)
        async.await(view:_set_file(raw))
        assert.False(raw.opened)
        assert.True(view.nulled)
        assert.True(view.cur_layout:is_nulled())
      end)
    end)
  )

  it(
    "publishes the entry and layout before notifying files_opened listeners",
    helpers.async_test(function()
      with_view(function(view, _, raw)
        local notified = false
        raw.layout.emitter:once("files_opened", function()
          notified = true
          assert.are.equal(raw, view.cur_entry)
          assert.are.equal(raw.layout.class, view.cur_layout.class)
          for _, win in ipairs(view.cur_layout.windows) do
            assert.equals(win.file.bufnr, vim.api.nvim_win_get_buf(win.id))
          end
        end)
        async.await(view:_set_file(raw))
        assert.True(notified)
      end)
    end)
  )

  it(
    "does not retry a failed buffer change after its callback cancels the request",
    helpers.async_test(function()
      with_view(function(view, _, raw)
        async.await(raw.layout.b:load_file())
        local warned = Window._set_buf_warned
        local autocmd = vim.api.nvim_create_autocmd("BufWinEnter", {
          once = true,
          callback = function()
            view:_null_layout()
            error("Injected buffer-enter failure.")
          end,
        })
        local ok, err = pcall(function()
          async.await(view:_set_file(raw))
          assert.True(view.nulled)
          assert.True(view.cur_layout:is_nulled())
          assert.False(raw.opened)
          assert.equals(warned, Window._set_buf_warned)
        end)
        pcall(vim.api.nvim_del_autocmd, autocmd)
        if not ok then
          error(err)
        end
      end)
    end)
  )

  for _, cancel in ipairs({ false, true }) do
    it(
      "defers inline rendering until old-side preparation completes"
        .. (cancel and " and honours cancellation" or ""),
      helpers.async_test(function()
        config.setup({
          use_icons = false,
          view = { default = { layout = "diff1_inline", focus_diff = false } },
        })
        with_view(function(view, modified, raw)
          local resume
          raw.layout._load_old_lines = async.wrap(function(_, callback)
            resume = function()
              callback({})
            end
          end)
          local worker = view:_set_file(raw)
          assert.True(vim.wait(3000, function()
            return resume ~= nil
          end))
          local bufnr = raw.layout.b.file.bufnr
          assert.are.equal(modified, view.cur_entry)
          assert.equals(0, #vim.api.nvim_buf_get_extmarks(bufnr, inline_diff.ns, 0, -1, {}))
          if cancel then
            view:_null_layout()
          end
          resume()
          async.await(worker)
          if cancel then
            assert.True(view.cur_layout:is_nulled())
            assert.equals(0, #vim.api.nvim_buf_get_extmarks(bufnr, inline_diff.ns, 0, -1, {}))
          else
            assert.are.equal(raw, view.cur_entry)
            assert.True(#vim.api.nvim_buf_get_extmarks(bufnr, inline_diff.ns, 0, -1, {}) > 0)
          end
        end)
      end)
    )
  end

  it(
    "cleans up failed presentation and permits another request",
    helpers.async_test(function()
      with_view(function(view, modified, raw)
        local old_layout = view.cur_layout
        local original_stage = view._stage_layout
        view._stage_layout = function(self, layout)
          local staged = original_stage(self, layout)
          staged.b.install_file = function()
            error("Injected presentation failure.")
          end
          return staged
        end
        local equalalways = vim.o.equalalways
        local ok = async.pawait(view:_set_file(raw))
        assert.False(ok)
        assert.equals(equalalways, vim.o.equalalways)
        assert.are.equal(modified, view.cur_entry)
        assert.are.equal(old_layout, view.cur_layout)
        assert.True(old_layout:is_valid())
        assert.is_nil(view:set_file_in_flight())
        assert.is_nil(view.layouts[raw.layout.class])
        assert.equals(#old_layout.windows + 1, #vim.api.nvim_tabpage_list_wins(view.tabpage))
        view._stage_layout = original_stage
        async.await(view:_set_file(raw))
        assert.are.equal(raw, view.cur_entry)
      end)
    end)
  )

  for _, cross_class in ipairs({ false, true }) do
    it(
      "restores the displayed entry after a callback switches tabpages"
        .. (cross_class and " across layout classes" or ""),
      helpers.async_test(function()
        with_view(function(view, modified, raw)
          local layout = view.cur_layout
          local target = cross_class and raw or modified
          async.await(target.layout.b:load_file())
          if not cross_class then
            layout.b:open_null()
          end
          local other_tab
          local autocmd = vim.api.nvim_create_autocmd("BufWinEnter", {
            once = true,
            nested = true,
            callback = function()
              vim.cmd("tabnew")
              other_tab = vim.api.nvim_get_current_tabpage()
            end,
          })
          local ok, err = pcall(function()
            async.await(view:_set_file(target))
            assert.True(other_tab ~= nil)
            assert.True(vim.api.nvim_tabpage_is_valid(other_tab))
            assert.equals(1, #vim.api.nvim_tabpage_list_wins(other_tab))
            assert.are.equal(layout, view.cur_layout)
            assert.are.equal(modified, view.cur_entry)
            for _, win in ipairs(layout.windows) do
              assert.equals(win.file.bufnr, vim.api.nvim_win_get_buf(win.id))
            end
            vim.api.nvim_set_current_tabpage(view.tabpage)
            if view:set_file_in_flight() then
              async.await(view:set_file_in_flight())
            end
          end)
          pcall(vim.api.nvim_del_autocmd, autocmd)
          if other_tab and vim.api.nvim_tabpage_is_valid(other_tab) then
            vim.cmd("tabclose " .. vim.api.nvim_tabpage_get_number(other_tab))
          end
          if not ok then
            error(err)
          end
        end)
      end)
    )
  end

  it(
    "defers a close requested from a buffer-enter callback until presentation unwinds",
    helpers.async_test(function()
      with_view(function(view, _, raw)
        local tabpage = view.tabpage
        async.await(raw.layout.b:load_file())
        local autocmd = vim.api.nvim_create_autocmd("BufWinEnter", {
          once = true,
          callback = function()
            assert.True(view:close())
            assert.True(vim.api.nvim_tabpage_is_valid(tabpage))
          end,
        })
        local ok, err = pcall(function()
          async.await(view:_set_file(raw))
          assert.False(vim.api.nvim_tabpage_is_valid(tabpage))
          assert.False(raw.opened)
          assert.is_nil(view:set_file_in_flight())
        end)
        pcall(vim.api.nvim_del_autocmd, autocmd)
        if not ok then
          error(err)
        end
      end)
    end)
  )
end)
