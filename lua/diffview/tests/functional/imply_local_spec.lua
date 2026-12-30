local config = require("diffview.config")
local helpers = require("diffview.tests.helpers")
local inline_diff = require("diffview.scene.inline_diff")
local lib = require("diffview.lib")
local RevType = require("diffview.vcs.rev").RevType

local eq = helpers.eq

describe("--imply-local with the working tree on the left", function()
  local repo, view, original

  -- Each changed file's content in the working tree (left) and on `feat`
  -- (right). `nil` means the file doesn't exist there.
  local changes = {
    {
      path = "added.txt",
      status = "A",
      stats = { additions = 3, deletions = 0 },
      new = { "one", "two", "three" },
      hunks = { { 0, 0, 1, 3 } },
    },
    {
      path = "deleted.txt",
      status = "D",
      stats = { additions = 0, deletions = 1 },
      old = { "gone" },
      hunks = { { 1, 1, 0, 0 } },
    },
    {
      path = "mod.txt",
      status = "M",
      stats = { additions = 1, deletions = 1 },
      old = { "a", "b", "c" },
      new = { "a", "B", "c" },
      hunks = { { 2, 1, 2, 1 } },
    },
    {
      path = "new_name.txt",
      oldpath = "old_name.txt",
      status = "R",
      stats = { additions = 1, deletions = 0 },
      old = helpers.body("line", 20),
      new = vim.list_extend(helpers.body("line", 20), { "more" }),
      hunks = { { 20, 0, 21, 1 } },
    },
  }

  before_each(function()
    original = vim.deepcopy(config.get_config())
    repo = helpers.make_repo()
    for _, c in ipairs(changes) do
      if c.old then
        helpers.write(repo, c.oldpath or c.path, c.old)
      end
    end
    helpers.commit(repo, "base")
    helpers.run({ "git", "switch", "-q", "-c", "feat" }, repo)
    helpers.write(repo, "added.txt", changes[1].new)
    helpers.run({ "git", "rm", "-q", "deleted.txt" }, repo)
    helpers.write(repo, "mod.txt", changes[3].new)
    helpers.run({ "git", "mv", "old_name.txt", "new_name.txt" }, repo)
    helpers.write(repo, "new_name.txt", changes[4].new)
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

  local function open(layout, one_sided, range)
    config.setup({
      view = { default = { layout = layout }, one_sided_layout = one_sided or "default" },
    })
    view = lib.diffview_open({ "-C=" .. repo, range or "HEAD..feat", "--imply-local" })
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
      local layout = view.cur_layout
      if view.cur_entry ~= file or layout.name ~= file.layout.name then
        return false
      end
      for _, sym in ipairs(layout.symbols) do
        if not layout[sym].file:is_valid() then
          return false
        end
      end
      return layout.name ~= "diff1_inline" or layout._cached_old_lines ~= nil
    end))
    return view.cur_layout
  end

  ---Check that window `sym` shows `lines`, or is empty when `nil`. A
  ---working-tree side must be the file's own buffer, for LSP and editing.
  local function check_window(layout, sym, lines, path, msg)
    local file = layout[sym].file
    if lines == nil then
      assert.is_true(file.nulled, msg)
      return
    end
    assert.is_false(file.nulled, msg)
    eq(lines, vim.api.nvim_buf_get_lines(file.bufnr, 0, -1, false), msg)
    if file.rev.type == RevType.LOCAL then
      eq(repo .. "/" .. path, vim.api.nvim_buf_get_name(file.bufnr), msg)
    end
  end

  for _, range in ipairs({ "HEAD..feat", "HEAD...feat" }) do
    it("lists changes in the direction of " .. range, function()
      open("diff2_horizontal", nil, range)
      local paths = {}
      for _, file in view.files:iter() do
        paths[#paths + 1] = file.path
      end
      eq({ "added.txt", "deleted.txt", "mod.txt", "new_name.txt" }, paths)
      for _, c in ipairs(changes) do
        local file = entry(c.path)
        eq(RevType.LOCAL, file.revs.a.type, c.path)
        eq(RevType.COMMIT, file.revs.b.type, c.path)
        eq(c.status, file.status, c.path)
        eq(c.stats, file.stats, c.path)
        eq(c.oldpath, file.oldpath, c.path)
      end
    end)
  end

  for _, layout_name in ipairs({ "diff2_horizontal", "diff2_vertical", "diff1_plain" }) do
    for _, one_sided in ipairs({ "default", "raw" }) do
      it(
        ("shows each change in %s with one_sided_layout %s"):format(layout_name, one_sided),
        function()
          open(layout_name, one_sided)
          for _, c in ipairs(changes) do
            local layout = show(c.path)
            if one_sided == "raw" and (c.status == "A" or c.status == "D") then
              -- One window, showing whichever side has the file.
              eq("diff1_raw", layout.name, c.path)
              check_window(layout, "b", c.new or c.old, c.path, c.path)
            else
              eq(layout_name, layout.name, c.path)
              if layout.a then
                check_window(layout, "a", c.old, c.oldpath or c.path, c.path)
              end
              check_window(layout, "b", c.new, c.path, c.path)
            end
          end
        end
      )
    end
  end

  it("shows each change in diff1_inline", function()
    open("diff1_inline")
    for _, c in ipairs(changes) do
      local layout = show(c.path)
      eq("diff1_inline", layout.name, c.path)
      eq(RevType.LOCAL, layout.a_file.rev.type, c.path)
      eq(c.old or {}, layout._cached_old_lines, c.path)
      check_window(layout, "b", c.new, c.path, c.path)
      eq(c.hunks, inline_diff.get_hunks(layout.b.file.bufnr), c.path)
    end
  end)

  for _, layout_name in ipairs({ "diff2_horizontal", "diff1_inline" }) do
    it("shows unsaved edits to the working tree in " .. layout_name, function()
      vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/mod.txt"))
      vim.api.nvim_buf_set_lines(0, 0, 1, false, { "A" })
      open(layout_name)
      local layout = show("mod.txt")
      local old = layout.a and vim.api.nvim_buf_get_lines(layout.a.file.bufnr, 0, -1, false)
        or layout._cached_old_lines
      eq({ "A", "b", "c" }, old)
    end)
  end
end)
