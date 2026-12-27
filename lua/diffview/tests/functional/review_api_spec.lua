local api = vim.api
local config = require("diffview.config")
local dv_api = require("diffview.api")
local helpers = require("diffview.tests.helpers")
local lib = require("diffview.lib")

local eq = helpers.eq

describe("diffview.api for review tools", function()
  local repo, view, original, notify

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
end)
