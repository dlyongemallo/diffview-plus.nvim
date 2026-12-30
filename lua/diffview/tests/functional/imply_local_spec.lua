local config = require("diffview.config")
local helpers = require("diffview.tests.helpers")
local lib = require("diffview.lib")
local RevType = require("diffview.vcs.rev").RevType

local eq = helpers.eq

describe("--imply-local with the working tree on the left", function()
  local repo, view, original

  before_each(function()
    original = vim.deepcopy(config.get_config())
    repo = helpers.make_repo()
    helpers.write(repo, "deleted.txt", { "gone" })
    helpers.write(repo, "old_name.txt", helpers.body("line", 20))
    helpers.write(repo, "mod.txt", { "a", "b" })
    helpers.commit(repo, "base")
    helpers.run({ "git", "switch", "-q", "-c", "feat" }, repo)
    helpers.write(repo, "added.txt", { "one", "two", "three" })
    helpers.run({ "git", "rm", "-q", "deleted.txt" }, repo)
    helpers.run({ "git", "mv", "old_name.txt", "new_name.txt" }, repo)
    helpers.write(repo, "new_name.txt", vim.list_extend(helpers.body("line", 20), { "more" }))
    helpers.write(repo, "mod.txt", { "a", "B", "c" })
    helpers.commit(repo, "feat")
    helpers.run({ "git", "switch", "-q", "-" }, repo)
  end)

  after_each(function()
    helpers.close_view(view)
    view = nil
    config.setup(original)
    vim.cmd("silent! %bwipeout!")
    vim.fn.delete(repo, "rf")
  end)

  local function open(layout)
    config.setup({ view = { default = { layout = layout } } })
    view = lib.diffview_open({ "-C=" .. repo, "HEAD..feat", "--imply-local" })
    view:open()
    assert.is_true(vim.wait(10000, function()
      return view.ready and view.initialized and view.cur_layout ~= nil
    end))
  end

  local function entry(path)
    for _, file in view.files:iter() do
      if file.path == path then
        return file
      end
    end
  end

  local function show(path)
    local file = entry(path)
    view:set_file(file)
    assert.is_true(vim.wait(5000, function()
      local b = view.cur_layout.b.file
      return view.cur_entry == file and b:is_valid()
    end))
    return file
  end

  it("lists changes in the direction of the range", function()
    open("diff2_horizontal")
    local file = entry("added.txt")
    eq(RevType.LOCAL, file.revs.a.type)
    eq("A", file.status)
    eq({ additions = 3, deletions = 0 }, file.stats)
    eq("D", entry("deleted.txt").status)
    eq({ additions = 0, deletions = 1 }, entry("deleted.txt").stats)
    eq("M", entry("mod.txt").status)
    eq({ additions = 2, deletions = 1 }, entry("mod.txt").stats)
    local renamed = entry("new_name.txt")
    eq("R", renamed.status)
    eq("old_name.txt", renamed.oldpath)
  end)

  it("shows an added file in the split layout", function()
    open("diff2_horizontal")
    show("added.txt")
    local layout = view.cur_layout
    assert.is_true(layout.a.file.nulled)
    assert.is_false(layout.b.file.nulled)
    eq({ "one", "two", "three" }, vim.api.nvim_buf_get_lines(layout.b.file.bufnr, 0, -1, false))
  end)

  it("shows an added file in the inline layout", function()
    open("diff1_inline")
    show("added.txt")
    local layout = view.cur_layout
    assert.is_true(vim.wait(5000, function()
      return layout._cached_old_lines ~= nil
    end))
    local bufnr = layout.b.file.bufnr
    eq({ "one", "two", "three" }, vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))
    eq({ { 0, 0, 1, 3 } }, require("diffview.scene.inline_diff").get_hunks(bufnr))
  end)
end)
