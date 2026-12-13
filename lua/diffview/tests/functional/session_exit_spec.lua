local helpers = require("diffview.tests.helpers")

describe("saving a session companion at exit", function()
  local repo, path

  before_each(function()
    repo = helpers.make_repo()
    helpers.write(repo, "init.txt", { "changed" })
    path = repo .. "/Session.vim.diffview.json"
  end)

  after_each(function()
    helpers.cleanup_repo(repo)
  end)

  local function editor(commands)
    local plugin = vim.api.nvim_get_runtime_file("plugin/diffview.lua", false)[1]
    local script = vim.fn.tempname() .. ".lua"
    vim.fn.writefile(
      vim.split([[
      vim.opt.rtp:prepend(vim.env.DV_ROOT)
      vim.cmd("filetype on")
      vim.cmd("runtime plugin/diffview.lua")
      require("diffview").setup({})
    ]] .. commands, "\n"),
      script
    )
    local result = vim
      .system({ vim.v.progpath, "--headless", "-u", "NONE", "-n", "-i", "NONE", "-l", script }, {
        cwd = repo,
        env = { DV_ROOT = vim.fn.fnamemodify(plugin, ":h:h") },
        text = true,
      })
      :wait(10000)
    assert.equals(0, result.code, result.stderr)
  end

  local save = [[
    vim.cmd.DiffviewOpen()
    local view = require("diffview.lib").get_current_view()
    assert(vim.wait(5000, function()
      return view.ready and view.panel.cur_file
        and vim.api.nvim_win_get_buf(view.cur_layout:get_main_win().id) == vim.fn.bufnr("init.txt")
    end))
    vim.cmd("mksession! Session.vim")
  ]]

  it("preserves a saved review when it closes before exit without another save", function()
    editor(save .. "vim.cmd.DiffviewClose()")
    assert.equals(1, vim.fn.filereadable(path))
    assert.equals(1, #vim.json.decode(vim.fn.readfile(path)[1]).views)
  end)

  it("still captures a session manager write during VimLeavePre", function()
    editor(save .. [[
      vim.cmd.DiffviewClose()
      vim.api.nvim_create_autocmd("VimLeavePre", {
        callback = function() vim.cmd("mksession! Session.vim") end,
      })
    ]])
    assert.equals(0, vim.fn.filereadable(path))
  end)
end)
