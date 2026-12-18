local helpers = require("diffview.tests.helpers")

-- Session window ids are process-local. Use fresh editors for both halves
-- so a test cannot accidentally reuse live views or buffer variables.
local function editor(repo, script)
  local plugin = vim.api.nvim_get_runtime_file("plugin/diffview.lua", false)[1]
  local file = vim.fn.tempname() .. ".lua"
  vim.fn.writefile(
    vim.split([[
    vim.opt.rtp:prepend(vim.env.DV_ROOT)
    vim.cmd("filetype on")
    vim.cmd("runtime plugin/diffview.lua")
    require("diffview").setup({})
    local api = vim.api
    local lib = require("diffview.lib")
    local function review()
      assert(vim.wait(5000, function()
        local view = lib.get_current_view()
        if not (view and view.ready and view.panel.cur_file) then return false end
        local win = view.cur_layout:get_main_win()
        return api.nvim_win_get_buf(win.id) == vim.fn.bufnr("init.txt")
      end), "review did not open")
      return lib.get_current_view().cur_layout:get_main_win().id
    end
  ]] .. script, "\n"),
    file
  )
  local result = vim
    .system({ vim.v.progpath, "--headless", "-n", "-i", "NONE", "-u", "NONE", "-l", file }, {
      cwd = repo,
      env = { DV_ROOT = vim.fn.fnamemodify(plugin, ":h:h") },
      text = true,
    })
    :wait(10000)
  assert.equals(0, result.code, result.stderr)
  return result.stdout
end

describe("session review windows", function()
  local repo

  before_each(function()
    repo = helpers.make_repo()
    helpers.write(repo, "init.txt", { "modified on disk" })
  end)

  after_each(function()
    helpers.cleanup_repo(repo)
  end)

  local function roundtrip(before, after, on_load)
    editor(repo, before .. [[
      vim.cmd.DiffviewOpen()
      local main = review()
      api.nvim_set_current_win(main)
    ]] .. after .. [[
      vim.cmd("mksession! Review.vim")
    ]])
    local out = editor(repo, [[
      vim.cmd("source Review.vim")
    ]] .. (on_load or "") .. [[
      review()
      local user_windows = {}
      assert(#lib.views == 1, "expected a single restored review")
      for _, tab in ipairs(api.nvim_list_tabpages()) do
        if not lib.tabpage_to_view(tab) then
          local names = {}
          for _, win in ipairs(api.nvim_tabpage_list_wins(tab)) do
            local buf = api.nvim_win_get_buf(win)
            assert(vim.bo[buf].buflisted, "unlisted user buffer")
            table.insert(names, api.nvim_buf_get_lines(buf, 0, 1, false)[1])
          end
          table.insert(user_windows, names)
        end
      end
      io.write(vim.json.encode(user_windows))
      vim.v.this_session = ""
    ]])
    return vim.json.decode(out)
  end

  local shared = { "modified on disk" }

  it("ignores a review left behind when another editor overwrites the session", function()
    local save = [[
      vim.cmd.DiffviewOpen()
      review()
      vim.cmd("mksession! Review.vim")
    ]]
    editor(repo, save)
    assert.equals(1, vim.fn.filereadable(repo .. "/Review.vim.diffview.json"))

    -- A second editor without Diffview replaces only the session script.
    local cmd = { vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-n" }
    helpers.run(vim.list_extend(cmd, { "+mksession! Review.vim", "+qa" }), repo)

    local load = [[
      vim.cmd("badd init.txt")
      local buf = vim.fn.bufnr("init.txt")
      vim.cmd("source Review.vim")
      -- Wait for both scheduled steps, cleanup and replay.
      local done
      vim.schedule(function()
        vim.schedule(function() done = true end)
      end)
      assert(vim.wait(5000, function() return done end))
      assert(vim.bo[buf].buflisted, "stale cleanup unlisted a user buffer")
      assert(#lib.views == 0, "reopened a review from the previous session")
    ]]
    editor(repo, load)
  end)

  it("restores exactly one editing tab and one live review", function()
    helpers.eq({ shared }, roundtrip('vim.cmd("edit init.txt")', ""))
  end)

  it("keeps independent editing tabs and a user split of the same buffer", function()
    helpers.eq(
      { shared, shared, shared },
      roundtrip('vim.cmd("edit init.txt | tab split")', 'vim.cmd("vsplit")')
    )
  end)

  it("keeps a user split even when the review created the buffer", function()
    helpers.eq({ { "" }, shared }, roundtrip("", 'vim.cmd("vsplit")'))
  end)

  it("keeps the user split when an added file has a null comparison pane", function()
    helpers.run({ "git", "mv", "init.txt", "base.txt" }, repo)
    helpers.commit(repo, "rename fixture")
    helpers.write(repo, "init.txt", shared)
    helpers.eq({ shared, shared }, roundtrip('vim.cmd("edit init.txt")', 'vim.cmd("vsplit")'))
  end)

  it("keeps independent splits in a tab outside the review", function()
    helpers.eq({ { shared[1], shared[1] } }, roundtrip('vim.cmd("edit init.txt | split")', ""))
  end)

  it("does not guess positions if a split appears during restore", function()
    helpers.eq(
      { shared, { shared[1], shared[1] } },
      roundtrip(
        'vim.cmd("edit init.txt")',
        "",
        [[
      vim.cmd("wincmd l | wincmd l | vsplit")
    ]]
      )
    )
  end)

  it("leaves modified LOCAL windows visible", function()
    local dirty = { "unsaved text" }
    helpers.eq(
      { dirty, dirty },
      roundtrip(
        'vim.cmd("edit init.txt")',
        "",
        [[
      api.nvim_buf_set_lines(vim.fn.bufnr("init.txt"), 0, -1, false, { "unsaved text" })
    ]]
      )
    )
  end)
end)
