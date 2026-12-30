-- End-to-end and unit tests for `conflict_choose_side` on modify/delete
-- conflicts against real git repos and the real filesystem.
local actions = require("diffview.actions")
local async = require("diffview.async")
local config = require("diffview.config")
local lib = require("diffview.lib")
local utils = require("diffview.utils")
local Diff4 = require("diffview.scene.layouts.diff_4").Diff4
local DiffView = require("diffview.scene.views.diff.diff_view").DiffView
local JjAdapter = require("diffview.vcs.adapters.jj").JjAdapter
local JjRev = require("diffview.vcs.adapters.jj.rev").JjRev
local RevType = require("diffview.vcs.rev").RevType
local VCSAdapter = require("diffview.vcs.adapter").VCSAdapter
local helpers = require("diffview.tests.helpers")

local api = vim.api
local await = async.await
local eq = helpers.eq

local stubs = {}
local function stub(tbl, key, val)
  stubs[#stubs + 1] = { tbl, key, tbl[key] }
  tbl[key] = val
end
local function restore_stubs()
  for i = #stubs, 1, -1 do
    local s = stubs[i]
    s[1][s[2]] = s[3]
  end
  stubs = {}
end

---Create a git repo in a modify/delete conflict state.
---@param shape "ud"|"du"|"ud_symlink"
---@return string repo
---@return string file
local function setup_conflict_repo(shape)
  local repo = helpers.init_repo()
  local base_branch = helpers.run({ "git", "symbolic-ref", "--short", "HEAD" }, repo)
  local file = shape == "ud_symlink" and "sym.txt" or "delete_conflict.txt"
  local abs = repo .. "/" .. file

  if shape == "ud_symlink" then
    assert(vim.uv.fs_symlink("base_target", abs))
  else
    local f = assert(io.open(abs, "w"))
    f:write("base\n")
    f:close()
  end
  helpers.run({ "git", "add", file }, repo)
  helpers.run({ "git", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "base" }, repo)

  helpers.run({ "git", "checkout", "-q", "-b", "side" }, repo)
  if shape == "ud" or shape == "ud_symlink" then
    helpers.run({ "git", "rm", "-q", file }, repo)
  else
    local f = assert(io.open(abs, "w"))
    f:write("side edit\n")
    f:close()
    helpers.run({ "git", "add", file }, repo)
  end
  helpers.run({ "git", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "side" }, repo)

  helpers.run({ "git", "checkout", "-q", base_branch }, repo)
  if shape == "ud" then
    local f = assert(io.open(abs, "w"))
    f:write("main edit\n")
    f:close()
    helpers.run({ "git", "add", file }, repo)
  elseif shape == "ud_symlink" then
    assert(vim.uv.fs_unlink(abs))
    -- Broken symlink: target does not exist on disk.
    assert(vim.uv.fs_symlink("missing_target", abs))
    helpers.run({ "git", "add", file }, repo)
  else
    helpers.run({ "git", "rm", "-q", file }, repo)
  end
  helpers.run({ "git", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "main" }, repo)

  local merge = helpers.system(
    { "git", "merge", "--no-edit", "side" },
    repo,
    { allow_nonzero = true }
  )
  assert.is_true(merge.code ~= 0)

  return repo, file
end

---Open a real DiffView on `repo` and wait until `file` is loaded in the main window.
---@param repo string
---@param file string
---@param opts? { allow_null_local?: boolean }
---@return DiffView view
---@return integer main_buf
local function open_conflict_view(repo, file, opts)
  opts = opts or {}
  local view = lib.diffview_open({ "-C=" .. repo })
  view:open()
  local main_buf
  -- 30s because parallel `PlenaryBustedDirectory` workers on the CI runner
  -- can starve this view's async scan under load.
  assert.is_true(
    vim.wait(30000, function()
      if not (view.ready and view.cur_entry and view.cur_entry.path == file) then
        return false
      end
      local main = view.cur_layout and view.cur_layout:get_main_win()
      if not (main and main:is_valid() and main.file and main.file:is_valid()) then
        return false
      end
      main_buf = main.file.bufnr
      if not api.nvim_buf_is_valid(main_buf) then
        return false
      end
      if opts.allow_null_local then
        return main.file.loaded
      end
      return api.nvim_buf_get_name(main_buf) == repo .. "/" .. file
    end),
    "timed out waiting for conflict view to open"
  )
  -- Give sibling panes' async `create_buffer` calls a chance to finish
  -- before the caller invokes an action. A pane still mid-load can
  -- otherwise surface a late `Failed to create diff buffer` via
  -- `utils.err` during the test body (e.g., stage 2 of a broken symlink
  -- on a slow CI runner).
  vim.wait(30000, function()
    local layout = view.cur_layout
    if not layout or not layout.windows then
      return false
    end
    for _, win in ipairs(layout.windows) do
      local f = win.file
      if f and f.active and not f.loaded then
        return false
      end
    end
    return true
  end, 50)
  return view, main_buf
end

describe("conflict_choose_side integration (git modify/delete)", function()
  local repo
  local view
  local orig_config
  local errors
  local warnings
  local infos

  ---The messages reported so far, for an assertion's failure message.
  ---@return string
  local function messages()
    return vim.inspect({ errors = errors, warnings = warnings, infos = infos })
  end

  before_each(function()
    orig_config = vim.deepcopy(config.get_config())
    errors = {}
    warnings = {}
    infos = {}
    stub(utils, "err", function(msg)
      errors[#errors + 1] = msg
    end)
    stub(utils, "warn", function(msg)
      warnings[#warnings + 1] = msg
    end)
    stub(utils, "info", function(msg)
      infos[#infos + 1] = msg
    end)
  end)

  after_each(function()
    if view then
      helpers.close_view(view)
      view = nil
    end
    if repo then
      helpers.cleanup_repo(repo)
      repo = nil
    end
    config.setup(orig_config)
    restore_stubs()
  end)

  it(
    "accepts THEIRS delete on a UD conflict: removes file, resolves index, removes buffer, and saves undo blob",
    helpers.async_test(function()
      local file
      repo, file = setup_conflict_repo("ud")
      local abs = repo .. "/" .. file

      local prompt_text, default_choice
      stub(vim.fn, "confirm", function(msg, _, default)
        prompt_text = msg
        default_choice = default
        return 1
      end)

      local main_buf
      view, main_buf = open_conflict_view(repo, file)
      assert.is_true(view.cur_entry.layout.c.file.nulled)

      await(actions.conflict_choose_side("theirs")())

      -- Confirm prompt mentioned the path and side, defaulting to No (2).
      assert.matches(file, prompt_text, 1, true)
      assert.matches("THEIRS", prompt_text, 1, true)
      eq(2, default_choice)

      -- Working-copy file is removed and buffer is deleted.
      assert.is_nil(vim.uv.fs_lstat(abs), messages())
      assert.is_false(api.nvim_buf_is_valid(main_buf), messages())

      -- Git index is resolved (`D  <file>`) and `git commit` succeeds.
      -- Poll because `actions.conflict_choose_side` kicks off a trailing
      -- `view:update_files` immediately after `accept_delete` returns; its
      -- own git commands run concurrently with this one against the same
      -- repo, and under CI load one `git status` snapshot can transiently
      -- read empty even though the index is already staged for deletion.
      assert.is_true(
        vim.wait(3000, function()
          return helpers.run({ "git", "status", "--porcelain=v1", file }, repo) == "D  " .. file
        end),
        "git status did not report a staged deletion within 3 s: " .. messages()
      )
      helpers.run({ "git", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "resolved" }, repo)

      -- View refreshes and clears `conflicting`.
      assert.is_true(
        vim.wait(3000, function()
          return #view.files.conflicting == 0
        end),
        messages()
      )

      -- Close the view before switching tabs so closing the undo tab cannot
      -- trigger a `tab_enter` refresh right before `cleanup_repo`.
      helpers.close_view(view)
      view = nil

      -- Undo command in the info message includes repository context and
      -- recovers the deleted file's content even from outside the repo.
      local undo_cmd = infos[1] and infos[1]:match("Undo with (.+)$")
      assert.is_not_nil(undo_cmd, "expected undo command in info message")
      local orig_cwd = vim.fn.getcwd()
      local outside_dir = vim.fn.tempname()
      vim.fn.mkdir(outside_dir, "p")
      local ok_undo, undo_err = pcall(function()
        vim.cmd("cd " .. vim.fn.fnameescape(outside_dir))
        vim.cmd("tabnew")
        vim.cmd(undo_cmd:sub(2))
        local recovered = api.nvim_buf_get_lines(0, 0, -1, false)
        eq({ "main edit" }, recovered)
        vim.bo[0].modified = false
        vim.cmd("bwipeout!")
        vim.cmd("tabclose")
      end)
      vim.cmd("cd " .. vim.fn.fnameescape(orig_cwd))
      pcall(vim.fn.delete, outside_dir, "rf")
      if not ok_undo then
        error(undo_err)
      end
    end)
  )

  it(
    "treats glob characters in conflicted filenames literally without deleting matching tracked files",
    helpers.async_test(function()
      repo = helpers.init_repo()
      local base_branch = helpers.run({ "git", "symbolic-ref", "--short", "HEAD" }, repo)
      local glob_file = "f*.txt"
      local other_file = "foo.txt"

      local f1 = assert(io.open(repo .. "/" .. glob_file, "w"))
      f1:write("base glob\n")
      f1:close()
      local f2 = assert(io.open(repo .. "/" .. other_file, "w"))
      f2:write("keep me\n")
      f2:close()
      helpers.run({ "git", "--literal-pathspecs", "add", "--", glob_file, other_file }, repo)
      helpers.run({ "git", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "base" }, repo)

      helpers.run({ "git", "checkout", "-q", "-b", "side" }, repo)
      helpers.run({ "git", "--literal-pathspecs", "rm", "-q", "--", glob_file }, repo)
      helpers.run({ "git", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "delete" }, repo)

      helpers.run({ "git", "checkout", "-q", base_branch }, repo)
      f1 = assert(io.open(repo .. "/" .. glob_file, "w"))
      f1:write("main glob edit\n")
      f1:close()
      helpers.run({ "git", "--literal-pathspecs", "add", "--", glob_file }, repo)
      helpers.run({ "git", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "modify" }, repo)

      local merge = helpers.system(
        { "git", "merge", "--no-edit", "side" },
        repo,
        { allow_nonzero = true }
      )
      assert.is_true(merge.code ~= 0)

      stub(vim.fn, "confirm", function()
        return 1
      end)

      view = open_conflict_view(repo, glob_file)
      await(actions.conflict_choose_side("theirs")())

      assert.is_nil(vim.uv.fs_lstat(repo .. "/" .. glob_file), messages())
      assert.is_not_nil(vim.uv.fs_lstat(repo .. "/" .. other_file))
      eq("", helpers.run({ "git", "status", "--porcelain=v1", "--", other_file }, repo))
      eq(
        "D  " .. glob_file,
        helpers.run(
          { "git", "--literal-pathspecs", "status", "--porcelain=v1", "--", glob_file },
          repo
        )
      )
      assert.is_true(
        vim.wait(3000, function()
          return #view.files.conflicting == 0
        end),
        messages()
      )
    end)
  )

  it(
    "accepts OURS delete on a DU conflict: removes file and clears unmerged entry cleanly",
    helpers.async_test(function()
      local file
      repo, file = setup_conflict_repo("du")
      local abs = repo .. "/" .. file

      stub(vim.fn, "confirm", function()
        return 1
      end)

      local main_buf
      view, main_buf = open_conflict_view(repo, file)
      assert.is_true(view.cur_entry.layout.a.file.nulled)

      await(actions.conflict_choose_side("ours")())

      assert.is_nil(vim.uv.fs_lstat(abs), messages())
      assert.is_false(api.nvim_buf_is_valid(main_buf), messages())
      eq("", helpers.run({ "git", "status", "--porcelain=v1", file }, repo))
      helpers.run({ "git", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "resolved" }, repo)

      assert.is_true(
        vim.wait(3000, function()
          return #view.files.conflicting == 0
        end),
        messages()
      )
    end)
  )

  it(
    "handles a broken symlink on a UD conflict without failing",
    helpers.async_test(function()
      local file
      repo, file = setup_conflict_repo("ud_symlink")
      local abs = repo .. "/" .. file

      stub(vim.fn, "confirm", function()
        return 1
      end)

      view = open_conflict_view(repo, file, { allow_null_local = true })
      await(actions.conflict_choose_side("theirs")())

      assert.is_nil(vim.uv.fs_lstat(abs), messages())
      -- The 100 ms trailing-debounced `update_files_impl` kicks off after
      -- `accept_delete` returns and pumps git commands on the same repo
      -- via `helpers.run`'s `vim.wait`; without a bounded wait, the first
      -- snapshot can hit a window where one `git status` returns nothing
      -- for the pathspec, even though the index is already staged
      -- (reproduced on 0.10.4 before switching `helpers.system` off
      -- `vim.system`, and still rare on 0.13.0 CI).
      assert.is_true(
        vim.wait(3000, function()
          return helpers.run({ "git", "status", "--porcelain=v1", file }, repo) == "D  " .. file
        end),
        "git status did not report a staged deletion within 3 s: " .. messages()
      )
      assert.is_true(
        vim.wait(3000, function()
          return #view.files.conflicting == 0
        end),
        messages()
      )
      assert.is_not_nil(infos[1])
      assert.matches("ln -s", infos[1], 1, true)
      assert.matches("missing_target", infos[1], 1, true)
      eq({}, errors)
    end)
  )

  it(
    "cancelling the confirmation prompt leaves the file and conflict untouched",
    helpers.async_test(function()
      local file
      repo, file = setup_conflict_repo("ud")
      local abs = repo .. "/" .. file

      stub(vim.fn, "confirm", function()
        return 2
      end)

      local main_buf
      view, main_buf = open_conflict_view(repo, file)
      await(actions.conflict_choose_side("theirs")())

      assert.is_not_nil(vim.uv.fs_lstat(abs))
      assert.is_true(api.nvim_buf_is_valid(main_buf))
      eq("UD " .. file, helpers.run({ "git", "status", "--porcelain=v1", file }, repo))
    end)
  )

  it(
    "skips the confirmation prompt when `view.merge_tool.confirm_delete` is false",
    helpers.async_test(function()
      config.setup(vim.tbl_deep_extend("force", orig_config, {
        view = { merge_tool = { confirm_delete = false } },
      }))

      local file
      repo, file = setup_conflict_repo("ud")
      local abs = repo .. "/" .. file

      local prompted = false
      stub(vim.fn, "confirm", function()
        prompted = true
        return 2
      end)

      view = open_conflict_view(repo, file)
      await(actions.conflict_choose_side("theirs")())

      assert.is_false(prompted)
      assert.is_nil(vim.uv.fs_lstat(abs), messages())
      -- See the comment on the equivalent poll in the first `it` above.
      assert.is_true(
        vim.wait(3000, function()
          return helpers.run({ "git", "status", "--porcelain=v1", file }, repo) == "D  " .. file
        end),
        "git status did not report a staged deletion within 3 s: " .. messages()
      )
      assert.is_true(
        vim.wait(3000, function()
          return #view.files.conflicting == 0
        end),
        messages()
      )
    end)
  )

  it(
    "refuses before prompting when the merged buffer has unsaved edits",
    helpers.async_test(function()
      local file
      repo, file = setup_conflict_repo("ud")
      local abs = repo .. "/" .. file

      local prompted = false
      stub(vim.fn, "confirm", function()
        prompted = true
        return 1
      end)

      local main_buf
      view, main_buf = open_conflict_view(repo, file)
      api.nvim_buf_set_lines(main_buf, 0, -1, false, { "unsaved local edit" })
      assert.is_true(vim.bo[main_buf].modified)

      await(actions.conflict_choose_side("theirs")())

      assert.is_false(prompted)
      assert.is_not_nil(vim.uv.fs_lstat(abs))
      assert.is_true(#errors > 0)
      assert.matches("unsaved changes", errors[1])

      vim.bo[main_buf].modified = false
    end)
  )

  it(
    "succeeds cleanly when `view.winfixbuf` is enabled and another window shows the buffer",
    helpers.async_test(function()
      config.setup(vim.tbl_deep_extend("force", orig_config, {
        view = { winfixbuf = true, merge_tool = { confirm_delete = false } },
      }))

      local file
      repo, file = setup_conflict_repo("ud")
      local abs = repo .. "/" .. file

      local main_buf
      view, main_buf = open_conflict_view(repo, file)

      -- Open a second window in another tab showing the same file with winfixbuf.
      vim.cmd("tabnew")
      local extra_tab = api.nvim_get_current_tabpage()
      local extra_win = api.nvim_get_current_win()
      api.nvim_win_set_buf(extra_win, main_buf)
      vim.wo[extra_win].winfixbuf = true
      api.nvim_set_current_tabpage(view.tabpage)

      await(actions.conflict_choose_side("theirs")())

      assert.is_nil(vim.uv.fs_lstat(abs), messages())
      assert.is_false(api.nvim_buf_is_valid(main_buf), messages())
      assert.is_true(api.nvim_win_is_valid(extra_win))
      assert.is_true(vim.wo[extra_win].winfixbuf)
      assert.is_true(
        vim.wait(3000, function()
          return #view.files.conflicting == 0
        end),
        messages()
      )

      -- Close the view before closing `extra_tab` so closing `extra_tab` does
      -- not trigger a `tab_enter` refresh on `view` right before `cleanup_repo`.
      helpers.close_view(view)
      view = nil

      vim.wo[extra_win].winfixbuf = false
      if api.nvim_tabpage_is_valid(extra_tab) then
        api.nvim_set_current_tabpage(extra_tab)
        vim.cmd("tabclose")
      end
    end)
  )

  it(
    "copies content normally when choosing the non-deleted side",
    helpers.async_test(function()
      local file
      repo, file = setup_conflict_repo("du")
      local abs = repo .. "/" .. file

      local prompted = false
      stub(vim.fn, "confirm", function()
        prompted = true
        return 1
      end)

      local main_buf
      view, main_buf = open_conflict_view(repo, file)
      api.nvim_buf_set_lines(main_buf, 0, -1, false, { "edited" })

      await(actions.conflict_choose_side("theirs")())

      assert.is_false(prompted)
      assert.is_not_nil(vim.uv.fs_lstat(abs))
      eq({ "side edit" }, api.nvim_buf_get_lines(main_buf, 0, -1, false))

      vim.bo[main_buf].modified = false
    end)
  )

  it(
    "preserves raw working-copy bytes in the recovery blob when a clean filter is active",
    helpers.async_test(function()
      local file
      repo, file = setup_conflict_repo("ud")
      local abs = repo .. "/" .. file

      -- Configure a clean filter that would rewrite the content if
      -- `hash-object` did not pass `--no-filters`.
      local attr = assert(io.open(repo .. "/.gitattributes", "w"))
      attr:write(file .. " filter=rewrite\n")
      attr:close()
      helpers.run({ "git", "config", "filter.rewrite.clean", "sed s/main/CLEANED/" }, repo)

      local GitAdapter = require("diffview.vcs.adapters.git").GitAdapter
      local adapter = GitAdapter({ toplevel = repo, cpath = repo, path_args = {} })

      local ok, undo = await(adapter:accept_delete(file, "theirs"))

      assert.is_true(ok)
      assert.is_nil(vim.uv.fs_lstat(abs), messages())
      local blob = undo and undo:match("'show'%s+'(%x+)'")
      assert.is_not_nil(blob, "expected hash in undo command: " .. tostring(undo))
      assert.is_true(#blob >= 40, "expected full SHA in undo command, got: " .. blob)
      eq("main edit", helpers.run({ "git", "show", blob }, repo))
    end)
  )

  it(
    "aborts deletion without running `git rm` when saving the recovery blob fails",
    helpers.async_test(function()
      local file
      repo, file = setup_conflict_repo("ud")
      local abs = repo .. "/" .. file

      local GitAdapter = require("diffview.vcs.adapters.git").GitAdapter
      local adapter = GitAdapter({ toplevel = repo, cpath = repo, path_args = {} })
      local orig_exec = adapter.exec_sync
      local rm_called = false
      adapter.exec_sync = function(self, args, opt)
        if vim.tbl_contains(args, "hash-object") then
          return {}, 1, { "fatal: unable to write object" }
        end
        if vim.tbl_contains(args, "rm") then
          rm_called = true
        end
        return orig_exec(self, args, opt)
      end

      local ok, undo = await(adapter:accept_delete(file, "theirs"))

      assert.is_false(ok)
      assert.is_nil(undo)
      assert.is_false(rm_called)
      assert.is_not_nil(vim.uv.fs_lstat(abs))
      -- Original file contents are restored intact on disk.
      local f = assert(io.open(abs, "r"))
      local content = f:read("*a")
      f:close()
      eq("main edit\n", content)
      assert.is_true(#errors > 0)
    end)
  )

  it(
    "refuses live deletion when the chosen side still exists in the git index",
    helpers.async_test(function()
      local file
      repo, file = setup_conflict_repo("ud")
      local abs = repo .. "/" .. file

      local GitAdapter = require("diffview.vcs.adapters.git").GitAdapter
      local adapter = GitAdapter({ toplevel = repo, cpath = repo, path_args = {} })

      -- In a UD conflict, OURS (stage 2) exists while THEIRS (stage 3) is absent.
      local ok, undo = await(adapter:accept_delete(file, "ours"))

      assert.is_false(ok)
      assert.is_nil(undo)
      assert.is_not_nil(vim.uv.fs_lstat(abs))
      eq("UD " .. file, helpers.run({ "git", "status", "--porcelain=v1", file }, repo))
      assert.is_true(#errors > 0)
      assert.matches("still has", errors[1])
    end)
  )

  it(
    "preserves concurrent writes made while the recovery blob is being written",
    helpers.async_test(function()
      local file
      repo, file = setup_conflict_repo("ud")
      local abs = repo .. "/" .. file

      local GitAdapter = require("diffview.vcs.adapters.git").GitAdapter
      local adapter = GitAdapter({ toplevel = repo, cpath = repo, path_args = {} })
      local orig_exec = adapter.exec_sync
      local rm_called = false
      adapter.exec_sync = function(self, args, opt)
        if vim.tbl_contains(args, "hash-object") then
          local out, code, stderr = orig_exec(self, args, opt)
          -- Simulate an autosave writing newer edits while `hash-object` ran.
          local f = assert(io.open(abs, "w"))
          f:write("concurrently saved edit\n")
          f:close()
          return out, code, stderr
        end
        if vim.tbl_contains(args, "rm") then
          rm_called = true
        end
        return orig_exec(self, args, opt)
      end

      local ok = await(adapter:accept_delete(file, "theirs"))

      assert.is_false(ok)
      assert.is_false(rm_called)
      local f = assert(io.open(abs, "r"))
      local content = f:read("*a")
      f:close()
      eq("concurrently saved edit\n", content)
      assert.is_true(#errors > 0)
      assert.matches("modified during deletion", errors[1])
    end)
  )
end)

describe("conflict_choose_side guards", function()
  local errors
  local warnings

  before_each(function()
    errors = {}
    warnings = {}
    stub(utils, "err", function(msg)
      errors[#errors + 1] = msg
    end)
    stub(utils, "warn", function(msg)
      warnings[#warnings + 1] = msg
    end)
  end)

  after_each(function()
    restore_stubs()
  end)

  it(
    "refuses a nulled side backed by a null-tree sentinel without prompting",
    helpers.async_test(function()
      local prompted = false
      stub(vim.fn, "confirm", function()
        prompted = true
        return 1
      end)

      local base_file = {
        nulled = true,
        rev = JjRev.new_null_tree(),
        adapter = { Rev = JjRev },
      }
      local layout = {
        class = Diff4,
        instanceof = function(_, cls)
          return cls == Diff4
        end,
        a = { file = { nulled = false } },
        b = { file = { nulled = false } },
        c = { file = { nulled = false } },
        d = { file = base_file },
        get_main_win = function()
          return {
            file = { nulled = false },
            is_valid = function()
              return true
            end,
          }
        end,
      }
      local fake_view = {
        class = DiffView,
        instanceof = function(_, cls)
          return cls == DiffView
        end,
        panel = {
          is_focused = function()
            return false
          end,
        },
        cur_entry = { layout = layout, path = "f.txt", absolute_path = "/tmp/f.txt" },
        cur_layout = layout,
      }

      stub(lib, "get_current_view", function()
        return fake_view
      end)

      await(actions.conflict_choose_side("base")())

      assert.is_false(prompted)
      assert.is_true(#errors > 0)
      assert.matches("empty tree", errors[1])
    end)
  )

  it(
    "base VCSAdapter:accept_delete warns and returns false for unsupported adapters",
    helpers.async_test(function()
      local adapter = setmetatable({ config_key = "hg" }, { __index = VCSAdapter })
      local ok, undo = await(adapter:accept_delete("foo.txt"))

      eq(false, ok)
      assert.is_nil(undo)
      assert.is_true(#warnings > 0)
      assert.matches("not supported", warnings[1])
    end)
  )

  it(
    "does not detach or null `main_win` if navigation replaced it while `accept_delete` was in flight",
    helpers.async_test(function()
      stub(vim.fn, "confirm", function()
        return 1
      end)
      stub(utils, "info", function() end)

      local deleted_buf = api.nvim_create_buf(true, false)
      local deleted_file_detached = false
      local deleted_file = {
        nulled = false,
        bufnr = deleted_buf,
        loaded = true,
        detach_buffer = function()
          deleted_file_detached = true
        end,
      }
      local other_file = { nulled = false, bufnr = nil, loaded = true }

      local win_detached = false
      local win_nulled = false
      local main_win = {
        file = deleted_file,
        is_valid = function()
          return true
        end,
        detach_file = function()
          win_detached = true
        end,
        open_null = function()
          win_nulled = true
        end,
      }

      local layout = {
        class = Diff4,
        instanceof = function(_, cls)
          return cls == Diff4
        end,
        a = { file = { nulled = false } },
        b = { file = deleted_file },
        c = { file = { nulled = true } },
        d = { file = { nulled = false } },
        get_main_win = function()
          return main_win
        end,
      }

      local deleted_entry = {
        layout = layout,
        path = "del.txt",
        absolute_path = "/tmp/del.txt",
        nulled_sides = { c = true },
      }
      local other_entry = { layout = layout, path = "other.txt", absolute_path = "/tmp/other.txt" }

      local fake_view
      local adapter = {
        accept_delete = async.wrap(function(_, _, _, cb)
          vim.schedule(function()
            -- Simulate user navigating to another entry while delete is in flight.
            fake_view.cur_entry = other_entry
            main_win.file = other_file
            cb(true, nil)
          end)
        end),
        has_staging = function()
          return false
        end,
      }

      fake_view = {
        class = DiffView,
        instanceof = function(_, cls)
          return cls == DiffView
        end,
        adapter = adapter,
        panel = {
          is_focused = function()
            return false
          end,
        },
        cur_entry = deleted_entry,
        cur_layout = layout,
      }

      stub(lib, "get_current_view", function()
        return fake_view
      end)

      await(actions.conflict_choose_side("theirs")())

      assert.is_false(win_detached, "must not detach newly displayed file from main_win")
      assert.is_false(win_nulled, "must not overwrite main_win with null buffer")
      assert.is_true(deleted_file_detached, "deleted entry's own file must still be detached")
      assert.is_false(api.nvim_buf_is_valid(deleted_buf), "deleted file's buffer must be removed")
    end)
  )

  it(
    "refuses deletion when a pane is nulled without verified `nulled_sides`",
    helpers.async_test(function()
      local prompted = false
      local delete_called = false
      stub(vim.fn, "confirm", function()
        prompted = true
        return 1
      end)

      local layout = {
        class = Diff4,
        instanceof = function(_, cls)
          return cls == Diff4
        end,
        a = { file = { nulled = false } },
        b = { file = { nulled = false } },
        c = { file = { nulled = true } },
        d = { file = { nulled = false } },
        get_main_win = function()
          return {
            file = { nulled = false },
            is_valid = function()
              return true
            end,
          }
        end,
      }
      local fake_view = {
        class = DiffView,
        instanceof = function(_, cls)
          return cls == DiffView
        end,
        adapter = {
          accept_delete = async.wrap(function(_, _, _, cb)
            delete_called = true
            cb(true)
          end),
        },
        panel = {
          is_focused = function()
            return false
          end,
        },
        cur_entry = {
          layout = layout,
          path = "uu.txt",
          absolute_path = "/tmp/uu.txt",
          nulled_sides = { a = false, c = false, d = false },
        },
        cur_layout = layout,
      }

      stub(lib, "get_current_view", function()
        return fake_view
      end)

      await(actions.conflict_choose_side("theirs")())

      assert.is_false(prompted)
      assert.is_false(delete_called)
      assert.is_true(#errors > 0)
      assert.matches("Cannot verify", errors[1])
    end)
  )

  it(
    "aborts deletion if the merged buffer changes while the confirm prompt is open",
    helpers.async_test(function()
      local buf = api.nvim_create_buf(true, false)
      api.nvim_buf_set_lines(buf, 0, -1, false, { "clean" })
      vim.bo[buf].modified = false

      local delete_called = false
      stub(vim.fn, "confirm", function()
        -- Simulate an edit landing while the confirm dialog is open.
        api.nvim_buf_set_lines(buf, 0, -1, false, { "edited during prompt" })
        return 1
      end)

      local layout = {
        class = Diff4,
        instanceof = function(_, cls)
          return cls == Diff4
        end,
        a = { file = { nulled = false } },
        b = { file = { nulled = false, bufnr = buf } },
        c = { file = { nulled = true } },
        d = { file = { nulled = false } },
        get_main_win = function()
          return {
            file = { nulled = false, bufnr = buf },
            is_valid = function()
              return true
            end,
          }
        end,
      }
      local fake_view = {
        class = DiffView,
        instanceof = function(_, cls)
          return cls == DiffView
        end,
        adapter = {
          accept_delete = async.wrap(function(_, _, _, cb)
            delete_called = true
            cb(true)
          end),
        },
        panel = {
          is_focused = function()
            return false
          end,
        },
        cur_entry = {
          layout = layout,
          path = "f.txt",
          absolute_path = "/tmp/f.txt",
          nulled_sides = { c = true },
        },
        cur_layout = layout,
      }

      stub(lib, "get_current_view", function()
        return fake_view
      end)

      await(actions.conflict_choose_side("theirs")())

      assert.is_false(delete_called)
      assert.is_true(api.nvim_buf_is_valid(buf))
      assert.is_true(#errors > 0)
      assert.matches("changed during confirmation", errors[1])

      api.nvim_buf_delete(buf, { force = true })
    end)
  )
end)
