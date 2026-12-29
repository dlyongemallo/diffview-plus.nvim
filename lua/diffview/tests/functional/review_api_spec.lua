local api = vim.api
local config = require("diffview.config")
local dv_api = require("diffview.api")
local helpers = require("diffview.tests.helpers")
local lib = require("diffview.lib")

local eq = helpers.eq

describe("diffview.api for review tools", function()
  local repo, view, original, unregister, notify

  local function open(conf)
    config.setup(conf or {})
    view = lib.diffview_open({ "-C=" .. repo })
    view:open()
    assert.is_true(vim.wait(10000, function()
      return view.ready and view.initialized and view.cur_entry ~= nil
    end))
  end

  ---@return DiffView.Location?, string?
  local function go(path, opts)
    local result
    dv_api.goto_location(path, opts, function(...)
      result = { n = select("#", ...), ... }
    end)
    assert.is_true(vim.wait(10000, function()
      return result ~= nil
    end))
    return result[1], result[2]
  end

  local function panel_lines()
    return api.nvim_buf_get_lines(view.panel.bufid, 0, -1, false)
  end

  before_each(function()
    original = vim.deepcopy(config.get_config())
    notify = vim.notify
    repo = helpers.make_repo()
    for _, name in ipairs({ "a.txt", "b.txt", "c.txt", "gone.txt" }) do
      helpers.write(repo, name, helpers.body(name, 60))
    end
    helpers.commit(repo, "base")
    -- Three lines are deleted from the top of each file, and one is added.
    for _, name in ipairs({ "a.txt", "b.txt", "c.txt" }) do
      local lines = vim.list_slice(helpers.body(name, 60), 4)
      helpers.write(repo, name, vim.list_extend(lines, { "added" }))
    end
    vim.fn.delete(repo .. "/gone.txt")
    helpers.write(repo, "new.txt", { "one", "two" })
  end)

  after_each(function()
    if unregister then
      unregister()
      unregister = nil
    end
    vim.notify = notify
    helpers.close_view(view)
    view = nil
    config.setup(original)
    vim.cmd("silent! %bwipeout!")
    vim.fn.delete(repo, "rf")
  end)

  describe("goto_location", function()
    it("goes to a line of either side and opens its fold", function()
      open()
      for side, text in pairs({ a = "b.txt 30", b = "b.txt 33" }) do
        local loc = assert(go("b.txt", { side = side, line = 30 }))
        eq("b.txt", view.cur_entry.path)
        eq(view.cur_layout[side].id, loc.winid)
        eq(loc.winid, api.nvim_get_current_win())
        eq(text, helpers.line_at(loc.winid))
        assert.is_true(loc.exact)
        eq(
          -1,
          api.nvim_win_call(loc.winid, function()
            return vim.fn.foldclosed(".")
          end)
        )
      end
    end)

    it("leaves focus alone when asked to", function()
      open()
      view.panel:focus()
      local win = api.nvim_get_current_win()
      local loc = assert(go("c.txt", { line = 5, focus = false }))
      eq(win, api.nvim_get_current_win())
      eq("c.txt 8", helpers.line_at(loc.winid))
    end)

    it("moves the panel cursor along only when taking focus from the panel", function()
      open()
      local function panel_line()
        return helpers.line_at(view.panel.winid)
      end
      go("a.txt")
      view.panel:focus()
      go("b.txt", { focus = false })
      assert.is_truthy(panel_line():find("a.txt", 1, true))
      go("c.txt")
      assert.is_truthy(panel_line():find("c.txt", 1, true))
    end)

    it("clamps a line past the end", function()
      open()
      local loc = assert(go("b.txt", { line = 999 }))
      eq(58, loc.line)
      assert.is_false(loc.exact)
    end)

    it("reports a file or side that is not shown", function()
      open()
      local loc, err = go("nope.txt")
      assert.is_nil(loc)
      assert.matches("nope.txt", err)
      loc, err = go("new.txt", { side = "a" })
      assert.is_nil(loc)
      assert.matches("'a'", err)
      assert.is_nil((go("gone.txt", { side = "b" })))
      assert.is_not_nil((go("gone.txt", { side = "a", line = 7 })))
    end)

    it("maps the old side onto the inline layout", function()
      open({ view = { default = { layout = "diff1_inline" } } })
      local loc = assert(go("b.txt", { side = "a", line = 30 }))
      eq("b.txt 30", helpers.line_at(loc.winid))
      assert.is_false(loc.exact)
      -- A deleted line has only virtual text, above the first line here.
      eq(1, assert(go("b.txt", { side = "a", line = 2 })).line)
    end)

    it("reports only the last of two overlapping requests as opened", function()
      open()
      local first, second
      dv_api.goto_location("b.txt", {}, function(loc)
        first = loc or false
      end)
      dv_api.goto_location("c.txt", {}, function(loc)
        second = loc or false
      end)
      assert.is_true(vim.wait(10000, function()
        return first ~= nil and second ~= nil
      end))
      eq("c.txt", view.cur_entry.path)
      assert.is_false(first)
      assert.is_truthy(second)
    end)

    it("keeps the newest of two overlapping requests for the same file", function()
      open()
      local first, second
      dv_api.goto_location("b.txt", { line = 5 }, function(loc)
        first = loc or false
      end)
      dv_api.goto_location("b.txt", { line = 9 }, function(loc)
        second = loc or false
      end)
      assert.is_true(vim.wait(10000, function()
        return first ~= nil and second ~= nil
      end))
      assert.is_false(first)
      eq(9, second.line)
      eq(9, api.nvim_win_get_cursor(second.winid)[1])
    end)

    it("reports a binary file whose content is not shown", function()
      helpers.write(repo, "blob.bin", { "x\0y", "z" })
      open()
      local loc, err = go("blob.bin")
      assert.is_nil(loc)
      assert.is_truthy(err)
    end)

    it("reports an unknown side", function()
      open()
      for _, side in ipairs({ "z", "create", "emitter" }) do
        local loc, err = go("b.txt", { side = side })
        assert.is_nil(loc)
        assert.matches(side, err)
      end
    end)

    it("reports an error raised while opening the file", function()
      open()
      view.set_file = require("diffview.async").void(function()
        error("boom")
      end)
      local ok, loc, err = pcall(go, "b.txt")
      view.set_file = nil
      assert.is_true(ok)
      assert.is_nil(loc)
      assert.matches("b.txt", err)
    end)

    it("leaves a view in another tabpage, or a closed one, untouched", function()
      open()
      local entry, panel_file = view.cur_entry, view.panel.cur_file
      local path = entry.path == "b.txt" and "c.txt" or "b.txt"
      vim.cmd("tabnew")
      assert.is_nil((go(path, { view = view })))
      eq(entry, view.cur_entry)
      eq(panel_file, view.panel.cur_file)
      vim.cmd("tabclose")

      view:close()
      assert.is_nil((go(path, { view = view })))
    end)

    it("reports when no diff view is open", function()
      local loc, err = go("a.txt")
      assert.is_nil(loc)
      assert.is_truthy(err)
    end)
  end)

  describe("file_panel", function()
    local function order()
      return vim.tbl_map(function(file)
        return file.path
      end, view.panel:ordered_file_list())
    end

    it("orders files for display and navigation, and restores the default", function()
      open()
      local usual = order()
      eq("tree", view.panel.listing_style)

      dv_api.file_panel.set_order({ "c.txt", "a.txt" })
      eq({ "c.txt", "a.txt", "b.txt", "gone.txt", "new.txt" }, order())
      local shown = {}
      for _, line in ipairs(panel_lines()) do
        shown[#shown + 1] = line:match("(%w+%.txt)")
      end
      eq(order(), shown)

      go("c.txt")
      view:next_file()
      eq("a.txt", view.panel.cur_file.path)

      dv_api.file_panel.set_order({ "b.txt" })
      dv_api.file_panel.set_order(nil)
      eq(usual, order())
      eq("tree", view.panel.listing_style)
    end)

    it("orders a view in another tabpage without visiting it", function()
      open()
      vim.cmd("tabnew")
      local visits = 0
      local id = api.nvim_create_autocmd("TabEnter", {
        callback = function()
          visits = visits + 1
        end,
      })
      dv_api.file_panel.set_order({ "c.txt" }, { view = view })
      api.nvim_del_autocmd(id)
      vim.cmd("tabclose")
      eq(0, visits)
      eq("c.txt", order()[1])
    end)

    it("puts the cursor back on the file after ordering from another tabpage", function()
      open()
      go("c.txt")
      vim.cmd("tabnew")
      dv_api.file_panel.set_order({ "new.txt", "c.txt" }, { view = view })
      vim.cmd("tabclose")
      vim.wait(200)
      assert.is_truthy(helpers.line_at(view.panel.winid):find("c.txt", 1, true))
    end)

    it("rejects an order that is not a list without harming the panel", function()
      open()
      local usual = order()
      assert.is_false(pcall(dv_api.file_panel.set_order, "a.txt"))
      dv_api.file_panel.refresh()
      eq(usual, order())
      eq("tree", view.panel.listing_style)
    end)

    it("keeps the order across a refresh", function()
      open()
      dv_api.file_panel.set_order({ "new.txt", "c.txt" })
      local done = false
      view:update_files(function()
        done = true
      end)
      assert.is_true(vim.wait(10000, function()
        return done
      end))
      eq({ "new.txt", "c.txt", "a.txt", "b.txt", "gone.txt" }, order())
    end)

    it("renders annotations and drops them once unregistered", function()
      open()
      local seen = {}
      unregister = dv_api.file_panel.register_annotation_provider(function(ctx)
        seen[ctx.path] = ctx
        return ctx.path == "b.txt" and "2\nopen" or nil, "DiagnosticInfo"
      end)
      dv_api.file_panel.refresh()
      assert.matches(
        "b%.txt.* 2 open$",
        table.concat(
          vim.tbl_filter(function(line)
            return line:find("open", 1, true) ~= nil
          end, panel_lines()),
          "\n"
        )
      )
      eq("working", seen["b.txt"].kind)
      eq(repo, seen["b.txt"].toplevel)

      unregister()
      dv_api.file_panel.refresh()
      assert.is_nil(table.concat(panel_lines()):find("open", 1, true))
    end)

    it("ignores a highlight that is not a group name", function()
      open()
      for _, hl in ipairs({ 1, true, {} }) do
        unregister = dv_api.file_panel.register_annotation_provider(function()
          return "note", hl
        end)
        dv_api.file_panel.refresh()
        assert.is_truthy(table.concat(panel_lines()):find("b.txt.- note"))
        assert.is_false(vim.bo[view.panel.bufid].modifiable)
        unregister()
      end
    end)

    it("survives a failing provider and reports it once", function()
      open()
      local errors = 0
      vim.notify = function()
        errors = errors + 1
      end
      unregister = dv_api.file_panel.register_annotation_provider(function()
        error("boom")
      end)
      dv_api.file_panel.refresh()
      dv_api.file_panel.refresh()
      vim.wait(50)
      eq(1, errors)
      assert.is_truthy(table.concat(panel_lines()):find("b.txt", 1, true))
    end)
  end)

  it("exposes the line map", function()
    eq(3, (dv_api.line_map.between({ "x", "y" }, { "new", "x", "y" }, 2)))
  end)
end)
