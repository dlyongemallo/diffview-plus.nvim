local helpers = require("diffview.tests.helpers")
local lib = require("diffview.lib")

local api = vim.api

describe("worktree paths", function()
  local repo, literal, sibling, overview, opened, old_env

  before_each(function()
    repo = helpers.make_repo()
    literal, sibling = repo .. " [ab]", repo .. " a"
    old_env = vim.env.DIFFVIEW_TEST_ROOT
    for branch, path in pairs({ literal = literal, sibling = sibling }) do
      helpers.run({ "git", "worktree", "add", "-b", branch, path }, repo)
      helpers.write(path, "init.txt", { branch })
    end
  end)

  after_each(function()
    vim.v.this_session = ""
    vim.env.DIFFVIEW_TEST_ROOT = old_env
    helpers.close_view(opened)
    helpers.close_view(overview)
    for _, path in ipairs({ literal, sibling, repo }) do
      vim.fn.delete(path, "rf")
    end
  end)

  local function check_local(path, content)
    opened = lib.get_current_view()
    assert.equals(path, opened.adapter.ctx.toplevel)
    assert.is_true(vim.wait(5000, function()
      local win = opened.cur_layout:get_main_win()
      return api.nvim_buf_get_name(api.nvim_win_get_buf(win.id)) == path .. "/init.txt"
    end))
    local buf = api.nvim_win_get_buf(opened.cur_layout:get_main_win().id)
    helpers.eq({ content }, api.nvim_buf_get_lines(buf, 0, -1, false))
    helpers.eq({ "literal" }, vim.fn.readfile(literal .. "/init.txt"))
    helpers.eq({ "sibling" }, vim.fn.readfile(sibling .. "/init.txt"))
  end

  it("opens the literal overview row even with a matching sibling", function()
    local adapter = require("diffview.vcs.adapters.git").GitAdapter({
      toplevel = repo,
      cpath = repo,
      path_args = {},
    })
    local Overview =
      require("diffview.scene.views.worktree_overview.worktree_overview_view").WorktreeOverviewView
    overview = Overview({ adapter = adapter })
    overview:open()
    for i, entry in ipairs(overview.entries) do
      if entry.path == literal then
        api.nvim_win_set_cursor(overview.winid, { i, 0 })
        overview:enter_selected()
        check_local(literal, "literal")
        local session = require("diffview.session")
        vim.v.this_session = vim.fn.tempname()
        session.save()
        helpers.close_view(opened)
        helpers.close_view(overview)
        overview = nil
        session.restore()
        check_local(literal, "literal")
        return
      end
    end
    error("missing literal worktree")
  end)

  it("still expands an interactive -C argument", function()
    vim.env.DIFFVIEW_TEST_ROOT = sibling
    vim.cmd("runtime plugin/diffview.lua")
    vim.cmd.DiffviewOpen("-C=$DIFFVIEW_TEST_ROOT")
    check_local(sibling, "sibling")
  end)
end)
