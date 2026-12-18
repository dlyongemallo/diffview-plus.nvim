local helpers = require("diffview.tests.helpers")
local lib = require("diffview.lib")
local api = vim.api

describe("literal file paths during repository discovery", function()
  local repo, literal, other, original, view

  before_each(function()
    repo = helpers.make_repo()
    literal = vim.fs.dirname(repo) .. "/$DIFFVIEW_TEST_TREE"
    other = repo .. "-other"
    original = vim.env.DIFFVIEW_TEST_TREE
    vim.env.DIFFVIEW_TEST_TREE = vim.fs.basename(other)
    for branch, path in pairs({ literal = literal, sibling = other }) do
      helpers.run({ "git", "worktree", "add", "-b", branch, path }, repo)
      helpers.write(path, "init.txt", { branch })
    end
    api.nvim_cmd({ cmd = "edit", args = { other .. "/init.txt" }, magic = { file = false } }, {})
    api.nvim_cmd({ cmd = "edit", args = { literal .. "/init.txt" }, magic = { file = false } }, {})
  end)

  after_each(function()
    vim.env.DIFFVIEW_TEST_TREE = original
    helpers.close_view(view)
    for _, path in ipairs({ repo, literal, other }) do
      vim.fn.delete(path, "rf")
    end
  end)

  it("keeps the named buffer and its repository when a component resembles $VAR", function()
    local buf = api.nvim_get_current_buf()
    assert.equals(literal .. "/init.txt", api.nvim_buf_get_name(buf))
    view = lib.diffview_open({})
    assert.equals(literal, view.adapter.ctx.toplevel)
    view:open()
    assert.is_true(vim.wait(5000, function()
      local win = view.cur_layout:get_main_win()
      return view.ready and view.panel.cur_file and win.file and win.file.bufnr == buf
    end))
    helpers.eq({ "literal" }, api.nvim_buf_get_lines(buf, 0, -1, false))
  end)

  it("uses the same literal root for overview discovery", function()
    assert.equals(literal, require("diffview").get_adapter().ctx.toplevel)
  end)

  it("picks the literal root for `diff_against_default_branch`", function()
    -- `init.defaultBranch` may not be `main`/`master`; ensure `main` exists.
    helpers.run({ "git", "update-ref", "refs/heads/main", "HEAD" }, literal)
    require("diffview.actions").diff_against_default_branch()
    view = lib.get_current_view() --[[@as DiffView? ]]
    assert.is_truthy(view)
    assert.equals(literal, view.adapter.ctx.toplevel)
  end)

  it("builds a literal `-L` path for `GitAdapter:file_history_options`", function()
    local GitAdapter = require("diffview.vcs.adapters.git").GitAdapter
    local arg_parser = require("diffview.arg_parser")
    local adapter = GitAdapter({ toplevel = literal, cpath = literal, path_args = {} })
    local log_opt = adapter:file_history_options({ 1, 1 }, {}, arg_parser.parse({}))
    assert.is_not_nil(log_opt)
    assert.same({ "1,1:init.txt" }, log_opt.L)
  end)
end)
