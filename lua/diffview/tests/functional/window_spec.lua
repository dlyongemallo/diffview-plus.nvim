local async = require("diffview.async")
local config = require("diffview.config")
local control = require("diffview.control")
local File = require("diffview.vcs.file").File
local GitRev = require("diffview.vcs.adapters.git.rev").GitRev
local RevType = require("diffview.vcs.rev").RevType
local Window = require("diffview.scene.window").Window
local helpers = require("diffview.tests.helpers")

local Signal = control.Signal

---Create a mock adapter with optional overrides.
---@param overrides? table
---@return table
local function mock_adapter(overrides)
  return vim.tbl_deep_extend("force", {
    ctx = {
      toplevel = vim.uv.cwd(),
      dir = vim.uv.cwd(),
    },
    is_binary = function()
      return false
    end,
  }, overrides or {})
end

---Create a Window attached to a File with the given adapter.
---@param adapter table
---@param file_opts? table
---@return Window, vcs.File
local function make_window(adapter, file_opts)
  local file = File(vim.tbl_extend("force", {
    adapter = adapter,
    path = "README.md",
    kind = "working",
    rev = GitRev(RevType.COMMIT, "abc1234"),
  }, file_opts or {}))

  local win = Window({
    id = vim.api.nvim_get_current_win(),
  })
  win:set_file(file)

  return win, file
end

describe("diffview.scene.window", function()
  it(
    "load_file bails out if the file is inactive",
    helpers.async_test(function()
      local show_called = false
      local adapter = mock_adapter({
        show = async.wrap(function(_, _, _, callback)
          show_called = true
          callback(nil, { "data" })
        end),
      })

      local win, file = make_window(adapter)
      file.active = false

      local ok = async.await(win:load_file())

      assert.False(ok)
      -- show should never have been called since we bailed before create_buffer.
      assert.False(show_called)
    end)
  )

  describe("_save_winopts option scoping", function()
    -- Process-global options (e.g., "scrollopt") are managed by `View`, not
    -- `Window`. `_save_winopts` and `apply_file_winopts` must ignore them
    -- rather than erroring via `vim.wo` or mutating `vim.o`.

    it("ignores global-only options without erroring or mutating vim.o", function()
      local adapter = mock_adapter()
      local win, file = make_window(adapter)

      file.winopts = {
        scrollopt = { "ver", "hor", "jump" },
        diff = true,
      }

      local bufnr = vim.api.nvim_create_buf(false, true)
      file.bufnr = bufnr
      Window.winopt_store[bufnr] = nil
      Window._winopt_meta[bufnr] = nil

      local orig_scrollopt = vim.o.scrollopt
      vim.o.scrollopt = "ver"

      win:_save_winopts()
      win:apply_file_winopts()

      local store = Window.winopt_store[bufnr]
      assert.is_not_nil(store)
      assert.is_nil(store.scrollopt)
      assert.equals("ver", vim.o.scrollopt)

      -- Clean up.
      vim.o.scrollopt = orig_scrollopt
      Window.winopt_store[bufnr] = nil
      Window._winopt_meta[bufnr] = nil
      vim.api.nvim_buf_delete(bufnr, { force = true })
    end)

    it("apply_null_winopts does not mutate global scrollopt", function()
      local adapter = mock_adapter()
      local win = make_window(adapter)

      local orig_scrollopt = vim.o.scrollopt
      vim.o.scrollopt = "ver,jump"

      win:apply_null_winopts()

      assert.equals("ver,jump", vim.o.scrollopt)
      vim.o.scrollopt = orig_scrollopt
    end)

    it("reads window-local options via local scope", function()
      local adapter = mock_adapter()
      local win, file = make_window(adapter)

      local bufnr = vim.api.nvim_create_buf(false, true)
      file.bufnr = bufnr
      Window.winopt_store[bufnr] = nil
      Window._winopt_meta[bufnr] = nil

      -- Use only a window-local option.
      file.winopts = { diff = true }

      -- Set a known value via local scope so we can verify it is read from there.
      local winid = win.id
      local orig_diff = vim.wo[winid].diff
      vim.api.nvim_set_option_value("diff", false, { scope = "local", win = winid })

      win:_save_winopts()

      local store = Window.winopt_store[bufnr]
      assert.is_not_nil(store)
      assert.is_false(store.diff)

      -- Restore mutated window option.
      vim.api.nvim_set_option_value("diff", orig_diff, { scope = "local", win = winid })
      Window.winopt_store[bufnr] = nil
      Window._winopt_meta[bufnr] = nil
      vim.api.nvim_buf_delete(bufnr, { force = true })
    end)

    it("does not overwrite an existing store entry", function()
      local adapter = mock_adapter()
      local win, file = make_window(adapter)

      local bufnr = vim.api.nvim_create_buf(false, true)
      file.bufnr = bufnr

      -- Pre-populate the store.
      Window.winopt_store[bufnr] = { diff = true }

      file.winopts = { diff = false, scrollopt = { "ver" } }
      win:_save_winopts()

      -- The store should be unchanged.
      assert.is_true(Window.winopt_store[bufnr].diff)
      assert.is_nil(Window.winopt_store[bufnr].scrollopt)

      Window.winopt_store[bufnr] = nil
      vim.api.nvim_buf_delete(bufnr, { force = true })
    end)

    it("handles winopts with only global-only options", function()
      local adapter = mock_adapter()
      local win, file = make_window(adapter)

      local bufnr = vim.api.nvim_create_buf(false, true)
      file.bufnr = bufnr
      Window.winopt_store[bufnr] = nil
      Window._winopt_meta[bufnr] = nil

      -- Only scrollopt, no window-local options.
      file.winopts = { scrollopt = { "ver", "hor" } }

      win:_save_winopts()

      local store = Window.winopt_store[bufnr]
      assert.is_not_nil(store)
      -- Global-only options are ignored by `Window`; `diff` was not requested.
      assert.is_nil(store.scrollopt)
      assert.is_nil(store.diff)

      Window.winopt_store[bufnr] = nil
      Window._winopt_meta[bufnr] = nil
      vim.api.nvim_buf_delete(bufnr, { force = true })
    end)
  end)

  describe("diff_buf_ctx", function()
    it("describes the buffer's position, revision and repository", function()
      local adapter = mock_adapter({ config_key = "git" })
      local win = make_window(adapter, {
        path = "lua/foo.lua",
        symbol = "a",
        rev = GitRev(RevType.COMMIT, "abc1234", true),
      })
      win.parent = { name = "diff2_horizontal" }

      assert.same({
        symbol = "a",
        layout_name = "diff2_horizontal",
        rev = { type = "COMMIT", commit = "abc1234", tracks_head = true },
        path = "lua/foo.lua",
        toplevel = adapter.ctx.toplevel,
        adapter = "git",
      }, win:diff_buf_ctx())
    end)

    it("reports the stage of an index revision", function()
      local win = make_window(mock_adapter(), {
        symbol = "b",
        rev = GitRev(RevType.STAGE, 2),
      })
      win.parent = { name = "diff3_mixed" }

      assert.same({ type = "STAGE", stage = 2, tracks_head = false }, win:diff_buf_ctx().rev)
    end)

    it("leaves the repository fields unset outside a repository", function()
      local win = make_window(mock_adapter(), {
        path = "/tmp/a.txt",
        symbol = "a",
        rev = GitRev(RevType.LOCAL),
      })
      win.parent = { name = "diff2_horizontal" }

      local ctx = win:diff_buf_ctx()
      assert.is_nil(ctx.adapter)
      assert.is_nil(ctx.toplevel)
      assert.equals("/tmp/a.txt", ctx.path)
    end)
  end)

  describe("open_file view.foldlevel", function()
    -- Regression (#121): `view.foldlevel` must be copied onto the window's
    -- `foldlevel` option when the diff buffer is shown, even if the file's
    -- preset `winopts` table does not already have a `foldlevel` key.

    local original_config
    local test_winid

    before_each(function()
      original_config = vim.deepcopy(config.get_config())
      -- Run each test in a dedicated split so `apply_file_winopts` cannot
      -- leak window-local option changes (foldlevel, diff, scrollbind, ...)
      -- into the surrounding test-runner window.
      vim.cmd("new")
      test_winid = vim.api.nvim_get_current_win()
    end)

    after_each(function()
      config.setup(original_config)
      if test_winid and vim.api.nvim_win_is_valid(test_winid) then
        vim.api.nvim_win_close(test_winid, true)
      end
      test_winid = nil
    end)

    ---Minimal parent stub for `Window.open_file`: supplies the `name` field
    ---that the `diff_buf_win_enter` emitter reads, plus an `instanceof` that
    ---always returns false so `config.get_layout_keymaps` falls through to
    ---nil (no layout-specific keymaps are registered).
    local function stub_parent()
      return {
        name = "test",
        instanceof = function()
          return false
        end,
      }
    end

    it(
      "propagates the configured value to the window",
      helpers.async_test(function()
        config.setup({ view = { foldlevel = 77 } })

        local adapter = mock_adapter()
        local bufnr = vim.api.nvim_create_buf(false, true)
        local win, file = make_window(adapter)
        file.bufnr = bufnr
        file.loaded = true
        win.parent = stub_parent()

        async.await(win:open_file())

        assert.equals(77, vim.wo[win.id].foldlevel)

        -- Close the dedicated window before deleting the buffer it displays,
        -- so buffer deletion does not force an unrelated window onto `bufnr`.
        if vim.api.nvim_win_is_valid(test_winid) then
          vim.api.nvim_win_close(test_winid, true)
        end
        test_winid = nil
        Window.winopt_store[bufnr] = nil
        vim.api.nvim_buf_delete(bufnr, { force = true })
      end)
    )

    it(
      "applies the configured value even when `file.winopts` omits `foldlevel`",
      helpers.async_test(function()
        config.setup({ view = { foldlevel = 77 } })

        local adapter = mock_adapter()
        local bufnr = vim.api.nvim_create_buf(false, true)
        local win, file = make_window(adapter)
        file.bufnr = bufnr
        file.loaded = true
        -- Custom winopts table that lacks a `foldlevel` key: the fix must
        -- still populate it from config so the user override is not dropped.
        file.winopts = { diff = true, scrollbind = true, cursorbind = true }
        win.parent = stub_parent()

        async.await(win:open_file())

        assert.equals(77, vim.wo[win.id].foldlevel)

        if vim.api.nvim_win_is_valid(test_winid) then
          vim.api.nvim_win_close(test_winid, true)
        end
        test_winid = nil
        Window.winopt_store[bufnr] = nil
        vim.api.nvim_buf_delete(bufnr, { force = true })
      end)
    )

    it(
      "preserves the layout's `foldlevel` for non-diff windows (`diff = false`)",
      helpers.async_test(function()
        -- `diff1_raw` opens the buffer as a plain file, so the user's
        -- `view.foldlevel` (which targets diff buffers) must not clobber
        -- the layout's high foldlevel.
        config.setup({ view = { foldlevel = 0 } })

        local adapter = mock_adapter()
        local bufnr = vim.api.nvim_create_buf(false, true)
        local win, file = make_window(adapter)
        file.bufnr = bufnr
        file.loaded = true
        file.winopts = {
          diff = false,
          scrollbind = false,
          cursorbind = false,
          foldmethod = "manual",
          foldlevel = 99,
        }
        win.parent = stub_parent()

        async.await(win:open_file())

        assert.equals(99, vim.wo[win.id].foldlevel)

        if vim.api.nvim_win_is_valid(test_winid) then
          vim.api.nvim_win_close(test_winid, true)
        end
        test_winid = nil
        Window.winopt_store[bufnr] = nil
        vim.api.nvim_buf_delete(bufnr, { force = true })
      end)
    )

    -- Regression (#299): fold winopts must be skipped on the content
    -- side of an added/deleted file, so the buffer's own folding
    -- (ftplugin, treesitter, ufo, ...) survives.
    it(
      "does not override fold options when the paired window's file is nulled",
      helpers.async_test(function()
        config.setup({ view = { foldlevel = 0 } })

        local adapter = mock_adapter()
        local bufnr = vim.api.nvim_create_buf(false, true)
        local win, file = make_window(adapter)
        file.bufnr = bufnr
        file.loaded = true

        local sibling_file = { nulled = true }
        local sibling_win = { file = sibling_file }
        win.parent = vim.tbl_extend("force", stub_parent(), { windows = { win, sibling_win } })

        -- Values distinct from what `winopts` would install, so survival
        -- proves the override was skipped rather than coincidentally matching.
        vim.wo[win.id].foldmethod = "marker"
        vim.wo[win.id].foldlevel = 42
        vim.wo[win.id].foldenable = false

        async.await(win:open_file())

        assert.equals("marker", vim.wo[win.id].foldmethod)
        assert.equals(42, vim.wo[win.id].foldlevel)
        assert.is_false(vim.wo[win.id].foldenable)

        if vim.api.nvim_win_is_valid(test_winid) then
          vim.api.nvim_win_close(test_winid, true)
        end
        test_winid = nil
        Window.winopt_store[bufnr] = nil
        vim.api.nvim_buf_delete(bufnr, { force = true })
      end)
    )

    it(
      "still applies fold options when no sibling window is nulled",
      helpers.async_test(function()
        config.setup({ view = { foldlevel = 0 } })

        local adapter = mock_adapter()
        local bufnr = vim.api.nvim_create_buf(false, true)
        local win, file = make_window(adapter)
        file.bufnr = bufnr
        file.loaded = true

        local sibling_file = { nulled = false }
        local sibling_win = { file = sibling_file }
        win.parent = vim.tbl_extend("force", stub_parent(), { windows = { win, sibling_win } })

        vim.wo[win.id].foldmethod = "marker"

        async.await(win:open_file())

        assert.equals("diff", vim.wo[win.id].foldmethod)
        assert.equals(0, vim.wo[win.id].foldlevel)

        if vim.api.nvim_win_is_valid(test_winid) then
          vim.api.nvim_win_close(test_winid, true)
        end
        test_winid = nil
        Window.winopt_store[bufnr] = nil
        vim.api.nvim_buf_delete(bufnr, { force = true })
      end)
    )

    -- Regression: `Layout.open_files` yields between its load loop and its
    -- open loop. A rapid navigation in that gap deactivates the in-flight
    -- file; bailing on `active=false` here used to leave the window holding
    -- the `open_null` placeholder while `file.loaded=true` claimed the
    -- buffer was ready, tripping `jump_to_first_change` (silent `]c` on an
    -- empty buffer; "Cursor position outside buffer" in `diff1_inline`).
    -- Once the buffer is populated, displaying it is cheap, so `open_file`
    -- proceeds regardless of `active`.
    it(
      "displays an already-loaded buffer even when the file got deactivated",
      helpers.async_test(function()
        local adapter = mock_adapter()
        local bufnr = vim.api.nvim_create_buf(false, true)
        local win, file = make_window(adapter)
        file.bufnr = bufnr
        file.loaded = true
        file.active = false -- deactivated post-load.
        win.parent = stub_parent()

        async.await(win:open_file())

        assert.equals(bufnr, vim.api.nvim_win_get_buf(win.id))

        if vim.api.nvim_win_is_valid(test_winid) then
          vim.api.nvim_win_close(test_winid, true)
        end
        test_winid = nil
        Window.winopt_store[bufnr] = nil
        vim.api.nvim_buf_delete(bufnr, { force = true })
      end)
    )

    -- `view.winfixbuf` opts users into `winfixbuf` on diff windows, so that
    -- an external `nvim_win_set_buf` (LSP jumps, `gf`, quickfix, ...) fails
    -- loudly with `E1513` instead of silently displacing the diff buffer.
    -- Diffview's own file cycling and layout rebuilds bypass the guard via
    -- `utils.set_win_buf`.
    it(
      "sets `winfixbuf` on the window when `view.winfixbuf` is enabled",
      helpers.async_test(function()
        config.setup({ view = { winfixbuf = true } })

        local adapter = mock_adapter()
        local bufnr = vim.api.nvim_create_buf(false, true)
        local win, file = make_window(adapter)
        file.bufnr = bufnr
        file.loaded = true
        win.parent = stub_parent()

        async.await(win:open_file())

        assert.is_true(vim.wo[win.id].winfixbuf)

        vim.wo[win.id].winfixbuf = false
        if vim.api.nvim_win_is_valid(test_winid) then
          vim.api.nvim_win_close(test_winid, true)
        end
        test_winid = nil
        Window.winopt_store[bufnr] = nil
        vim.api.nvim_buf_delete(bufnr, { force = true })
      end)
    )

    it(
      "leaves `winfixbuf` off when `view.winfixbuf` is disabled (default)",
      helpers.async_test(function()
        config.setup({ view = { winfixbuf = false } })

        local adapter = mock_adapter()
        local bufnr = vim.api.nvim_create_buf(false, true)
        local win, file = make_window(adapter)
        file.bufnr = bufnr
        file.loaded = true
        win.parent = stub_parent()

        async.await(win:open_file())

        assert.is_false(vim.wo[win.id].winfixbuf)

        if vim.api.nvim_win_is_valid(test_winid) then
          vim.api.nvim_win_close(test_winid, true)
        end
        test_winid = nil
        Window.winopt_store[bufnr] = nil
        vim.api.nvim_buf_delete(bufnr, { force = true })
      end)
    )

    it(
      "blocks external buffer swaps with E1513 but internal `set_win_buf` still works",
      helpers.async_test(function()
        config.setup({ view = { winfixbuf = true } })

        local adapter = mock_adapter()
        local bufnr = vim.api.nvim_create_buf(false, true)
        local win, file = make_window(adapter)
        file.bufnr = bufnr
        file.loaded = true
        win.parent = stub_parent()

        async.await(win:open_file())

        -- External swap (LSP jump / `gf` / quickfix all end up here) trips E1513.
        local intruder = vim.api.nvim_create_buf(false, true)
        local ok, err = pcall(vim.api.nvim_win_set_buf, win.id, intruder)
        assert.is_false(ok)
        assert.is_truthy(tostring(err):find("E1513"))
        assert.equals(bufnr, vim.api.nvim_win_get_buf(win.id))

        -- Internal swap (file cycling / layout rebuild) goes through
        -- `utils.set_win_buf` and is allowed. `winfixbuf` is restored after.
        local utils = require("diffview.utils")
        local next_buf = vim.api.nvim_create_buf(false, true)
        local success = utils.set_win_buf(win.id, next_buf)
        assert.is_true(success)
        assert.equals(next_buf, vim.api.nvim_win_get_buf(win.id))
        assert.is_true(vim.wo[win.id].winfixbuf)

        vim.wo[win.id].winfixbuf = false
        if vim.api.nvim_win_is_valid(test_winid) then
          vim.api.nvim_win_close(test_winid, true)
        end
        test_winid = nil
        Window.winopt_store[bufnr] = nil
        vim.api.nvim_buf_delete(bufnr, { force = true })
        vim.api.nvim_buf_delete(intruder, { force = true })
        vim.api.nvim_buf_delete(next_buf, { force = true })
      end)
    )

    it(
      "forwards view.*.disable_codelens to File:attach_buffer",
      helpers.async_test(function()
        config.setup({
          view = {
            default = { disable_codelens = false },
            merge_tool = { disable_codelens = true },
          },
        })

        local captured = {}
        local orig_attach = File.attach_buffer
        File.attach_buffer = function(file_self, force, opt)
          captured[#captured + 1] = {
            kind = file_self.kind,
            disable_codelens = opt and opt.disable_codelens,
          }
          return orig_attach(file_self, force, opt)
        end

        local ok, err = pcall(function()
          local adapter = mock_adapter()
          local bufnr_a = vim.api.nvim_create_buf(false, true)
          local win_a, file_a = make_window(adapter, { kind = "working" })
          file_a.bufnr = bufnr_a
          file_a.loaded = true
          win_a.parent = stub_parent()

          async.await(win_a:open_file())
          win_a:detach_file()

          local bufnr_b = vim.api.nvim_create_buf(false, true)
          local win_b, file_b = make_window(adapter, { kind = "conflicting" })
          file_b.bufnr = bufnr_b
          file_b.loaded = true
          win_b.parent = stub_parent()

          async.await(win_b:open_file())
          win_b:detach_file()

          Window.winopt_store[bufnr_a] = nil
          Window.winopt_store[bufnr_b] = nil
          vim.api.nvim_buf_delete(bufnr_a, { force = true })
          vim.api.nvim_buf_delete(bufnr_b, { force = true })
        end)

        File.attach_buffer = orig_attach
        assert.is_true(ok, tostring(err))
        assert.equals(2, #captured)
        assert.equals("working", captured[1].kind)
        assert.is_false(captured[1].disable_codelens)
        assert.equals("conflicting", captured[2].kind)
        assert.is_true(captured[2].disable_codelens)
      end)
    )
  end)

  it(
    "load_file suppresses error when create_buffer is cancelled mid-async",
    helpers.async_test(function()
      local yield_signal = Signal("yield")
      local produce_data_started = Signal("produce_data_started")

      local adapter = mock_adapter({
        show = async.wrap(function(_, _, _, callback)
          produce_data_started:send()
          async.await(yield_signal)
          callback(nil, { "data" })
        end),
      })

      local win, file = make_window(adapter)

      -- Start load_file in a separate thread so we can deactivate mid-flight.
      local load_ok

      local load_thread = async.void(function()
        load_ok = async.await(win:load_file())
      end)

      load_thread()

      -- Wait until we're inside produce_data (the show mock).
      async.await(produce_data_started)

      -- Deactivate and let the show mock finish.
      file.active = false
      yield_signal:send()
      async.await(async.scheduler())

      -- load_file should report failure without a user-visible error.
      assert.False(load_ok)
      assert.is_nil(file.bufnr)
    end)
  )

  describe("LspAttach diff folding preservation", function()
    local api = vim.api
    local original_config
    local test_augroup
    local created_wins
    local created_bufs
    local hooks_to_clear

    local function stub_parent()
      return {
        name = "test",
        instanceof = function()
          return false
        end,
      }
    end

    local function new_split_win()
      vim.cmd("new")
      local winid = api.nvim_get_current_win()
      created_wins[#created_wins + 1] = winid
      return winid
    end

    local function new_buf(lines)
      local bufnr = api.nvim_create_buf(true, true)
      if lines then
        api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
      end
      created_bufs[#created_bufs + 1] = bufnr
      return bufnr
    end

    local function lsp_fold_autocmds()
      local ok, autocmds = pcall(api.nvim_get_autocmds, { group = "diffview.window.lsp_fold" })
      return ok and autocmds or {}
    end

    local function flush_schedules()
      async.await(async.schedule_now())
      async.await(async.schedule_now())
      async.await(async.schedule_now())
    end

    before_each(function()
      original_config = vim.deepcopy(config.get_config())
      test_augroup = api.nvim_create_augroup("diffview_test_lsp_fold", { clear = true })
      created_wins = {}
      created_bufs = {}
      hooks_to_clear = {}
    end)

    after_each(function()
      pcall(api.nvim_del_augroup_by_id, test_augroup)
      for _, entry in ipairs(hooks_to_clear) do
        DiffviewGlobal.emitter:off(entry.cb, entry.event)
      end
      for _, winid in ipairs(created_wins) do
        if api.nvim_win_is_valid(winid) then
          pcall(api.nvim_win_close, winid, true)
        end
      end
      for _, bufnr in ipairs(created_bufs) do
        Window.winopt_store[bufnr] = nil
        Window._winopt_meta[bufnr] = nil
        if api.nvim_buf_is_valid(bufnr) then
          pcall(api.nvim_buf_delete, bufnr, { force = true })
        end
      end
      config.setup(original_config)
    end)

    it(
      "restores foldmethod=diff when a pre-registered LspAttach writes foldmethod=expr",
      helpers.async_test(function()
        -- Register the user's LspAttach handler BEFORE Diffview opens the
        -- window so it runs ahead of Diffview's own LspAttach guard.
        api.nvim_create_autocmd("LspAttach", {
          group = test_augroup,
          callback = function(ev)
            for _, w in ipairs(vim.fn.win_findbuf(ev.buf)) do
              vim.wo[w][0].foldmethod = "expr"
              vim.wo[w][0].foldexpr = "v:lua.vim.lsp.foldexpr()"
            end
          end,
        })

        local winid = new_split_win()
        local bufnr = new_buf({ "a", "b", "c" })
        api.nvim_win_set_buf(winid, bufnr)
        api.nvim_set_option_value("foldmethod", "manual", { scope = "local", win = winid })
        api.nvim_set_option_value("foldexpr", "0", { scope = "local", win = winid })

        local adapter = mock_adapter()
        local win, file = make_window(adapter, { rev = GitRev(RevType.LOCAL) })
        file.bufnr = bufnr
        file.loaded = true
        win.parent = stub_parent()

        async.await(win:open_file())
        assert.equals("diff", vim.wo[winid].foldmethod)
        assert.equals("manual", Window.winopt_store[bufnr].foldmethod)
        assert.equals("0", Window.winopt_store[bufnr].foldexpr)

        api.nvim_exec_autocmds("LspAttach", { buffer = bufnr, modeline = false })
        -- Pre-registered synchronous handler is repaired immediately.
        assert.equals("diff", vim.wo[winid].foldmethod)

        flush_schedules()
        assert.equals("diff", vim.wo[winid].foldmethod)
        assert.equals("expr", Window.winopt_store[bufnr].foldmethod)
        assert.equals("v:lua.vim.lsp.foldexpr()", Window.winopt_store[bufnr].foldexpr)

        -- Closing the diff window repairs b_wininfo so opening the buffer in
        -- an ordinary window inherits the LSP folding options.
        win:close(true)
        local normal_win = new_split_win()
        api.nvim_win_set_buf(normal_win, bufnr)
        assert.equals("expr", vim.wo[normal_win].foldmethod)
        assert.equals("v:lua.vim.lsp.foldexpr()", vim.wo[normal_win].foldexpr)
      end)
    )

    it(
      "restores foldmethod=diff for post-registered and vim.schedule-deferred LspAttach handlers",
      helpers.async_test(function()
        local winid = new_split_win()
        local bufnr = new_buf({ "a", "b", "c" })
        api.nvim_win_set_buf(winid, bufnr)
        api.nvim_set_option_value("foldmethod", "indent", { scope = "local", win = winid })

        local adapter = mock_adapter()
        local win, file = make_window(adapter, { rev = GitRev(RevType.LOCAL) })
        file.bufnr = bufnr
        file.loaded = true
        win.parent = stub_parent()

        async.await(win:open_file())
        assert.equals("diff", vim.wo[winid].foldmethod)

        -- Register AFTER Diffview's guard and defer via vim.schedule (mirrors
        -- lazy-loaded LSP plugins and `vim.schedule_wrap` `on_attach` hooks).
        api.nvim_create_autocmd("LspAttach", {
          group = test_augroup,
          callback = function(ev)
            vim.schedule(function()
              for _, w in ipairs(vim.fn.win_findbuf(ev.buf)) do
                vim.wo[w][0].foldmethod = "expr"
                vim.wo[w][0].foldexpr = "v:lua.vim.lsp.foldexpr()"
              end
            end)
          end,
        })

        api.nvim_exec_autocmds("LspAttach", { buffer = bufnr, modeline = false })
        flush_schedules()

        assert.equals("diff", vim.wo[winid].foldmethod)
        assert.equals("expr", Window.winopt_store[bufnr].foldmethod)
        assert.equals("v:lua.vim.lsp.foldexpr()", Window.winopt_store[bufnr].foldexpr)
      end)
    )

    it(
      "restores a focused sibling diff window when LspAttach targets nvim_get_current_win",
      helpers.async_test(function()
        local winid_a = new_split_win()
        local buf_a = new_buf({ "old" })
        local adapter = mock_adapter()
        local win_a, file_a = make_window(adapter, { rev = GitRev(RevType.COMMIT, "abc1234") })
        file_a.bufnr = buf_a
        file_a.loaded = true
        win_a.parent = stub_parent()
        async.await(win_a:open_file())

        local winid_b = new_split_win()
        local buf_b = new_buf({ "new" })
        local win_b, file_b = make_window(adapter, { rev = GitRev(RevType.LOCAL) })
        file_b.bufnr = buf_b
        file_b.loaded = true
        win_b.parent = stub_parent()
        async.await(win_b:open_file())

        -- Focus the left-hand COMMIT window while LspAttach fires for the
        -- right-hand LOCAL buffer, as in `:h vim.lsp.foldexpr()`.
        api.nvim_set_current_win(winid_a)
        api.nvim_create_autocmd("LspAttach", {
          group = test_augroup,
          callback = function()
            local w = api.nvim_get_current_win()
            vim.wo[w][0].foldmethod = "expr"
            vim.wo[w][0].foldexpr = "v:lua.vim.lsp.foldexpr()"
          end,
        })

        api.nvim_exec_autocmds("LspAttach", { buffer = buf_b, modeline = false })
        flush_schedules()

        assert.equals("diff", vim.wo[winid_a].foldmethod)
        assert.equals("diff", vim.wo[winid_b].foldmethod)
        assert.is_nil(Window.winopt_store[buf_a])
      end)
    )

    it(
      "records LSP foldexpr in winopt_store when LspAttach updates only foldexpr",
      helpers.async_test(function()
        local winid = new_split_win()
        local bufnr = new_buf({ "a", "b" })
        api.nvim_win_set_buf(winid, bufnr)
        api.nvim_set_option_value("foldmethod", "expr", { scope = "local", win = winid })
        api.nvim_set_option_value(
          "foldexpr",
          "v:lua.vim.treesitter.foldexpr()",
          { scope = "local", win = winid }
        )

        local adapter = mock_adapter()
        local win, file = make_window(adapter, { rev = GitRev(RevType.LOCAL) })
        file.bufnr = bufnr
        file.loaded = true
        win.parent = stub_parent()

        async.await(win:open_file())
        assert.equals("diff", vim.wo[winid].foldmethod)
        assert.equals("v:lua.vim.treesitter.foldexpr()", Window.winopt_store[bufnr].foldexpr)

        api.nvim_create_autocmd("LspAttach", {
          group = test_augroup,
          callback = function(ev)
            for _, w in ipairs(vim.fn.win_findbuf(ev.buf)) do
              vim.wo[w][0].foldexpr = "v:lua.vim.lsp.foldexpr()"
            end
          end,
        })

        api.nvim_exec_autocmds("LspAttach", { buffer = bufnr, modeline = false })
        flush_schedules()

        assert.equals("diff", vim.wo[winid].foldmethod)
        assert.equals("expr", Window.winopt_store[bufnr].foldmethod)
        assert.equals("v:lua.vim.lsp.foldexpr()", Window.winopt_store[bufnr].foldexpr)
      end)
    )

    it(
      "respects diff_buf_win_enter hooks that explicitly change foldmethod",
      helpers.async_test(function()
        local winid = new_split_win()
        local bufnr = new_buf({ "a", "b" })
        api.nvim_win_set_buf(winid, bufnr)

        local hook_cb = function(_, _, w)
          if w == winid then
            vim.wo[w][0].foldmethod = "expr"
          end
        end
        DiffviewGlobal.emitter:on("diff_buf_win_enter", hook_cb)
        hooks_to_clear[#hooks_to_clear + 1] = { event = "diff_buf_win_enter", cb = hook_cb }

        local adapter = mock_adapter()
        local win, file = make_window(adapter, { rev = GitRev(RevType.LOCAL) })
        file.bufnr = bufnr
        file.loaded = true
        win.parent = stub_parent()

        async.await(win:open_file())
        assert.equals("expr", vim.wo[winid].foldmethod)

        api.nvim_create_autocmd("LspAttach", {
          group = test_augroup,
          callback = function(ev)
            for _, w in ipairs(vim.fn.win_findbuf(ev.buf)) do
              vim.wo[w][0].foldmethod = "expr"
              vim.wo[w][0].foldexpr = "v:lua.vim.lsp.foldexpr()"
            end
          end,
        })

        api.nvim_exec_autocmds("LspAttach", { buffer = bufnr, modeline = false })
        flush_schedules()

        assert.equals("expr", vim.wo[winid].foldmethod)
      end)
    )

    it(
      "does not override LspAttach folding on solo content side or non-diff windows",
      helpers.async_test(function()
        api.nvim_create_autocmd("LspAttach", {
          group = test_augroup,
          callback = function(ev)
            for _, w in ipairs(vim.fn.win_findbuf(ev.buf)) do
              vim.wo[w][0].foldmethod = "expr"
              vim.wo[w][0].foldexpr = "v:lua.vim.lsp.foldexpr()"
            end
          end,
        })

        -- 1. Solo content side of an added/deleted file (paired side nulled).
        local solo_winid = new_split_win()
        local solo_buf = new_buf({ "added" })
        local adapter = mock_adapter()
        local solo_win, solo_file = make_window(adapter, { rev = GitRev(RevType.LOCAL) })
        solo_file.bufnr = solo_buf
        solo_file.loaded = true
        solo_win.parent = vim.tbl_extend("force", stub_parent(), {
          windows = { solo_win, { file = { nulled = true } } },
        })
        async.await(solo_win:open_file())

        api.nvim_exec_autocmds("LspAttach", { buffer = solo_buf, modeline = false })
        flush_schedules()
        assert.equals("expr", vim.wo[solo_winid].foldmethod)

        -- 2. Non-diff window (e.g., `diff1_raw` with `diff = false`).
        local raw_winid = new_split_win()
        local raw_buf = new_buf({ "raw" })
        local raw_win, raw_file = make_window(adapter, { rev = GitRev(RevType.LOCAL) })
        raw_file.bufnr = raw_buf
        raw_file.loaded = true
        raw_file.winopts = {
          diff = false,
          scrollbind = false,
          cursorbind = false,
          foldmethod = "manual",
          foldlevel = 99,
        }
        raw_win.parent = stub_parent()
        async.await(raw_win:open_file())

        api.nvim_exec_autocmds("LspAttach", { buffer = raw_buf, modeline = false })
        flush_schedules()
        assert.equals("expr", vim.wo[raw_winid].foldmethod)
      end)
    )

    it(
      "does not clobber manual foldmethod changes or diffoff when LspAttach fires",
      helpers.async_test(function()
        local winid = new_split_win()
        local bufnr = new_buf({ "a", "b" })
        local adapter = mock_adapter()
        local win, file = make_window(adapter, { rev = GitRev(RevType.LOCAL) })
        file.bufnr = bufnr
        file.loaded = true
        win.parent = stub_parent()

        async.await(win:open_file())
        assert.equals("diff", vim.wo[winid].foldmethod)

        -- Manual `:setlocal foldmethod=marker` survives an unrelated LspAttach.
        api.nvim_set_option_value("foldmethod", "marker", { scope = "local", win = winid })
        api.nvim_exec_autocmds("LspAttach", { buffer = bufnr, modeline = false })
        flush_schedules()
        assert.equals("marker", vim.wo[winid].foldmethod)

        -- After `:diffoff`, LspAttach setting `foldmethod=expr` is left alone.
        api.nvim_set_option_value("diff", false, { scope = "local", win = winid })
        api.nvim_create_autocmd("LspAttach", {
          group = test_augroup,
          callback = function(ev)
            for _, w in ipairs(vim.fn.win_findbuf(ev.buf)) do
              vim.wo[w][0].foldmethod = "expr"
            end
          end,
        })
        api.nvim_exec_autocmds("LspAttach", { buffer = bufnr, modeline = false })
        flush_schedules()
        assert.equals("expr", vim.wo[winid].foldmethod)
      end)
    )

    it(
      "removes the LspAttach autocmd once all guarded diff windows close",
      helpers.async_test(function()
        local winid = new_split_win()
        local bufnr = new_buf({ "a", "b" })
        local adapter = mock_adapter()
        local win, file = make_window(adapter, { rev = GitRev(RevType.LOCAL) })
        file.bufnr = bufnr
        file.loaded = true
        win.parent = stub_parent()

        async.await(win:open_file())
        assert.is_true(#lsp_fold_autocmds() > 0)

        win:close(true)
        assert.equals(0, #lsp_fold_autocmds())
      end)
    )

    it(
      "flushes inactive-view baseline writeback when a pre-registered LspAttach fires after tab leave",
      helpers.async_test(function()
        local lib = require("diffview.lib")
        local orig_views = lib.views

        -- Pre-register synchronous LspAttach handler so it runs before
        -- Diffview's guard on the immediate pass.
        api.nvim_create_autocmd("LspAttach", {
          group = test_augroup,
          callback = function(ev)
            for _, w in ipairs(vim.fn.win_findbuf(ev.buf)) do
              vim.wo[w][0].foldmethod = "expr"
              vim.wo[w][0].foldexpr = "v:lua.vim.lsp.foldexpr()"
            end
          end,
        })

        local home_tab = api.nvim_get_current_tabpage()
        vim.cmd("tabnew")
        local diff_tab = api.nvim_get_current_tabpage()
        local diff_winid = api.nvim_get_current_win()
        local bufnr = new_buf({ "a", "b", "c" })
        api.nvim_win_set_buf(diff_winid, bufnr)
        api.nvim_set_option_value("foldmethod", "manual", { scope = "local", win = diff_winid })
        api.nvim_set_option_value("foldexpr", "0", { scope = "local", win = diff_winid })

        local adapter = mock_adapter()
        local win, file = make_window(adapter, { rev = GitRev(RevType.LOCAL) })
        file.bufnr = bufnr
        file.loaded = true
        win.parent = stub_parent()

        local fake_view = {
          tabpage = diff_tab,
          cur_layout = { windows = { win } },
          closing = Signal(),
          emitter = { emit = function() end },
          _tracked_local_bufs = {},
        }
        lib.views = { fake_view }

        local ok, err = pcall(function()
          async.await(win:open_file())
          assert.equals("diff", vim.wo[diff_winid].foldmethod)

          -- Leave the diff tab back to the ordinary tab before LSP attaches.
          api.nvim_set_current_tabpage(home_tab)
          Window.on_view_tab_leave(fake_view)

          api.nvim_exec_autocmds("LspAttach", { buffer = bufnr, modeline = false })
          -- Immediate pass repairs the background diff window.
          assert.equals("diff", vim.wo[diff_winid].foldmethod)

          -- Scheduled pass must flush the updated baseline into b_wininfo even
          -- though the background window is already back to `foldmethod=diff`.
          flush_schedules()
          assert.equals("diff", vim.wo[diff_winid].foldmethod)
          assert.equals("expr", Window.winopt_store[bufnr].foldmethod)
          assert.equals("v:lua.vim.lsp.foldexpr()", Window.winopt_store[bufnr].foldexpr)

          local normal_win = new_split_win()
          api.nvim_win_set_buf(normal_win, bufnr)
          assert.equals("expr", vim.wo[normal_win].foldmethod)
          assert.equals("v:lua.vim.lsp.foldexpr()", vim.wo[normal_win].foldexpr)
        end)

        lib.views = orig_views
        if api.nvim_tabpage_is_valid(diff_tab) then
          api.nvim_set_current_tabpage(diff_tab)
          pcall(vim.cmd, "tabclose!")
        end
        if api.nvim_tabpage_is_valid(home_tab) then
          api.nvim_set_current_tabpage(home_tab)
        end
        Window.on_view_close(fake_view)

        if not ok then
          error(err)
        end
      end)
    )

    it(
      "does not overwrite manually selected foldmethod=expr on unrelated LspAttach or after OptionSet",
      helpers.async_test(function()
        local winid = new_split_win()
        local bufnr = new_buf({ "a", "b" })
        local unrelated_buf = new_buf({ "other" })
        local adapter = mock_adapter()
        local win, file = make_window(adapter, { rev = GitRev(RevType.LOCAL) })
        file.bufnr = bufnr
        file.loaded = true
        win.parent = stub_parent()

        async.await(win:open_file())
        assert.equals("diff", vim.wo[winid].foldmethod)

        -- Manually switch the diff pane to expression folding and trigger an
        -- unrelated LspAttach without any folding callback.
        api.nvim_set_current_win(winid)
        api.nvim_set_option_value("foldmethod", "expr", { scope = "local", win = winid })
        api.nvim_exec_autocmds("LspAttach", { buffer = unrelated_buf, modeline = false })
        flush_schedules()
        assert.equals("expr", vim.wo[winid].foldmethod)

        -- In interactive Neovim (after VimEnter), a manual `:setlocal` also
        -- fires `OptionSet`, unregistering the window on the next event-loop
        -- tick even for same-buffer LspAttach events.
        api.nvim_exec_autocmds("OptionSet", { pattern = "foldmethod", modeline = false })
        flush_schedules()
        api.nvim_exec_autocmds("LspAttach", { buffer = bufnr, modeline = false })
        flush_schedules()
        assert.equals("expr", vim.wo[winid].foldmethod)
      end)
    )

    it(
      "preserves the guard when BufReadPost triggers synchronous LspAttach and on_attach",
      helpers.async_test(function()
        local winid = new_split_win()
        local bufnr = new_buf({ "a", "b", "c" })
        api.nvim_win_set_buf(winid, bufnr)
        api.nvim_set_option_value("foldmethod", "manual", { scope = "local", win = winid })
        api.nvim_set_option_value("foldexpr", "0", { scope = "local", win = winid })

        -- Simulate a `BufReadPost` handler (emitted inside `File:attach_buffer`)
        -- that synchronously attaches an already-initialized LSP client: Neovim
        -- fires `LspAttach` first and then invokes `client.config.on_attach`.
        api.nvim_create_autocmd("BufReadPost", {
          group = test_augroup,
          buffer = bufnr,
          callback = function()
            api.nvim_exec_autocmds("LspAttach", { buffer = bufnr, modeline = false })
            -- Simulate `client.config.on_attach` running right after LspAttach.
            for _, w in ipairs(vim.fn.win_findbuf(bufnr)) do
              vim.wo[w][0].foldmethod = "expr"
              vim.wo[w][0].foldexpr = "v:lua.vim.lsp.foldexpr()"
            end
          end,
        })

        local adapter = mock_adapter()
        local win, file = make_window(adapter, { rev = GitRev(RevType.LOCAL) })
        file.bufnr = bufnr
        file.loaded = true
        win.parent = stub_parent()

        async.await(win:open_file())
        flush_schedules()

        assert.equals("diff", vim.wo[winid].foldmethod)
        assert.equals("expr", Window.winopt_store[bufnr].foldmethod)
        assert.equals("v:lua.vim.lsp.foldexpr()", Window.winopt_store[bufnr].foldexpr)
      end)
    )

    it(
      "keeps the guard alive when a pre-registered nested LspAttach fires OptionSet first",
      helpers.async_test(function()
        -- Register BEFORE Diffview opens the window, and simulate `nested = true`
        -- firing `OptionSet` synchronously before Diffview's LspAttach runs.
        api.nvim_create_autocmd("LspAttach", {
          group = test_augroup,
          nested = true,
          callback = function(ev)
            for _, w in ipairs(vim.fn.win_findbuf(ev.buf)) do
              vim.wo[w][0].foldmethod = "expr"
              vim.wo[w][0].foldexpr = "v:lua.vim.lsp.foldexpr()"
              api.nvim_win_call(w, function()
                api.nvim_exec_autocmds("OptionSet", { pattern = "foldmethod", modeline = false })
              end)
            end
          end,
        })

        local winid = new_split_win()
        local bufnr = new_buf({ "a", "b", "c" })
        api.nvim_win_set_buf(winid, bufnr)
        api.nvim_set_option_value("foldmethod", "manual", { scope = "local", win = winid })
        api.nvim_set_option_value("foldexpr", "0", { scope = "local", win = winid })

        local adapter = mock_adapter()
        local win, file = make_window(adapter, { rev = GitRev(RevType.LOCAL) })
        file.bufnr = bufnr
        file.loaded = true
        win.parent = stub_parent()

        async.await(win:open_file())
        assert.equals("diff", vim.wo[winid].foldmethod)

        api.nvim_exec_autocmds("LspAttach", { buffer = bufnr, modeline = false })
        assert.equals("diff", vim.wo[winid].foldmethod)
        flush_schedules()

        assert.equals("diff", vim.wo[winid].foldmethod)
        assert.equals("expr", Window.winopt_store[bufnr].foldmethod)
        assert.equals("v:lua.vim.lsp.foldexpr()", Window.winopt_store[bufnr].foldexpr)
        assert.is_true(#lsp_fold_autocmds() > 0)
      end)
    )

    it(
      "does not suppress manual OptionSet unregistration on unrelated windows during another buffer's LspAttach",
      helpers.async_test(function()
        local winid = new_split_win()
        local bufnr = new_buf({ "a", "b" })
        local unrelated_buf = new_buf({ "other" })
        local adapter = mock_adapter()
        local win, file = make_window(adapter, { rev = GitRev(RevType.LOCAL) })
        file.bufnr = bufnr
        file.loaded = true
        win.parent = stub_parent()

        async.await(win:open_file())
        assert.equals("diff", vim.wo[winid].foldmethod)

        -- Start an unrelated attachment (whose scheduled passes are now in
        -- flight), then manually select `foldmethod=expr` on `winid`.
        api.nvim_exec_autocmds("LspAttach", { buffer = unrelated_buf, modeline = false })
        api.nvim_win_call(winid, function()
          api.nvim_set_option_value("foldmethod", "expr", { scope = "local", win = winid })
          api.nvim_exec_autocmds("OptionSet", { pattern = "foldmethod", modeline = false })
        end)
        flush_schedules()

        -- `winid` must have been unregistered despite the unrelated attachment,
        -- so a subsequent LspAttach on `bufnr` leaves the manual override alone.
        api.nvim_exec_autocmds("LspAttach", { buffer = bufnr, modeline = false })
        flush_schedules()
        assert.equals("expr", vim.wo[winid].foldmethod)
      end)
    )
  end)

  describe("diff_buf_win_enter hook winopt capture", function()
    local api = vim.api
    local original_config
    local saved_go
    local test_winid
    local created_bufs

    local function stub_parent(windows)
      return {
        name = "diff2_horizontal",
        windows = windows,
        instanceof = function()
          return false
        end,
      }
    end

    before_each(function()
      original_config = vim.deepcopy(config.get_config())
      saved_go = {
        statuscolumn = vim.go.statuscolumn,
        statusline = vim.go.statusline,
        number = vim.go.number,
        signcolumn = vim.go.signcolumn,
        colorcolumn = vim.go.colorcolumn,
        winhighlight = vim.go.winhighlight,
        foldlevel = vim.go.foldlevel,
        foldmethod = vim.go.foldmethod,
      }
      created_bufs = {}
      vim.go.statuscolumn = "GLOBAL_SC"
      vim.go.statusline = "GLOBAL_STL"
      vim.go.number = true
      vim.go.signcolumn = "yes"
      vim.go.colorcolumn = "80"
      vim.go.winhighlight = ""
      vim.go.foldlevel = 42
      vim.go.foldmethod = "indent"

      vim.cmd("new")
      test_winid = api.nvim_get_current_win()
    end)

    after_each(function()
      config.setup(original_config)
      if test_winid and api.nvim_win_is_valid(test_winid) then
        api.nvim_win_close(test_winid, true)
      end
      test_winid = nil
      for _, b in ipairs(created_bufs) do
        Window.winopt_store[b] = nil
        Window._winopt_meta[b] = nil
        if api.nvim_buf_is_valid(b) then
          pcall(api.nvim_buf_delete, b, { force = true })
        end
      end
      for k, v in pairs(saved_go) do
        vim.go[k] = v
      end
    end)

    local function make_local_win(file_opts)
      local bufnr = api.nvim_create_buf(false, true)
      created_bufs[#created_bufs + 1] = bufnr
      local win, file = make_window(
        mock_adapter(),
        vim.tbl_extend("force", {
          rev = GitRev(RevType.LOCAL),
          symbol = "b",
        }, file_opts or {})
      )
      file.bufnr = bufnr
      file.loaded = true
      win.id = test_winid
      win.parent = stub_parent({ win })
      return win, file, bufnr
    end

    it(
      "captures arbitrary local winopts without clobbering pre-Diffview baselines",
      helpers.async_test(function()
        config.setup({
          view = { foldlevel = 0 },
          hooks = {
            diff_buf_win_enter = function(_, winid)
              vim.wo[winid][0].statuscolumn = "DIFF_SC"
              vim.opt_local.number = false
              vim.opt_local.signcolumn = "no"
              vim.opt_local.colorcolumn = "120"
              vim.opt_local.statusline = "DIFF_STL"
              -- Mutating already-managed options (including `winhighlight`,
              -- saved via short alias `winhl`) must preserve their original
              -- pre-Diffview baselines.
              vim.wo[winid][0].foldlevel = 99
              vim.opt_local.winhighlight:append("CursorLine:DiffviewCursorLine")
            end,
          },
        })

        local win, _, bufnr = make_local_win()
        async.await(win:open_file())

        local store = Window.winopt_store[bufnr]
        assert.is_not_nil(store)
        assert.equals("GLOBAL_SC", store.statuscolumn)
        assert.is_true(store.number)
        assert.equals("yes", store.signcolumn)
        assert.equals("80", store.colorcolumn)
        assert.equals("", store.statusline)
        -- Pre-Diffview baselines must remain intact (not overwritten with
        -- Diffview's applied `foldlevel = 0` or `DiffAdd:DiffviewDiffAdd,...`).
        assert.equals(42, store.foldlevel)
        assert.equals("", store.winhighlight)
        assert.is_nil(store.winhl)
        assert.is_true(Window._winopt_meta[bufnr].dirty)

        -- Global defaults were not mutated.
        assert.equals("GLOBAL_SC", vim.go.statuscolumn)
        assert.equals("GLOBAL_STL", vim.go.statusline)
        assert.is_true(vim.go.number)
      end)
    )

    it(
      "captures options set by User DiffviewDiffBufWinEnter autocmds",
      helpers.async_test(function()
        local augroup = api.nvim_create_augroup("test_diffview_hook_winopt", { clear = true })
        api.nvim_create_autocmd("User", {
          group = augroup,
          pattern = "DiffviewDiffBufWinEnter",
          callback = function()
            vim.opt_local.statuscolumn = "AUTOCMD_SC"
          end,
        })

        local ok, err = pcall(function()
          local win, _, bufnr = make_local_win()
          async.await(win:open_file())

          assert.equals("AUTOCMD_SC", vim.wo[win.id].statuscolumn)
          assert.equals("GLOBAL_SC", Window.winopt_store[bufnr].statuscolumn)
        end)

        api.nvim_del_augroup_by_id(augroup)
        assert.is_true(ok, tostring(err))
      end)
    )

    it(
      "captures hook fold overrides on solo content sides while skipping untouched fold opts",
      helpers.async_test(function()
        config.setup({
          hooks = {
            diff_buf_win_enter = function(_, winid)
              vim.wo[winid][0].foldlevel = 99
            end,
          },
        })

        local win, _, bufnr = make_local_win()
        local nulled_sibling = { file = { nulled = true } }
        win.parent = stub_parent({ nulled_sibling, win })

        async.await(win:open_file())

        local store = Window.winopt_store[bufnr]
        assert.is_not_nil(store)
        -- Hook mutated `foldlevel`, so its pre-Diffview value is captured;
        -- untouched fold options remain nil.
        assert.equals(42, store.foldlevel)
        assert.is_nil(store.foldmethod)
        assert.is_nil(store.foldexpr)
      end)
    )

    it(
      "ignores window-only policies, buffer options, and non-LOCAL buffers",
      helpers.async_test(function()
        config.setup({
          hooks = {
            diff_buf_win_enter = function(bufnr, winid)
              vim.wo[winid][0].winfixwidth = true
              vim.wo[winid][0].winfixheight = true
              vim.wo[winid][0].statuscolumn = "DIFF_SC"
              vim.bo[bufnr].tabstop = 2
            end,
          },
        })

        -- LOCAL buffer: records `statuscolumn`, ignores `winfixwidth`/`winfixheight`/`tabstop`.
        local local_win, _, local_buf = make_local_win()
        async.await(local_win:open_file())

        local local_store = Window.winopt_store[local_buf]
        assert.is_not_nil(local_store)
        assert.equals("GLOBAL_SC", local_store.statuscolumn)
        assert.is_nil(local_store.winfixwidth)
        assert.is_nil(local_store.winfixheight)
        assert.is_nil(local_store.winfixbuf)
        assert.is_nil(local_store.tabstop)

        -- COMMIT buffer: does not populate `winopt_store`.
        local commit_buf = api.nvim_create_buf(false, true)
        created_bufs[#created_bufs + 1] = commit_buf
        local commit_win, commit_file = make_window(mock_adapter(), {
          rev = GitRev(RevType.COMMIT, "abc1234"),
          symbol = "a",
        })
        commit_file.bufnr = commit_buf
        commit_file.loaded = true
        commit_win.id = test_winid
        commit_win.parent = stub_parent({ commit_win })

        async.await(commit_win:open_file())
        assert.is_nil(Window.winopt_store[commit_buf])
      end)
    )

    it(
      "records already-mutated options even when a hook throws an error",
      helpers.async_test(function()
        config.setup({
          hooks = {
            diff_buf_win_enter = function(_, winid)
              vim.wo[winid][0].statuscolumn = "BEFORE_ERR"
              error("boom from hook")
            end,
          },
        })

        local win, _, bufnr = make_local_win()
        local ok, err = async.pawait(win.open_file, win)

        assert.is_false(ok)
        assert.is_truthy(tostring(err):find("boom from hook", 1, true))
        assert.is_not_nil(Window.winopt_store[bufnr])
        assert.equals("GLOBAL_SC", Window.winopt_store[bufnr].statuscolumn)
        assert.is_true(Window._winopt_meta[bufnr].dirty)
      end)
    )

    it(
      "does not misattribute unrelated-window options when a hook `:noautocmd`-switches away",
      helpers.async_test(function()
        -- Prime a `b_wininfo` entry for the diff buffer with divergent
        -- `statuscolumn` so the pre-fix `writeback_baseline` temp window
        -- would pick that entry up on fallback and falsely record its
        -- value as a hook mutation. Also create another buffer for the
        -- hook to `:noautocmd`-swap into.
        local other_buf = api.nvim_create_buf(false, true)
        created_bufs[#created_bufs + 1] = other_buf
        local win, _, bufnr = make_local_win()

        vim.cmd("vnew")
        local other_winid = api.nvim_get_current_win()
        api.nvim_win_set_buf(other_winid, bufnr)
        vim.wo[other_winid].statuscolumn = "OTHER_SC"
        api.nvim_win_set_buf(other_winid, other_buf)
        api.nvim_set_current_win(test_winid)

        config.setup({
          hooks = {
            diff_buf_win_enter = function(_, winid)
              -- Mutate one option, then `:noautocmd`-swap away so
              -- `_emit_diff_buf_win_enter`'s fallback runs without
              -- `BufLeave` having captured the mutation.
              vim.wo[winid][0].winhighlight = "Normal:DiffviewNormal"
              vim.cmd("noautocmd buffer " .. other_buf)
            end,
          },
        })

        local ok, err = pcall(function()
          async.await(win:open_file())

          local store = Window.winopt_store[bufnr]
          assert.is_not_nil(store)
          -- The sole hook mutation is captured against its pre-hook baseline.
          assert.equals("", store.winhighlight)
          -- `statuscolumn` was never touched by the hook, so no baseline
          -- entry should be recorded for it even though another window's
          -- `b_wininfo` entry carries a divergent value.
          assert.is_nil(store.statuscolumn)
        end)

        if api.nvim_win_is_valid(other_winid) then
          api.nvim_win_close(other_winid, true)
        end
        assert.is_true(ok, tostring(err))
      end)
    )

    it(
      "preserves pre-hook baselines when a hook writes directly then via use_winopts",
      helpers.async_test(function()
        local captured_win
        config.setup({
          hooks = {
            diff_buf_win_enter = function(_, winid)
              vim.wo[winid][0].statuscolumn = "FIRST_HOOK_SC"
              captured_win:use_winopts({ stc = "SECOND_HOOK_SC" })
            end,
          },
        })

        local win, _, bufnr = make_local_win()
        captured_win = win
        async.await(win:open_file())

        assert.equals("SECOND_HOOK_SC", vim.wo[win.id].statuscolumn)
        local store = Window.winopt_store[bufnr]
        assert.is_not_nil(store)
        -- The pre-hook baseline must be captured, not the intermediate
        -- `FIRST_HOOK_SC` value latched by the earlier direct write.
        assert.equals("GLOBAL_SC", store.statuscolumn)
      end)
    )

    it(
      "captures local winopts mutated in diff_buf_read via view emitter dispatch",
      helpers.async_test(function()
        local lib = require("diffview.lib")
        local StandardView = require("diffview.scene.views.standard.standard_view").StandardView
        local saved_views = vim.list_extend({}, lib.views)

        config.setup({
          hooks = {
            diff_buf_read = function()
              vim.opt_local.statuscolumn = "BUF_READ_SC"
            end,
          },
        })

        local ok, err = pcall(function()
          local win, file, bufnr = make_local_win()
          local view = StandardView({ default_layout = {}, panel = {} })
          view.tabpage = api.nvim_get_current_tabpage()
          view.cur_layout = { windows = { win } }
          table.insert(lib.views, view)

          file:post_buf_created()
          async.await(win:open_file())

          assert.equals("BUF_READ_SC", vim.wo[win.id].statuscolumn)
          assert.equals("GLOBAL_SC", Window.winopt_store[bufnr].statuscolumn)
        end)

        lib.views = saved_views
        assert.is_true(ok, tostring(err))
      end)
    )
  end)
end)
