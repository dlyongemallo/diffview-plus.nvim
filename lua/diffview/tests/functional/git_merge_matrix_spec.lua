local async = require("diffview.async")
local Diff2 = require("diffview.scene.layouts.diff_2").Diff2
local Diff4 = require("diffview.scene.layouts.diff_4").Diff4
local GitAdapter = require("diffview.vcs.adapters.git").GitAdapter
local GitRev = require("diffview.vcs.adapters.git.rev").GitRev
local RevType = require("diffview.vcs.rev").RevType
local test_utils = require("diffview.tests.helpers")

local run = test_utils.system

local function setup_repo(case_name)
  local repo = test_utils.init_repo()
  local base_branch = vim.trim(run({ "git", "symbolic-ref", "--short", "HEAD" }, repo).stdout or "")

  if case_name == "modify_modify" then
    local path = repo .. "/conflict.txt"
    local f = assert(io.open(path, "w"))
    f:write("base\n")
    f:close()

    run({ "git", "add", "conflict.txt" }, repo)
    run({ "git", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "base" }, repo)

    run({ "git", "checkout", "-q", "-b", "side" }, repo)
    f = assert(io.open(path, "w"))
    f:write("side\n")
    f:close()
    run({ "git", "add", "conflict.txt" }, repo)
    run({ "git", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "side" }, repo)

    run({ "git", "checkout", "-q", base_branch }, repo)
    f = assert(io.open(path, "w"))
    f:write("main\n")
    f:close()
    run({ "git", "add", "conflict.txt" }, repo)
    run({ "git", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "main" }, repo)

    local merge = run(
      { "git", "-c", "merge.conflictStyle=merge", "merge", "--no-edit", "side" },
      repo,
      { allow_nonzero = true }
    )
    assert.is_true(merge.code ~= 0)

    return repo, "conflict.txt"
  elseif case_name == "modify_delete" then
    local path = repo .. "/delete_conflict.txt"
    local f = assert(io.open(path, "w"))
    f:write("base\n")
    f:close()

    run({ "git", "add", "delete_conflict.txt" }, repo)
    run({ "git", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "base" }, repo)

    run({ "git", "checkout", "-q", "-b", "side" }, repo)
    run({ "git", "rm", "-q", "delete_conflict.txt" }, repo)
    run({ "git", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "delete" }, repo)

    run({ "git", "checkout", "-q", base_branch }, repo)
    f = assert(io.open(path, "w"))
    f:write("main edit\n")
    f:close()
    run({ "git", "add", "delete_conflict.txt" }, repo)
    run({ "git", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "modify" }, repo)

    local merge = run({ "git", "merge", "--no-edit", "side" }, repo, { allow_nonzero = true })
    assert.is_true(merge.code ~= 0)

    return repo, "delete_conflict.txt"
  end

  error("unknown case")
end

describe("diffview.vcs.adapters.git merge conflict matrix", function()
  for _, case_name in ipairs({ "modify_modify", "modify_delete" }) do
    it(
      "opens conflict stages safely for " .. case_name,
      test_utils.async_test(function()
        local repo, conflict_path = setup_repo(case_name)

        local ok, err = pcall(function()
          local adapter = GitAdapter({
            toplevel = repo,
            cpath = repo,
            path_args = {},
          })

          local left = GitRev(RevType.STAGE, 0)
          local right = GitRev(RevType.LOCAL)
          local args = adapter:rev_to_args(left, right)

          local tracked_err, _, conflicts = async.await(
            adapter:tracked_files(
              left,
              right,
              args,
              "working",
              { default_layout = Diff2, merge_layout = Diff4 }
            )
          )

          assert.is_nil(tracked_err)
          assert.is_true(#conflicts > 0)

          local target
          for _, entry in ipairs(conflicts) do
            if entry.path == conflict_path then
              target = entry
              break
            end
          end

          assert.is_not_nil(target)

          -- Ensure all merge panes can be materialized without crashing,
          -- including missing stages for modify/delete style conflicts.
          for _, sym in ipairs({ "a", "b", "c", "d" }) do
            local file = target.layout[sym].file
            local bufnr = async.await(file:create_buffer())
            assert.is_true(type(bufnr) == "number")
          end
        end)

        vim.schedule(function()
          pcall(vim.fn.delete, repo, "rf")
        end)
        async.await(async.scheduler())

        if not ok then
          error(err)
        end
      end)
    )
  end
end)

describe("choosing BASE from conflict markers", function()
  local actions = require("diffview.actions")
  local api = vim.api
  local repo, view, buf, win, original_notify, warnings

  before_each(function()
    repo = setup_repo("modify_modify")
    view = require("diffview.lib").diffview_open({ "-C=" .. repo })
    view:open()
    assert.is_true(vim.wait(5000, function()
      local main = view.cur_layout:get_main_win()
      win = main.id
      buf = api.nvim_win_get_buf(win)
      return api.nvim_buf_get_name(buf) == repo .. "/conflict.txt"
    end))
    api.nvim_set_current_win(win)
    original_notify, warnings = vim.notify, {}
    vim.notify = function(message, level)
      if level == vim.log.levels.WARN then
        table.insert(warnings, message)
      end
    end
  end)

  after_each(function()
    vim.notify = original_notify
    if buf and api.nvim_buf_is_valid(buf) then
      vim.bo[buf].modified = false
    end
    test_utils.close_view(view)
    vim.fn.delete(repo, "rf")
  end)

  local function lines()
    return api.nvim_buf_get_lines(buf, 0, -1, false)
  end

  it("refuses a two-sided conflict but still permits explicit deletion", function()
    api.nvim_win_set_cursor(win, { 2, 0 })
    local original = lines()
    actions.conflict_choose("base")()
    test_utils.eq(original, lines())
    assert.is_false(vim.bo[buf].modified)
    assert.matches("BASE", warnings[1])
    actions.conflict_choose("none")()
    test_utils.eq({ "" }, lines())
  end)

  local diff3 =
    { "<<<<<<< HEAD", "main", "||||||| base", "ancestor", "=======", "side", ">>>>>>> side" }

  it("checks the last conflict before editing the first", function()
    api.nvim_buf_set_lines(buf, 0, 0, false, diff3)
    local tick = api.nvim_buf_get_changedtick(buf)
    async.await(actions.conflict_choose_all("base")())
    test_utils.eq(tick, api.nvim_buf_get_changedtick(buf))
    assert.matches("BASE", warnings[1])
    async.await(actions.conflict_choose_all("none")())
    test_utils.eq({ "" }, lines())
  end)

  it("accepts both empty and populated diff3 ancestors", function()
    local empty = vim.deepcopy(diff3)
    table.remove(empty, 4)
    local content = vim.list_extend(empty, diff3)
    api.nvim_buf_set_lines(buf, 0, -1, false, content)
    api.nvim_win_set_cursor(win, { 2, 0 })
    actions.conflict_choose("base")()
    test_utils.eq(diff3, lines())
    api.nvim_buf_set_lines(buf, 0, -1, false, content)
    async.await(actions.conflict_choose_all("base")())
    test_utils.eq({ "ancestor" }, lines())
    test_utils.eq({}, warnings)
  end)
end)
