local config = require("diffview.config")
local diffview = require("diffview")
local helpers = require("diffview.tests.helpers")
local lib = require("diffview.lib")
local GitAdapter = require("diffview.vcs.adapters.git").GitAdapter

describe("worktree overview Git discovery", function()
  local notify, path, cmd, bootstrap, spawn, warnings, cwd, repo

  before_each(function()
    path, cmd, cwd = vim.env.PATH, config.get_config().git_cmd, vim.fn.getcwd()
    bootstrap = vim.deepcopy(GitAdapter.bootstrap)
    spawn = vim.uv.spawn
    notify, warnings = vim.notify, {}
    vim.notify = function(msg, level)
      if level == vim.log.levels.WARN then
        table.insert(warnings, msg)
      end
    end
    repo = helpers.make_repo()
    vim.api.nvim_set_current_dir(repo)
  end)

  after_each(function()
    vim.notify, vim.uv.spawn = notify, spawn
    vim.env.PATH, config.get_config().git_cmd = path, cmd
    GitAdapter.bootstrap = bootstrap
    helpers.close_view(lib.get_current_view())
    vim.api.nvim_set_current_dir(cwd)
    helpers.cleanup_repo(repo)
  end)

  it("warns without spawning when Git is missing from PATH", function()
    vim.env.PATH = vim.fn.tempname()
    local attempted = false
    vim.uv.spawn = function(...)
      attempted = true
      return spawn(...)
    end
    diffview.worktree_overview()
    assert.is_false(attempted)
    assert.matches("git", warnings[1])
    assert.is_nil(lib.get_current_view())
  end)

  it("checks the configured executable even if git is on PATH", function()
    local missing = repo .. "/no-such-git"
    config.get_config().git_cmd = { missing }
    diffview.worktree_overview()
    assert.is_truthy(warnings[1]:find(missing, 1, true))
    assert.is_nil(lib.get_current_view())
  end)

  it("warns if Git disappears after the executable check", function()
    -- Keep discovery independent of other VCS executables on the host.
    config.get_config().git_cmd = { vim.fn.exepath("git") }
    vim.env.PATH = vim.fn.tempname()
    local attempted = false
    vim.uv.spawn = function(command, opts, callback)
      if vim.tbl_contains(opts.args, "--git-dir") then
        attempted = true
        return nil, "ENOENT"
      end
      return spawn(command, opts, callback)
    end
    vim.api.nvim_set_current_dir(repo .. "/.git")
    diffview.worktree_overview()
    assert.is_true(attempted)
    assert.matches("git", warnings[1])
    assert.is_nil(lib.get_current_view())
  end)

  it("honours the absolute Git executable and its arguments without PATH", function()
    local git = vim.fn.exepath("git")
    -- Trigger the fallback from the Git directory, with the main
    -- worktree available for the resolver to bind to.
    vim.api.nvim_set_current_dir(repo .. "/.git")
    local probed = false
    vim.uv.spawn = function(command, opts, callback)
      if vim.tbl_contains(opts.args, "--git-dir") then
        probed = command == git and opts.args[1] == "-c" and opts.args[2] == "color.ui=false"
      end
      return spawn(command, opts, callback)
    end
    config.get_config().git_cmd = { git, "-c", "color.ui=false" }
    vim.env.PATH = vim.fn.tempname()
    diffview.worktree_overview()
    assert.is_true(probed)
    assert.equals(repo, lib.get_current_view().adapter.ctx.toplevel)
  end)
end)
