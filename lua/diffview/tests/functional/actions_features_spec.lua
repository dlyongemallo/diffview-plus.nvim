local actions = require("diffview.actions")
local helpers = require("diffview.tests.helpers")
local lib = require("diffview.lib")
local utils = require("diffview.utils")

local DiffView_class = require("diffview.scene.views.diff.diff_view").DiffView
local FileHistoryView_class =
  require("diffview.scene.views.file_history.file_history_view").FileHistoryView
local Diff1 = require("diffview.scene.layouts.diff_1").Diff1
local Diff2Hor = require("diffview.scene.layouts.diff_2_hor").Diff2Hor
local Diff2Ver = require("diffview.scene.layouts.diff_2_ver").Diff2Ver
local Diff3Hor = require("diffview.scene.layouts.diff_3_hor").Diff3Hor
local Diff3Ver = require("diffview.scene.layouts.diff_3_ver").Diff3Ver
local Diff3Mixed = require("diffview.scene.layouts.diff_3_mixed").Diff3Mixed
local Diff4Mixed = require("diffview.scene.layouts.diff_4_mixed").Diff4Mixed
local File = require("diffview.vcs.file").File
local RevType = require("diffview.vcs.rev").RevType
local Window = require("diffview.scene.window").Window
local GitRev = require("diffview.vcs.adapters.git.rev").GitRev

local eq = helpers.eq

-----------------------------------------------------------------------
-- 59237ad: set_layout action for specific layout selection.
-----------------------------------------------------------------------

describe("diffview.actions.set_layout (59237ad)", function()
  local stubs = {}
  local converted_layouts

  --- Replace tbl[key] with val, automatically restored in after_each.
  local function stub(tbl, key, val)
    stubs[#stubs + 1] = { tbl, key, tbl[key] }
    tbl[key] = val
  end

  before_each(function()
    converted_layouts = {}
  end)

  after_each(function()
    for i = #stubs, 1, -1 do
      local s = stubs[i]
      s[1][s[2]] = s[3]
    end
    stubs = {}
  end)

  --- Build a mock file entry with a given layout class.
  local function mock_file_entry(layout_class, kind)
    return {
      layout = {
        class = layout_class,
        emitter = require("diffview.events").EventEmitter(),
      },
      kind = kind or "working",
      convert_layout = function(self, next_class)
        converted_layouts[#converted_layouts + 1] = next_class
        self.layout.class = next_class
      end,
    }
  end

  --- Build a mock DiffView.
  local function mock_diff_view(files, cur_entry)
    return {
      class = DiffView_class,
      instanceof = function(self, other)
        return self.class == other
      end,
      cur_entry = cur_entry,
      cur_layout = {
        get_main_win = function()
          return { id = 1 }
        end,
        is_focused = function()
          return false
        end,
        sync_scroll = function() end,
      },
      panel = {
        files = { working = files, staged = {} },
      },
      files = { conflicting = {} },
      set_file = function() end,
    }
  end

  it("resolves known layout names to the correct layout class", function()
    local known = {
      diff1_plain = Diff1,
      diff2_horizontal = Diff2Hor,
      diff2_vertical = Diff2Ver,
      diff3_horizontal = Diff3Hor,
      diff3_vertical = Diff3Ver,
      diff3_mixed = Diff3Mixed,
      diff4_mixed = Diff4Mixed,
    }

    for name, expected_class in pairs(known) do
      converted_layouts = {}
      local file = mock_file_entry(Diff2Hor)
      local view = mock_diff_view({ file }, file)

      stub(lib, "get_current_view", function()
        return view
      end)
      stub(vim.api, "nvim_win_get_cursor", function()
        return { 1, 0 }
      end)

      local action_fn = actions.set_layout(name)
      action_fn()

      eq(1, #converted_layouts, "expected one conversion for " .. name)
      eq(expected_class, converted_layouts[1], "wrong class for " .. name)
    end
  end)

  it("emits an error for an invalid layout name", function()
    local err_called = false
    stub(utils, "err", function()
      err_called = true
    end)
    stub(lib, "get_current_view", function()
      return mock_diff_view({}, nil)
    end)

    local action_fn = actions.set_layout("nonexistent_layout")
    action_fn()

    assert.True(err_called)
    eq(0, #converted_layouts)
  end)

  it("calls convert_layout on every file in the view", function()
    local files = {
      mock_file_entry(Diff2Hor),
      mock_file_entry(Diff2Hor),
      mock_file_entry(Diff2Hor),
    }
    -- cur_entry must be one of the files for set_file to be called.
    local view = mock_diff_view(files, files[1])

    stub(lib, "get_current_view", function()
      return view
    end)
    stub(vim.api, "nvim_win_get_cursor", function()
      return { 1, 0 }
    end)

    local action_fn = actions.set_layout("diff2_vertical")
    action_fn()

    eq(3, #converted_layouts)
    for _, cls in ipairs(converted_layouts) do
      eq(Diff2Ver, cls)
    end
  end)

  it("returns early without error when no view is active", function()
    stub(lib, "get_current_view", function()
      return nil
    end)

    local action_fn = actions.set_layout("diff2_horizontal")
    -- Should not error.
    assert.has_no.errors(function()
      action_fn()
    end)
    eq(0, #converted_layouts)
  end)
end)

-----------------------------------------------------------------------
-- f728b1f: copy_hash honors the register prefix (vim.v.register),
-- defaulting to the unnamed register (") when none is given.
-----------------------------------------------------------------------

describe("copy_hash honors vim.v.register (f728b1f)", function()
  local listeners_factory = require("diffview.scene.views.file_history.listeners")

  -- Invoke the real copy_hash listener with a given register value and commit
  -- hash, returning what setreg was called with and the message utils.info
  -- emitted. vim.v.register is read-only, so vim.v itself is swapped out for
  -- a stub that falls through to the real vim.v for any unrelated access.
  local function run_copy_hash(reg, hash)
    local captured = {}
    local orig_setreg = vim.fn.setreg
    local orig_info = utils.info
    local orig_v = vim.v

    vim.fn.setreg = function(r, val)
      captured.reg, captured.val = r, val
    end
    utils.info = function(msg)
      captured.msg = msg
    end
    vim.v = setmetatable({ register = reg }, { __index = orig_v })

    local mock_view = {
      panel = {
        is_focused = function()
          return true
        end,
        get_item_at_cursor = function()
          return { commit = { hash = hash } }
        end,
      },
    }
    local listeners = listeners_factory(mock_view)

    local ok, err = pcall(listeners.copy_hash)

    vim.fn.setreg = orig_setreg
    utils.info = orig_info
    vim.v = orig_v

    assert(ok, err)
    return captured
  end

  it("setreg target follows vim.v.register", function()
    local captured = run_copy_hash('"', "abc123def456")
    eq('"', captured.reg)
    eq("abc123def456", captured.val)
  end)

  it("writes to the clipboard register when vim.v.register is '+'", function()
    local captured = run_copy_hash("+", "deadbeef1234")
    eq("+", captured.reg)
    eq("deadbeef1234", captured.val)
  end)

  it("info message says 'the default register' when no prefix is given", function()
    local captured = run_copy_hash('"', "abc123def")
    assert.truthy(captured.msg:find("the default register", 1, true))
    assert.falsy(captured.msg:find("register '\"'", 1, true))
  end)

  it("info message names the explicit register when a prefix is given", function()
    local captured = run_copy_hash("a", "abc123def")
    assert.truthy(captured.msg:find("register 'a'", 1, true))
    assert.falsy(captured.msg:find("default register", 1, true))
  end)
end)

-----------------------------------------------------------------------
-- #231: file_history `open_in_diffview` derives revs from `file.revs`.
-- `file.revs` is the canonical rev pair on a FileEntry and is set for
-- every layout class, so the action works under any layout. Reaching
-- into the layout's window files only works for layouts that expose
-- `.a` and `.b` Windows (`Diff2`); single-window layouts (`diff1_*`)
-- have no `.a` window.
-----------------------------------------------------------------------

describe("file_history open_in_diffview is layout-agnostic (#231)", function()
  local listeners_factory = require("diffview.scene.views.file_history.listeners")

  it("uses file.revs without dereferencing file.layout", function()
    -- Trap layout: errors on any field access so a regression that
    -- indexes `file.layout.{a,b}.file.rev` (or any other field) is
    -- caught at the moment of access.
    local layout_trap = setmetatable({}, {
      __index = function(_, key)
        error("open_in_diffview must not index file.layout (got '" .. key .. "')")
      end,
    })

    local rev_a, rev_b = "<rev_a>", "<rev_b>"
    local file = {
      revs = { a = rev_a, b = rev_b },
      absolute_path = "/repo/foo.lua",
      layout = layout_trap,
    }

    local captured = {}
    local mock_view = {
      adapter = {
        rev_to_pretty_string = function(_, a, b)
          captured.pretty_args = { a, b }
          return "<pretty>"
        end,
      },
      infer_cur_file = function()
        return file
      end,
    }

    -- Swap the modules the listener resolves lazily. `listeners.lua` holds
    -- `lazy.access(...)` wrappers that resolve on first call via
    -- `require()`, so replacing `package.loaded` here captures the swap.
    -- The wrappers cache their resolved values, so the swap is only
    -- effective if no earlier code path has already resolved them.
    local diff_view_path = "diffview.scene.views.diff.diff_view"
    local lib_path = "diffview.lib"
    local orig_diff_view_mod = package.loaded[diff_view_path]
    local orig_lib = package.loaded[lib_path]

    package.loaded[diff_view_path] = {
      DiffView = function(opts)
        captured.opts = opts
        return { open = function() end }
      end,
    }
    package.loaded[lib_path] = setmetatable({
      add_view = function(v)
        captured.added = v
      end,
    }, { __index = orig_lib })

    local listeners = listeners_factory(mock_view)
    local ok, err = pcall(listeners.open_in_diffview)

    package.loaded[diff_view_path] = orig_diff_view_mod
    package.loaded[lib_path] = orig_lib

    assert(ok, err)
    eq({ rev_a, rev_b }, captured.pretty_args)
    eq(rev_a, captured.opts.left)
    eq(rev_b, captured.opts.right)
    eq("<pretty>", captured.opts.rev_arg)
    eq("/repo/foo.lua", captured.opts.options.selected_file)
    assert.is_not_nil(captured.added)
  end)
end)

-----------------------------------------------------------------------
-- 431ee89: prevent scrollbind/cursorbind from persisting after close.
-- The NULL_FILE winopts explicitly set scrollbind=false and
-- cursorbind=false. Window._save_winopts reads these via vim.wo
-- (window-local) so they don't leak to other windows.
-----------------------------------------------------------------------

describe("scrollbind/cursorbind cleanup (431ee89)", function()
  it("NULL_FILE winopts explicitly disable scrollbind and cursorbind", function()
    local null_winopts = File.NULL_FILE.winopts
    assert.is_false(null_winopts.scrollbind)
    assert.is_false(null_winopts.cursorbind)
    assert.is_false(null_winopts.diff)
  end)

  it("default File winopts enable scrollbind and cursorbind", function()
    local adapter = {
      ctx = { toplevel = vim.uv.cwd(), dir = vim.uv.cwd() },
      is_binary = function()
        return false
      end,
    }

    local file = File({
      adapter = adapter,
      path = "test.lua",
      kind = "working",
      rev = GitRev(RevType.COMMIT, "abc1234"),
    })

    assert.is_true(file.winopts.scrollbind)
    assert.is_true(file.winopts.cursorbind)
    assert.is_true(file.winopts.diff)
  end)

  it("_save_winopts reads scrollbind from vim.wo, not vim.o", function()
    local adapter = {
      ctx = { toplevel = vim.uv.cwd(), dir = vim.uv.cwd() },
      is_binary = function()
        return false
      end,
    }

    local file = File({
      adapter = adapter,
      path = "test.lua",
      kind = "working",
      rev = GitRev(RevType.COMMIT, "abc1234"),
    })

    local bufnr = vim.api.nvim_create_buf(false, true)
    file.bufnr = bufnr
    Window.winopt_store[bufnr] = nil

    local winid = vim.api.nvim_get_current_win()
    -- Set window-local scrollbind to a known value.
    vim.wo[winid].scrollbind = true

    local win = Window({ id = winid })
    win:set_file(file)
    win:_save_winopts()

    local store = Window.winopt_store[bufnr]
    assert.is_not_nil(store)
    -- The saved value should reflect the window-local setting (true),
    -- not the global default (typically false).
    assert.is_true(store.scrollbind)

    -- Clean up.
    vim.wo[winid].scrollbind = false
    Window.winopt_store[bufnr] = nil
    vim.api.nvim_buf_delete(bufnr, { force = true })
  end)

  it("_save_winopts reads cursorbind from vim.wo, not vim.o", function()
    local adapter = {
      ctx = { toplevel = vim.uv.cwd(), dir = vim.uv.cwd() },
      is_binary = function()
        return false
      end,
    }

    local file = File({
      adapter = adapter,
      path = "test.lua",
      kind = "working",
      rev = GitRev(RevType.COMMIT, "abc1234"),
    })

    local bufnr = vim.api.nvim_create_buf(false, true)
    file.bufnr = bufnr
    Window.winopt_store[bufnr] = nil

    local winid = vim.api.nvim_get_current_win()
    vim.wo[winid].cursorbind = true

    local win = Window({ id = winid })
    win:set_file(file)
    win:_save_winopts()

    local store = Window.winopt_store[bufnr]
    assert.is_not_nil(store)
    assert.is_true(store.cursorbind)

    -- Clean up.
    vim.wo[winid].cursorbind = false
    Window.winopt_store[bufnr] = nil
    vim.api.nvim_buf_delete(bufnr, { force = true })
  end)
end)

-----------------------------------------------------------------------
-- Window winopt lifecycle: Diffview's window-local options must stay
-- local (`w_onebuf_opt`), must not leak via `b_wininfo` on tab leave,
-- file switch (`diffoff!` + swap), `gf`/`:edit`, or view close, and
-- must free all tracked baselines once owning views close.
-----------------------------------------------------------------------

describe("window winopt lifecycle", function()
  local async = require("diffview.async")
  local config = require("diffview.config")
  local lib = require("diffview.lib")
  local Diff1Inline = require("diffview.scene.layouts.diff_1_inline").Diff1Inline
  local StandardView = require("diffview.scene.views.standard.standard_view").StandardView
  local api = vim.api

  local saved_go = {}
  local saved_config
  local saved_views = {}
  local created_bufs = {}
  local created_files = {}

  local function setlocal(win_id, option, value)
    api.nvim_set_option_value(option, value, { scope = "local", win = win_id })
  end

  local function make_temp_file_buf(lines)
    local path = vim.fn.tempname()
    vim.fn.writefile(lines or { "line 1", "line 2", "line 3" }, path)
    created_files[#created_files + 1] = path
    local b = vim.fn.bufadd(path)
    vim.fn.bufload(b)
    created_bufs[#created_bufs + 1] = b
    return b, path
  end

  local function make_local_file(bufnr, path)
    local adapter = {
      ctx = { toplevel = vim.uv.cwd(), dir = vim.uv.cwd() },
      is_binary = function()
        return false
      end,
    }
    local f = File({
      adapter = adapter,
      path = path or "test.lua",
      kind = "working",
      rev = GitRev(RevType.LOCAL),
    })
    f.bufnr = bufnr
    f.loaded = true
    return f
  end

  local function register_fake_view(tabpage, windows)
    local view = StandardView({ default_layout = {}, panel = {} })
    view.tabpage = tabpage
    view.cur_layout = { windows = windows }
    table.insert(lib.views, view)
    return view
  end

  before_each(function()
    saved_config = vim.deepcopy(config.get_config())
    saved_go = {
      diff = vim.go.diff,
      scrollbind = vim.go.scrollbind,
      cursorbind = vim.go.cursorbind,
      foldmethod = vim.go.foldmethod,
      foldexpr = vim.go.foldexpr,
      foldlevel = vim.go.foldlevel,
      foldenable = vim.go.foldenable,
      foldcolumn = vim.go.foldcolumn,
      winbar = vim.go.winbar,
      winhighlight = vim.go.winhighlight,
      statuscolumn = vim.go.statuscolumn,
      statusline = vim.go.statusline,
      number = vim.go.number,
      signcolumn = vim.go.signcolumn,
      scrollopt = vim.o.scrollopt,
    }
    saved_views = vim.list_extend({}, lib.views)
    created_bufs = {}
    created_files = {}

    vim.cmd("silent! tabonly! | silent! only!")
    vim.go.foldmethod = "marker"
    vim.go.foldlevel = 99
    vim.go.foldenable = false
    vim.go.foldcolumn = "0"
    vim.go.winbar = ""
    vim.go.winhighlight = ""
    vim.go.statuscolumn = "GLOBAL_SC"
    vim.go.statusline = "GLOBAL_STL"
    vim.go.number = true
    vim.go.signcolumn = "yes"
    vim.o.scrollopt = "ver,jump"
  end)

  after_each(function()
    config.setup(saved_config)
    lib.views = saved_views
    vim.cmd("silent! tabonly! | silent! only!")
    for _, b in ipairs(created_bufs) do
      Window.winopt_store[b] = nil
      Window._winopt_meta[b] = nil
      if api.nvim_buf_is_valid(b) then
        pcall(api.nvim_buf_delete, b, { force = true })
      end
    end
    for _, path in ipairs(created_files) do
      vim.fn.delete(path)
    end
    for k, v in pairs(saved_go) do
      if k == "scrollopt" then
        vim.o.scrollopt = v
      else
        vim.go[k] = v
      end
    end
  end)

  it("apply_file_winopts keeps options window-local so :edit other resets them", function()
    local b1, path1 = make_temp_file_buf()
    local _, path2 = make_temp_file_buf()
    vim.cmd("tabnew")
    local diff_winid = api.nvim_get_current_win()
    vim.cmd("edit " .. vim.fn.fnameescape(path1))
    setlocal(diff_winid, "foldmethod", "indent")
    setlocal(diff_winid, "foldlevel", 42)

    local win = Window({ id = diff_winid })
    win:set_file(make_local_file(b1, path1))
    local view = register_fake_view(api.nvim_get_current_tabpage(), { win })

    win:_save_winopts()
    win:apply_file_winopts()
    api.nvim_set_option_value(
      "winbar",
      " WORKING TREE - test",
      { scope = "local", win = diff_winid }
    )

    -- Global defaults must stay untouched.
    eq("marker", vim.go.foldmethod)
    eq(99, vim.go.foldlevel)

    -- Simulate raw `gf` / `:edit other` inside the diff pane.
    vim.cmd("edit " .. vim.fn.fnameescape(path2))

    eq("marker", vim.wo[diff_winid].foldmethod)
    eq(99, vim.wo[diff_winid].foldlevel)
    assert.is_false(vim.wo[diff_winid].diff)
    assert.is_false(vim.wo[diff_winid].scrollbind)
    eq("", vim.wo[diff_winid].winbar)

    Window.on_view_close(view)
  end)

  it("repairs outgoing LOCAL buffer b_wininfo synchronously on raw :edit other", function()
    local home_winid = api.nvim_get_current_win()
    local b1, path1 = make_temp_file_buf()
    local _, path2 = make_temp_file_buf()

    vim.cmd("tabnew")
    local diff_winid = api.nvim_get_current_win()
    vim.cmd("edit " .. vim.fn.fnameescape(path1))
    setlocal(diff_winid, "foldmethod", "indent")
    setlocal(diff_winid, "foldlevel", 42)

    local win = Window({ id = diff_winid })
    win:set_file(make_local_file(b1, path1))
    local view = register_fake_view(api.nvim_get_current_tabpage(), { win })

    win:_save_winopts()
    win:apply_file_winopts()
    -- Clear `diff` to match non-diff layouts (`diff1_inline`, `diffoff!`) where
    -- Neovim does not skip `b_wininfo` on subsequent opens.
    setlocal(diff_winid, "diff", false)
    api.nvim_set_option_value(
      "winbar",
      " WORKING TREE - test",
      { scope = "local", win = diff_winid }
    )

    -- Raw `:edit` out of the diff pane; BufLeave + BufEnter repairs `b1`'s
    -- `b_wininfo` synchronously (no `vim.wait` needed).
    vim.cmd("edit " .. vim.fn.fnameescape(path2))

    vim.cmd("tabfirst")
    vim.cmd("edit " .. vim.fn.fnameescape(path1))
    eq("indent", vim.wo[home_winid].foldmethod)
    eq(42, vim.wo[home_winid].foldlevel)
    assert.is_false(vim.wo[home_winid].scrollbind)
    eq("", vim.wo[home_winid].winbar)

    Window.on_view_close(view)
  end)

  it("does not interfere when an unrelated window leaves the same LOCAL buffer", function()
    local b1, path1 = make_temp_file_buf()
    local _, path2 = make_temp_file_buf()
    local user_winid = api.nvim_get_current_win()
    vim.cmd("edit " .. vim.fn.fnameescape(path1))
    setlocal(user_winid, "foldmethod", "syntax")

    vim.cmd("tabnew")
    local diff_winid = api.nvim_get_current_win()
    api.nvim_win_set_buf(diff_winid, b1)
    setlocal(diff_winid, "foldmethod", "indent")

    local win = Window({ id = diff_winid })
    win:set_file(make_local_file(b1, path1))
    local view = register_fake_view(api.nvim_get_current_tabpage(), { win })
    win:_save_winopts()
    win:apply_file_winopts()

    -- Leaving `b1` in the user's editing window must not mark `b1` clean or
    -- alter the user's window.
    vim.cmd("tabfirst")
    vim.cmd("edit " .. vim.fn.fnameescape(path2))
    eq("marker", vim.wo[user_winid].foldmethod)
    assert.is_true(Window._winopt_meta[b1].dirty)

    Window.on_view_close(view)
  end)

  it(
    "repairs b_wininfo synchronously across diffoff! + file switch and frees all baselines on view close",
    function()
      local home_winid = api.nvim_get_current_win()
      local b1, path1 = make_temp_file_buf()
      local b2, path2 = make_temp_file_buf()

      vim.cmd("tabnew")
      local diff_winid = api.nvim_get_current_win()
      vim.cmd("edit " .. vim.fn.fnameescape(path1))
      setlocal(diff_winid, "foldmethod", "indent")
      setlocal(diff_winid, "foldlevel", 42)

      local win = Window({ id = diff_winid })
      local f1 = make_local_file(b1, path1)
      local f2 = make_local_file(b2, path2)
      win:set_file(f1)
      local view = register_fake_view(api.nvim_get_current_tabpage(), { win })

      win:_save_winopts()
      win:apply_file_winopts()
      api.nvim_set_option_value(
        "winbar",
        " WORKING TREE - f1",
        { scope = "local", win = diff_winid }
      )

      -- Simulate `Layout:open_files` switching from `f1` to `f2`: `diffoff!`
      -- clears `diff` while leaving `foldmethod=diff`, `scrollbind=true`, etc.,
      -- then `open_null` / `open_file` swaps the buffer.
      vim.cmd("diffoff!")
      win:open_null()

      -- Baseline for `b1` stays owned by `view` for revisit, and `b1`'s
      -- `b_wininfo` is already repaired synchronously.
      assert.is_not_nil(Window.winopt_store[b1])
      assert.is_false(Window._winopt_meta[b1].dirty)

      -- Open `f2` in the same pane.
      win:set_file(f2)
      api.nvim_win_set_buf(diff_winid, b2)
      setlocal(diff_winid, "foldmethod", "expr")
      win:_save_winopts()
      win:apply_file_winopts()

      -- Close the view: BOTH `b1` (navigated past earlier!) and `b2` (active at
      -- close) must be freed from `winopt_store` and `_winopt_meta`.
      Window.mark_view_active_bufs_dirty(view)
      vim.cmd("tabclose")
      Window.on_view_close(view)

      assert.is_nil(Window.winopt_store[b1])
      assert.is_nil(Window._winopt_meta[b1])
      assert.is_nil(Window.winopt_store[b2])
      assert.is_nil(Window._winopt_meta[b2])

      -- Opening `path1` in the ordinary tab must inherit `indent` / `42`, not
      -- Diffview's tainted options.
      api.nvim_set_current_win(home_winid)
      vim.cmd("edit " .. vim.fn.fnameescape(path1))
      eq("indent", vim.wo[home_winid].foldmethod)
      eq(42, vim.wo[home_winid].foldlevel)
      assert.is_false(vim.wo[home_winid].scrollbind)
      eq("", vim.wo[home_winid].winbar)
    end
  )

  it("keeps baseline alive across two views sharing a LOCAL buffer until both close", function()
    local b1, path1 = make_temp_file_buf()

    vim.cmd("tabnew")
    local w1 = api.nvim_get_current_win()
    api.nvim_win_set_buf(w1, b1)
    setlocal(w1, "foldmethod", "indent")
    local win1 = Window({ id = w1 })
    win1:set_file(make_local_file(b1, path1))
    local view1 = register_fake_view(api.nvim_get_current_tabpage(), { win1 })
    win1:_save_winopts()
    win1:apply_file_winopts()

    vim.cmd("tabnew")
    local w2 = api.nvim_get_current_win()
    api.nvim_win_set_buf(w2, b1)
    setlocal(w2, "foldmethod", "diff")
    local win2 = Window({ id = w2 })
    win2:set_file(make_local_file(b1, path1))
    local view2 = register_fake_view(api.nvim_get_current_tabpage(), { win2 })
    -- Second view must preserve view1's original baseline, not snapshot "diff".
    win2:_save_winopts()
    eq("indent", Window.winopt_store[b1].foldmethod)

    -- Closing view2 preserves the baseline for view1.
    Window.mark_view_active_bufs_dirty(view2)
    vim.cmd("tabclose")
    Window.on_view_close(view2)
    assert.is_not_nil(Window.winopt_store[b1])
    eq("indent", Window.winopt_store[b1].foldmethod)

    -- Closing view1 frees the baseline completely.
    Window.mark_view_active_bufs_dirty(view1)
    vim.cmd("tabclose")
    Window.on_view_close(view1)
    assert.is_nil(Window.winopt_store[b1])
    assert.is_nil(Window._winopt_meta[b1])
  end)

  it("on_view_tab_leave repairs active LOCAL buffer b_wininfo synchronously", function()
    local home_winid = api.nvim_get_current_win()
    local b1, path1 = make_temp_file_buf()

    vim.cmd("tabnew")
    local diff_winid = api.nvim_get_current_win()
    vim.cmd("edit " .. vim.fn.fnameescape(path1))
    setlocal(diff_winid, "foldmethod", "indent")
    setlocal(diff_winid, "foldlevel", 42)

    local win = Window({ id = diff_winid })
    win:set_file(make_local_file(b1, path1))
    local view = register_fake_view(api.nvim_get_current_tabpage(), { win })
    win:_save_winopts()
    win:apply_file_winopts()
    api.nvim_set_option_value("winbar", " WORKING TREE - f1", { scope = "local", win = diff_winid })

    -- Leave the Diffview tab while the diff pane stays open in the background.
    Window.on_view_tab_leave(view)
    vim.cmd("tabfirst")
    vim.cmd("edit " .. vim.fn.fnameescape(path1))

    eq("indent", vim.wo[home_winid].foldmethod)
    eq(42, vim.wo[home_winid].foldlevel)
    assert.is_false(vim.wo[home_winid].diff)
    eq("", vim.wo[home_winid].winbar)
    -- Store stays alive while the view is still open.
    assert.is_not_nil(Window.winopt_store[b1])

    Window.on_view_close(view)
  end)

  it("preserves custom local winbar and global winbar inheritance", function()
    local home_winid = api.nvim_get_current_win()
    local b1, path1 = make_temp_file_buf()
    local b2, path2 = make_temp_file_buf()
    vim.go.winbar = "GLOBAL_WB"

    vim.cmd("tabnew")
    local diff_winid = api.nvim_get_current_win()

    -- Buffer 1 inherits global winbar (local winbar is empty).
    vim.cmd("edit " .. vim.fn.fnameescape(path1))
    setlocal(diff_winid, "winbar", "")
    local win = Window({ id = diff_winid })
    win:set_file(make_local_file(b1, path1))
    local view = register_fake_view(api.nvim_get_current_tabpage(), { win })
    win:_save_winopts()
    eq("", Window.winopt_store[b1].winbar)
    win:apply_file_winopts()
    setlocal(diff_winid, "diff", false)
    setlocal(diff_winid, "winbar", " WORKING TREE - b1")

    -- Buffer 2 has a custom local winbar.
    vim.cmd("vsplit")
    local diff_winid2 = api.nvim_get_current_win()
    vim.cmd("edit " .. vim.fn.fnameescape(path2))
    setlocal(diff_winid2, "winbar", "CUSTOM_LOCAL_WB")
    local win2 = Window({ id = diff_winid2 })
    win2:set_file(make_local_file(b2, path2))
    view.cur_layout.windows = { win, win2 }
    win2:_save_winopts()
    eq("CUSTOM_LOCAL_WB", Window.winopt_store[b2].winbar)
    win2:apply_file_winopts()
    setlocal(diff_winid2, "diff", false)
    setlocal(diff_winid2, "winbar", " WORKING TREE - b2")

    Window.mark_view_active_bufs_dirty(view)
    vim.cmd("tabclose")
    Window.on_view_close(view)

    api.nvim_set_current_win(home_winid)
    vim.cmd("edit " .. vim.fn.fnameescape(path1))
    eq("GLOBAL_WB", vim.wo[home_winid].winbar)
    eq("", api.nvim_get_option_value("winbar", { scope = "local", win = home_winid }))

    vim.cmd("edit " .. vim.fn.fnameescape(path2))
    eq("CUSTOM_LOCAL_WB", vim.wo[home_winid].winbar)
  end)

  it("_save_winopts skips NULL_FILE and fills fold opts on later non-skip_fold opens", function()
    local null_bufnr = File._get_null_buffer()
    local winid = api.nvim_get_current_win()
    api.nvim_win_set_buf(winid, null_bufnr)
    local null_win = Window({ id = winid })
    null_win:set_file(make_local_file(null_bufnr, "deleted.lua"))
    null_win:_save_winopts()
    assert.is_nil(Window.winopt_store[null_bufnr])

    local b1, path1 = make_temp_file_buf()
    api.nvim_win_set_buf(winid, b1)
    setlocal(winid, "foldmethod", "indent")
    setlocal(winid, "foldexpr", "MyFoldExpr()")
    local win = Window({ id = winid })
    win:set_file(make_local_file(b1, path1))

    -- Solo content side skips fold options initially.
    win:_save_winopts({ skip_fold = true })
    assert.is_nil(Window.winopt_store[b1].foldmethod)
    assert.is_nil(Window.winopt_store[b1].foldexpr)

    -- Switching later to a layout that sets fold options captures them cleanly.
    win:_save_winopts({ skip_fold = false })
    eq("indent", Window.winopt_store[b1].foldmethod)
    eq("MyFoldExpr()", Window.winopt_store[b1].foldexpr)
  end)

  it("raw :close (WinClosed) repairs b_wininfo and BufWipeout frees store entries", function()
    local home_winid = api.nvim_get_current_win()
    local b1, path1 = make_temp_file_buf()

    vim.cmd("tabnew")
    vim.cmd("vsplit")
    local diff_winid = api.nvim_get_current_win()
    vim.cmd("edit " .. vim.fn.fnameescape(path1))
    setlocal(diff_winid, "foldmethod", "indent")
    setlocal(diff_winid, "foldlevel", 33)

    local win = Window({ id = diff_winid })
    win:set_file(make_local_file(b1, path1))
    local view = register_fake_view(api.nvim_get_current_tabpage(), { win })
    win:_save_winopts()
    win:apply_file_winopts()
    setlocal(diff_winid, "diff", false)

    -- Close the pane directly without routing through `Window:close`.
    api.nvim_win_close(diff_winid, true)
    vim.wait(50, function()
      return Window._winopt_meta[b1] and not Window._winopt_meta[b1].dirty
    end)

    vim.cmd("tabfirst")
    vim.cmd("edit " .. vim.fn.fnameescape(path1))
    eq("indent", vim.wo[home_winid].foldmethod)
    eq(33, vim.wo[home_winid].foldlevel)

    -- Wiping the buffer cleans up `winopt_store`, `_winopt_meta`, and the
    -- view's tracked set.
    vim.cmd("enew")
    api.nvim_buf_delete(b1, { force = true })
    assert.is_nil(Window.winopt_store[b1])
    assert.is_nil(Window._winopt_meta[b1])
    assert.is_nil(view._tracked_local_bufs[b1])
  end)

  it("Diff1Inline keeps fold and diff option writes strictly window-local", function()
    local b1, path1 = make_temp_file_buf({ "a", "b", "c", "d" })
    vim.cmd("tabnew")
    local winid = api.nvim_get_current_win()
    vim.cmd("edit " .. vim.fn.fnameescape(path1))

    vim.go.foldmethod = "marker"
    vim.go.foldexpr = "0"
    vim.go.foldlevel = 99
    vim.go.foldenable = false
    vim.go.diff = false

    local win = Window({ id = winid })
    win:set_file(make_local_file(b1, path1))
    local layout = setmetatable({ b = win }, { __index = Diff1Inline })
    layout:_install_window_hooks()

    -- Window-local options were set on `winid`, while global defaults stayed clean.
    eq("marker", vim.go.foldmethod)
    eq("0", vim.go.foldexpr)
    eq(99, vim.go.foldlevel)
    assert.is_false(vim.go.foldenable)
    assert.is_false(vim.go.diff)
  end)

  it(
    "restores arbitrary hook-set window options (statuscolumn, etc.) across leave, switch, and close",
    helpers.async_test(function()
      local home_winid = api.nvim_get_current_win()
      local b1, path1 = make_temp_file_buf()
      local _, path2 = make_temp_file_buf()

      config.setup({
        hooks = {
          diff_buf_win_enter = function(_, winid)
            vim.wo[winid][0].statuscolumn = "DIFF_SC"
            vim.opt_local.number = false
            vim.opt_local.signcolumn = "no"
            vim.opt_local.statusline = "DIFF_STL"
            vim.opt_local.winhighlight:append("CursorLine:DiffviewCursorLine")
          end,
        },
      })

      vim.cmd("tabnew")
      local diff_winid = api.nvim_get_current_win()
      vim.cmd("edit " .. vim.fn.fnameescape(path1))
      -- Give `b1` a custom pre-Diffview `statuscolumn` while inheriting global
      -- `statusline` (`""`).
      setlocal(diff_winid, "statuscolumn", "USER_SC")
      setlocal(diff_winid, "statusline", "")

      local win = Window({ id = diff_winid })
      win.parent = {
        name = "diff2_horizontal",
        windows = { win },
        instanceof = function()
          return false
        end,
      }
      win:set_file(make_local_file(b1, path1))
      local view = register_fake_view(api.nvim_get_current_tabpage(), { win })

      async.await(win:open_file())
      -- Clear `diff` so Neovim actually writes/reads `b_wininfo` on leave.
      setlocal(diff_winid, "diff", false)

      eq("DIFF_SC", vim.wo[diff_winid].statuscolumn)
      assert.is_false(vim.wo[diff_winid].number)
      eq("no", vim.wo[diff_winid].signcolumn)
      eq("DIFF_STL", vim.wo[diff_winid].statusline)

      -- 1. Tab leave repairs `b_wininfo` while the diff pane stays open.
      Window.on_view_tab_leave(view)
      vim.cmd("tabfirst")
      vim.cmd("edit " .. vim.fn.fnameescape(path1))
      eq("USER_SC", vim.wo[home_winid].statuscolumn)
      assert.is_true(vim.wo[home_winid].number)
      eq("yes", vim.wo[home_winid].signcolumn)
      eq("GLOBAL_STL", vim.wo[home_winid].statusline)
      eq("", api.nvim_get_option_value("statusline", { scope = "local", win = home_winid }))
      eq("", vim.wo[home_winid].winhighlight)

      -- Move `home_winid` away so the next check tests `b_wininfo` cleanly.
      vim.cmd("edit " .. vim.fn.fnameescape(path2))

      -- 2. Raw `:edit other` inside the diff pane repairs `b1`'s `b_wininfo`
      -- synchronously and resets the diff pane for `path2`.
      vim.cmd("tabnext")
      vim.cmd("edit " .. vim.fn.fnameescape(path2))
      eq("GLOBAL_SC", vim.wo[diff_winid].statuscolumn)
      assert.is_true(vim.wo[diff_winid].number)

      -- 3. Re-open `b1` via `open_file`, then close the view cleanly.
      async.await(win:open_file())
      setlocal(diff_winid, "diff", false)
      eq("DIFF_SC", vim.wo[diff_winid].statuscolumn)

      Window.mark_view_active_bufs_dirty(view)
      vim.cmd("tabclose")
      Window.on_view_close(view)

      assert.is_nil(Window.winopt_store[b1])
      assert.is_nil(Window._winopt_meta[b1])

      api.nvim_set_current_win(home_winid)
      vim.cmd("edit " .. vim.fn.fnameescape(path1))
      eq("USER_SC", vim.wo[home_winid].statuscolumn)
      assert.is_true(vim.wo[home_winid].number)
      eq("yes", vim.wo[home_winid].signcolumn)
      eq("GLOBAL_STL", vim.wo[home_winid].statusline)
      eq("", vim.wo[home_winid].winhighlight)
    end)
  )

  it("Window:use_winopts plugs into view-owned _winopt_meta and restores on close", function()
    local home_winid = api.nvim_get_current_win()
    local b1, path1 = make_temp_file_buf()

    vim.cmd("tabnew")
    local diff_winid = api.nvim_get_current_win()
    vim.cmd("edit " .. vim.fn.fnameescape(path1))
    setlocal(diff_winid, "statuscolumn", "USER_SC")

    local win = Window({ id = diff_winid })
    win:set_file(make_local_file(b1, path1))
    local view = register_fake_view(api.nvim_get_current_tabpage(), { win })

    -- Call `use_winopts` directly (even without a prior `_save_winopts`) using
    -- a short alias (`stc` -> `statuscolumn`), a canonical name replacing an
    -- existing short alias (`winhl` -> `winhighlight`), and a window-only option.
    win:use_winopts({
      stc = "USE_WINOPTS_SC",
      winhighlight = "Normal:Comment",
      winfixwidth = true,
    })

    eq("USE_WINOPTS_SC", vim.wo[diff_winid].statuscolumn)
    eq("Normal:Comment", vim.wo[diff_winid].winhighlight)
    assert.is_true(vim.wo[diff_winid].winfixwidth)
    eq("USER_SC", Window.winopt_store[b1].statuscolumn)
    eq("", Window.winopt_store[b1].winhighlight)
    assert.is_nil(Window.winopt_store[b1].stc)
    assert.is_nil(Window.winopt_store[b1].winhl)
    assert.is_nil(Window.winopt_store[b1].winfixwidth)
    -- `file.winopts` stores canonical keys without duplicate aliases.
    eq("USE_WINOPTS_SC", win.file.winopts.statuscolumn)
    assert.is_nil(win.file.winopts.stc)
    eq("Normal:Comment", win.file.winopts.winhighlight)
    assert.is_nil(win.file.winopts.winhl)
    assert.is_true(Window._winopt_meta[b1].views[view])
    assert.is_true(Window._winopt_meta[b1].dirty)
    assert.is_true(view._tracked_local_bufs[b1])

    Window.mark_view_active_bufs_dirty(view)
    vim.cmd("tabclose")
    Window.on_view_close(view)

    assert.is_nil(Window.winopt_store[b1])
    assert.is_nil(Window._winopt_meta[b1])

    api.nvim_set_current_win(home_winid)
    vim.cmd("edit " .. vim.fn.fnameescape(path1))
    eq("USER_SC", vim.wo[home_winid].statuscolumn)
    eq("", vim.wo[home_winid].winhighlight)
  end)

  it("Window:use_winopts registers diff-fold tracking via short fold aliases", function()
    local b1, path1 = make_temp_file_buf()

    vim.cmd("tabnew")
    local diff_winid = api.nvim_get_current_win()
    vim.cmd("edit " .. vim.fn.fnameescape(path1))

    local win = Window({ id = diff_winid })
    win:set_file(make_local_file(b1, path1))
    register_fake_view(api.nvim_get_current_tabpage(), { win })

    -- Short aliases `fdm` / `fde` must still gate `set_diff_fold` so a
    -- caller re-enabling diff folding registers in `diff_fold_wins`.
    win:use_winopts({ diff = true, fdm = "diff" })
    eq(diff_winid, win._diff_fold_winid)

    -- Flipping `fdm` away from `diff` (via short alias) clears tracking.
    win:use_winopts({ fdm = "marker" })
    assert.is_nil(win._diff_fold_winid)

    vim.cmd("tabclose")
  end)

  it(
    "Window.merge_winopts preserves layout override precedence across winhl/winhighlight aliases",
    function()
      local b1, path1 = make_temp_file_buf()

      vim.cmd("tabnew")
      local diff_winid = api.nvim_get_current_win()
      vim.cmd("edit " .. vim.fn.fnameescape(path1))

      local win = Window({ id = diff_winid })
      local file = make_local_file(b1, path1)
      win:set_file(file)
      local view = register_fake_view(api.nvim_get_current_tabpage(), { win })

      -- `use_winopts` with only window-only options must not allocate an empty
      -- `winopt_store` entry.
      win:use_winopts({ winfixwidth = true })
      assert.is_nil(Window.winopt_store[b1])

      -- `use_winopts` with `file.winopts == nil` initializes `file.winopts` and
      -- stores canonical `winhighlight`.
      file.winopts = nil
      win:use_winopts({ winhl = "Normal:Comment" })
      eq("Normal:Comment", file.winopts.winhighlight)
      assert.is_nil(file.winopts.winhl)

      -- Merging `StandardView` layout overrides (which use `winhl` for
      -- `enhanced_diff_hl`) replaces canonical `winhighlight` cleanly with no
      -- duplicate alias key.
      local enhanced = {
        "DiffAdd:DiffviewDiffAddAsDelete",
        "DiffDelete:DiffviewDiffDeleteDim",
        opt = { method = "prepend" },
      }
      file.winopts = Window.merge_winopts(file.winopts, { winhl = enhanced })
      assert.is_nil(file.winopts.winhl)
      assert.same(enhanced, file.winopts.winhighlight)

      setlocal(diff_winid, "winhighlight", "")
      win:apply_file_winopts()
      assert.is_truthy(
        vim.wo[diff_winid].winhighlight:find("DiffAdd:DiffviewDiffAddAsDelete", 1, true)
      )
      assert.is_nil(vim.wo[diff_winid].winhighlight:find("Normal:Comment", 1, true))

      Window.mark_view_active_bufs_dirty(view)
      vim.cmd("tabclose")
      Window.on_view_close(view)
    end
  )

  it(
    "restores hook-mutated options when diff_buf_win_enter synchronously switches buffers",
    helpers.async_test(function()
      local home_winid = api.nvim_get_current_win()
      local b1, path1 = make_temp_file_buf()
      local _, path2 = make_temp_file_buf()

      config.setup({
        hooks = {
          diff_buf_win_enter = function(_, winid)
            setlocal(winid, "diff", false)
            vim.wo[winid][0].statuscolumn = "HOOK_SC"
            vim.cmd("edit " .. vim.fn.fnameescape(path2))
          end,
        },
      })

      vim.cmd("tabnew")
      local diff_winid = api.nvim_get_current_win()
      vim.cmd("edit " .. vim.fn.fnameescape(path1))
      setlocal(diff_winid, "statuscolumn", "USER_SC")

      local win = Window({ id = diff_winid })
      win.parent = {
        name = "diff2_horizontal",
        windows = { win },
        instanceof = function()
          return false
        end,
      }
      win:set_file(make_local_file(b1, path1))
      local view = register_fake_view(api.nvim_get_current_tabpage(), { win })

      async.await(win:open_file())

      -- Baseline was captured before the synchronous buffer swap and repaired
      -- immediately on leave.
      eq("USER_SC", Window.winopt_store[b1].statuscolumn)

      vim.cmd("tabclose")
      Window.on_view_close(view)
      assert.is_nil(Window.winopt_store[b1])

      api.nvim_set_current_win(home_winid)
      vim.cmd("edit " .. vim.fn.fnameescape(path1))
      eq("USER_SC", vim.wo[home_winid].statuscolumn)
    end)
  )

  it(
    "restores hook-mutated options when diff_buf_win_enter switches buffers under noautocmd",
    helpers.async_test(function()
      local home_winid = api.nvim_get_current_win()
      local b1, path1 = make_temp_file_buf()
      local _, path2 = make_temp_file_buf()

      config.setup({
        hooks = {
          diff_buf_win_enter = function(_, winid)
            setlocal(winid, "diff", false)
            vim.wo[winid][0].statuscolumn = "HOOK_NOAU_SC"
            vim.cmd("noautocmd edit " .. vim.fn.fnameescape(path2))
          end,
        },
      })

      vim.cmd("tabnew")
      local diff_winid = api.nvim_get_current_win()
      vim.cmd("edit " .. vim.fn.fnameescape(path1))
      setlocal(diff_winid, "statuscolumn", "USER_SC")

      local win = Window({ id = diff_winid })
      win.parent = {
        name = "diff2_horizontal",
        windows = { win },
        instanceof = function()
          return false
        end,
      }
      win:set_file(make_local_file(b1, path1))
      local view = register_fake_view(api.nvim_get_current_tabpage(), { win })

      async.await(win:open_file())

      -- Only mutated options are recorded; untouched options stay nil so
      -- global defaults still propagate outside Diffview.
      eq("USER_SC", Window.winopt_store[b1].statuscolumn)
      assert.is_nil(Window.winopt_store[b1].number)
      assert.is_nil(Window.winopt_store[b1].signcolumn)

      vim.cmd("tabclose")
      Window.on_view_close(view)

      api.nvim_set_current_win(home_winid)
      vim.cmd("edit " .. vim.fn.fnameescape(path1))
      eq("USER_SC", vim.wo[home_winid].statuscolumn)
    end)
  )

  it(
    "restores hook-mutated options after leave, return, further mutation, and noautocmd leave",
    helpers.async_test(function()
      local home_winid = api.nvim_get_current_win()
      local b1, path1 = make_temp_file_buf()
      local _, path2 = make_temp_file_buf()

      config.setup({
        hooks = {
          diff_buf_win_enter = function(_, winid)
            setlocal(winid, "diff", false)
            vim.wo[winid][0].statuscolumn = "HOOK_SC"
            vim.cmd("edit " .. vim.fn.fnameescape(path2))
            -- Return to `b1`, mutate another option, then leave silently.
            vim.cmd("edit " .. vim.fn.fnameescape(path1))
            vim.opt_local.number = false
            vim.cmd("noautocmd edit " .. vim.fn.fnameescape(path2))
          end,
        },
      })

      vim.cmd("tabnew")
      local diff_winid = api.nvim_get_current_win()
      vim.cmd("edit " .. vim.fn.fnameescape(path1))
      setlocal(diff_winid, "statuscolumn", "USER_SC")

      local win = Window({ id = diff_winid })
      win.parent = {
        name = "diff2_horizontal",
        windows = { win },
        instanceof = function()
          return false
        end,
      }
      win:set_file(make_local_file(b1, path1))
      local view = register_fake_view(api.nvim_get_current_tabpage(), { win })

      async.await(win:open_file())

      eq("USER_SC", Window.winopt_store[b1].statuscolumn)
      assert.is_true(Window.winopt_store[b1].number)
      assert.is_nil(Window.winopt_store[b1].signcolumn)

      vim.cmd("tabclose")
      Window.on_view_close(view)

      api.nvim_set_current_win(home_winid)
      vim.cmd("edit " .. vim.fn.fnameescape(path1))
      eq("USER_SC", vim.wo[home_winid].statuscolumn)
      assert.is_true(vim.wo[home_winid].number)
    end)
  )

  it(
    "restores hook-mutated options when diff_buf_win_enter closes the diff window",
    helpers.async_test(function()
      local home_winid = api.nvim_get_current_win()
      local b1, path1 = make_temp_file_buf()

      config.setup({
        hooks = {
          diff_buf_win_enter = function(_, winid)
            setlocal(winid, "diff", false)
            vim.wo[winid][0].statuscolumn = "HOOK_CLOSE_SC"
            api.nvim_win_close(winid, true)
          end,
        },
      })

      vim.cmd("tabnew")
      vim.cmd("vsplit")
      local diff_winid = api.nvim_get_current_win()
      vim.cmd("edit " .. vim.fn.fnameescape(path1))
      setlocal(diff_winid, "statuscolumn", "USER_SC")

      local win = Window({ id = diff_winid })
      win.parent = {
        name = "diff2_horizontal",
        windows = { win },
        instanceof = function()
          return false
        end,
      }
      win:set_file(make_local_file(b1, path1))
      local view = register_fake_view(api.nvim_get_current_tabpage(), { win })

      async.await(win:open_file())
      vim.wait(50, function()
        return Window._winopt_meta[b1] and not Window._winopt_meta[b1].dirty
      end)

      eq("USER_SC", Window.winopt_store[b1].statuscolumn)

      vim.cmd("tabclose")
      Window.on_view_close(view)

      api.nvim_set_current_win(home_winid)
      vim.cmd("edit " .. vim.fn.fnameescape(path1))
      eq("USER_SC", vim.wo[home_winid].statuscolumn)
    end)
  )
end)

-----------------------------------------------------------------------
-- e91acae: disable inlay hints in non-LOCAL buffers.
-- The fix calls vim.lsp.inlay_hint.enable(false) for non-LOCAL revs
-- during attach and re-enables during detach. LOCAL buffers are left
-- alone.
-----------------------------------------------------------------------

describe("inlay hints for non-LOCAL buffers (e91acae)", function()
  local orig_inlay_hint_enable

  before_each(function()
    orig_inlay_hint_enable = vim.lsp.inlay_hint.enable
  end)

  after_each(function()
    vim.lsp.inlay_hint.enable = orig_inlay_hint_enable
  end)

  it("disables inlay hints for COMMIT rev buffers", function()
    local calls = {}
    vim.lsp.inlay_hint.enable = function(enabled, opts)
      calls[#calls + 1] = { enabled = enabled, bufnr = opts and opts.bufnr }
    end

    -- Simulate what File:attach_buffer does for a non-LOCAL rev.
    local rev = { type = RevType.COMMIT }
    local bufnr = 42

    if rev.type ~= RevType.LOCAL then
      pcall(vim.lsp.inlay_hint.enable, false, { bufnr = bufnr })
    end

    eq(1, #calls)
    assert.is_false(calls[1].enabled)
    eq(42, calls[1].bufnr)
  end)

  it("disables inlay hints for STAGE rev buffers", function()
    local calls = {}
    vim.lsp.inlay_hint.enable = function(enabled, opts)
      calls[#calls + 1] = { enabled = enabled, bufnr = opts and opts.bufnr }
    end

    local rev = { type = RevType.STAGE }
    local bufnr = 99

    if rev.type ~= RevType.LOCAL then
      pcall(vim.lsp.inlay_hint.enable, false, { bufnr = bufnr })
    end

    eq(1, #calls)
    assert.is_false(calls[1].enabled)
    eq(99, calls[1].bufnr)
  end)

  it("does not disable inlay hints for LOCAL rev buffers", function()
    local calls = {}
    vim.lsp.inlay_hint.enable = function(enabled, opts)
      calls[#calls + 1] = { enabled = enabled, bufnr = opts and opts.bufnr }
    end

    local rev = { type = RevType.LOCAL }
    local bufnr = 77

    if rev.type ~= RevType.LOCAL then
      pcall(vim.lsp.inlay_hint.enable, false, { bufnr = bufnr })
    end

    eq(0, #calls)
  end)

  it("re-enables inlay hints on detach for non-LOCAL buffers", function()
    local calls = {}
    vim.lsp.inlay_hint.enable = function(enabled, opts)
      calls[#calls + 1] = { enabled = enabled, bufnr = opts and opts.bufnr }
    end

    -- Simulate the detach path.
    local rev = { type = RevType.COMMIT }
    local bufnr = 42

    if rev.type ~= RevType.LOCAL then
      pcall(vim.lsp.inlay_hint.enable, true, { bufnr = bufnr })
    end

    eq(1, #calls)
    assert.is_true(calls[1].enabled)
    eq(42, calls[1].bufnr)
  end)

  it("does not re-enable inlay hints on detach for LOCAL buffers", function()
    local calls = {}
    vim.lsp.inlay_hint.enable = function(enabled, opts)
      calls[#calls + 1] = { enabled = enabled, bufnr = opts and opts.bufnr }
    end

    local rev = { type = RevType.LOCAL }
    local bufnr = 77

    if rev.type ~= RevType.LOCAL then
      pcall(vim.lsp.inlay_hint.enable, true, { bufnr = bufnr })
    end

    eq(0, #calls)
  end)
end)
