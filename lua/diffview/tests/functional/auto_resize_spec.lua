local async = require("diffview.async")
local config = require("diffview.config")
local diffview = require("diffview")
local helpers = require("diffview.tests.helpers")
local lib = require("diffview.lib")

local Diff1 = require("diffview.scene.layouts.diff_1").Diff1
local Diff2Hor = require("diffview.scene.layouts.diff_2_hor").Diff2Hor
local Diff2Ver = require("diffview.scene.layouts.diff_2_ver").Diff2Ver
local Diff3Mixed = require("diffview.scene.layouts.diff_3_mixed").Diff3Mixed
local Diff4Mixed = require("diffview.scene.layouts.diff_4_mixed").Diff4Mixed
local Panel = require("diffview.ui.panel").Panel
local StandardView = require("diffview.scene.views.standard.standard_view").StandardView
local View = require("diffview.scene.view").View

local api = vim.api
local await = async.await

local function resize(columns, lines)
  vim.o.columns = columns
  vim.o.lines = lines or vim.o.lines
  api.nvim_exec_autocmds("VimResized", { modeline = false })
end

local function assert_equal_size(windows, dimension)
  local get_size = dimension == "width" and api.nvim_win_get_width or api.nvim_win_get_height
  local first = get_size(windows[1].id)
  for i = 2, #windows do
    assert.is_true(math.abs(first - get_size(windows[i].id)) <= 1)
  end
end

describe("view.auto_resize", function()
  local original_config, original_columns, original_lines, original_tab
  local original_listener_count
  local views

  local function make_view(layout_class, panel_config)
    local panel = Panel({ config = panel_config or { width = 25 } })
    panel.update_components = function() end
    panel.render = function() end
    local view = StandardView({ panel = panel })
    views[#views + 1] = view
    vim.cmd("tabnew")
    view.tabpage = api.nvim_get_current_tabpage()
    lib.add_view(view)
    view.cur_layout = layout_class({})
    await(view.cur_layout:create(api.nvim_get_current_win()))
    if panel_config ~= false then
      panel:open()
      panel:focus()
    end
    await(async.scheduler())
    return view
  end

  before_each(function()
    original_config = vim.deepcopy(config.get_config())
    original_columns, original_lines = vim.o.columns, vim.o.lines
    original_tab = api.nvim_get_current_tabpage()
    original_listener_count = #(DiffviewGlobal.emitter:get("view_closed") or {})
    views = {}
    config.setup({ use_icons = false })
    resize(160, 50)
  end)

  after_each(function()
    for i = #views, 1, -1 do
      if not views[i].tabpage then
        views[i]:close()
      end
      helpers.close_view(views[i])
    end
    api.nvim_set_current_tabpage(original_tab)
    vim.cmd("diffoff!")
    vim.cmd("silent! only!")
    resize(original_columns, original_lines)
    config.setup(original_config)
    assert.equals(original_listener_count, #(DiffviewGlobal.emitter:get("view_closed") or {}))
  end)

  it("defaults to enabled and accepts an opt-out", function()
    assert.is_true(config.get_config().view.auto_resize)
    config.setup({ view = { auto_resize = false } })
    assert.is_false(config.get_config().view.auto_resize)
  end)

  it("rejects non-boolean configuration", function()
    local utils = require("diffview.utils")
    local warn_stub = require("luassert.stub").new(utils, "warn")
    local ok, err = pcall(config.setup, { view = { auto_resize = "yes" } } --[[@as any]])
    warn_stub:revert()
    assert.is_true(ok, err)
    assert.is_true(config.get_config().view.auto_resize)
  end)

  it(
    "balances panes with panel focus and preserves panel width and focus",
    helpers.async_test(function()
      local view = make_view(Diff2Hor)
      local focused = api.nvim_get_current_win()
      assert.is_false(vim.wo.diff)
      for _, columns in ipairs({ 100, 200 }) do
        resize(columns)
        assert_equal_size(view.cur_layout.windows, "width")
        assert.equals(25, api.nvim_win_get_width(view.panel.winid))
        assert.equals(focused, api.nvim_get_current_win())
      end
    end)
  )

  it(
    "balances panes with diff focus and no panel",
    helpers.async_test(function()
      local view = make_view(Diff2Hor, false)
      view.cur_layout:get_main_win():focus()
      vim.wo.diff = true
      local focused = api.nvim_get_current_win()
      resize(100)
      assert_equal_size(view.cur_layout.windows, "width")
      assert.equals(focused, api.nvim_get_current_win())
    end)
  )

  it(
    "balances stacked panes and preserves a bottom panel's height",
    helpers.async_test(function()
      local view = make_view(Diff2Ver, { position = "bottom", height = 8 })
      resize(160, 35)
      assert_equal_size(view.cur_layout.windows, "height")
      assert.equals(8, api.nvim_win_get_height(view.panel.winid))
    end)
  )

  for _, layout_class in ipairs({ Diff3Mixed, Diff4Mixed }) do
    it(
      "balances " .. layout_class.name,
      helpers.async_test(function()
        local view = make_view(layout_class)
        resize(110, 35)
        local layout = view.cur_layout
        local top = { layout.a, layout.c }
        if layout.d then
          top[#top + 1] = layout.d
        end
        assert_equal_size(top, "width")
        assert_equal_size({ layout.a, layout.b }, "height")
      end)
    )
  end

  it(
    "defers inactive views until entered without resizing an ordinary tab",
    helpers.async_test(function()
      local first = make_view(Diff2Hor)
      api.nvim_win_set_width(first.cur_layout.a.id, 40)
      local second = make_view(Diff2Hor)
      api.nvim_win_set_width(second.cur_layout.a.id, 40)
      api.nvim_set_current_tabpage(original_tab)
      vim.cmd("vsplit")
      vim.wo.diff = true
      vim.cmd("wincmd p")
      vim.wo.diff = true
      vim.cmd("vertical resize 30")
      local focused = api.nvim_get_current_win()
      vim.o.columns = 200
      local native_width = api.nvim_win_get_width(focused)
      api.nvim_exec_autocmds("VimResized", { modeline = false })
      assert.equals(native_width, api.nvim_win_get_width(focused))
      assert.equals(focused, api.nvim_get_current_win())

      for _, view in ipairs({ first, second }) do
        api.nvim_set_current_tabpage(view.tabpage)
        assert_equal_size(view.cur_layout.windows, "width")
        assert.is_true(view.panel:is_focused())
      end

      api.nvim_win_set_width(second.cur_layout.a.id, 40)
      api.nvim_set_current_tabpage(original_tab)
      api.nvim_set_current_tabpage(second.tabpage)
      assert.equals(40, api.nvim_win_get_width(second.cur_layout.a.id))
    end)
  )

  it(
    "leaves pane sizes alone when disabled",
    helpers.async_test(function()
      config.setup({ use_icons = false, view = { auto_resize = false } })
      local view = make_view(Diff2Hor)
      api.nvim_win_set_width(view.cur_layout.a.id, 40)
      resize(200)
      assert.equals(40, api.nvim_win_get_width(view.cur_layout.a.id))
      api.nvim_set_current_tabpage(original_tab)
      resize(180)
      api.nvim_set_current_tabpage(view.tabpage)
      assert.equals(40, api.nvim_win_get_width(view.cur_layout.a.id))
    end)
  )

  it(
    "does not undo manual split resizing",
    helpers.async_test(function()
      local view = make_view(Diff2Hor)
      api.nvim_win_set_width(view.cur_layout.a.id, 40)
      await(async.scheduler())
      vim.cmd("redraw")
      assert.equals(40, api.nvim_win_get_width(view.cur_layout.a.id))
    end)
  )

  it(
    "skips single-pane layouts and non-standard views",
    helpers.async_test(function()
      make_view(Diff1, false)
      vim.cmd("vsplit")
      vim.cmd("vertical resize 30")
      local winid = api.nvim_get_current_win()
      resize(200)
      assert.equals(30, api.nvim_win_get_width(winid))

      local other = View()
      views[#views + 1] = other
      lib.add_view(other)
      resize(180)
      assert.equals(30, api.nvim_win_get_width(winid))
    end)
  )

  it(
    "retries an incomplete layout after files open and ignores closing views",
    helpers.async_test(function()
      local view = make_view(Diff2Hor)
      local layout = view.cur_layout
      view.cur_layout = nil
      resize(100)
      view.cur_layout = layout
      assert.is_true(
        math.abs(api.nvim_win_get_width(layout.a.id) - api.nvim_win_get_width(layout.b.id)) > 1
      )
      view.emitter:emit("file_open_post")
      assert_equal_size(layout.windows, "width")

      view.closing:send()
      api.nvim_win_set_width(layout.a.id, 40)
      resize(200)
      assert.equals(40, api.nvim_win_get_width(layout.a.id))
    end)
  )

  it(
    "clears the pending resize on recovery without undoing later manual resizing",
    helpers.async_test(function()
      local view = make_view(Diff2Hor)
      local layout = view.cur_layout
      layout.a:close(true)
      resize(100)
      view:ensure_layout()
      assert.is_true(layout:is_valid())
      assert_equal_size(layout.windows, "width")
      api.nvim_win_set_width(layout.a.id, 40)
      api.nvim_set_current_tabpage(original_tab)
      api.nvim_set_current_tabpage(view.tabpage)
      assert.equals(40, api.nvim_win_get_width(layout.a.id))
      view.emitter:emit("file_open_post")
      assert.equals(40, api.nvim_win_get_width(layout.a.id))
    end)
  )

  it(
    "resizes a file history view",
    helpers.async_test(function()
      local repo = helpers.make_repo()
      local ok, err = pcall(function()
        diffview.file_history(nil, { "-C=" .. repo })
        local view = assert(lib.get_current_view())
        ---@cast view FileHistoryView
        views[#views + 1] = view
        assert.is_true(vim.wait(5000, function()
          return view.cur_entry and view.cur_entry.opened
        end, 10))
        local pending = view:set_file_in_flight()
        if pending then
          await(pending)
        end
        view.panel:focus()
        resize(110)
        assert_equal_size(view.cur_layout.windows, "width")
        assert.is_true(view.panel:is_focused())
      end)
      helpers.cleanup_repo(repo)
      if not ok then
        error(err)
      end
    end)
  )
end)
