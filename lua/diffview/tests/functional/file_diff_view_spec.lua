local helpers = require("diffview.tests.helpers")
local lib = require("diffview.lib")
local Diff2Hor = require("diffview.scene.layouts.diff_2_hor").Diff2Hor
local NullAdapter = require("diffview.vcs.adapters.null").NullAdapter
local NullRev = require("diffview.vcs.adapters.null.rev").NullRev
local FileDiffView = require("diffview.scene.views.diff.file_diff_view").FileDiffView
local RevType = require("diffview.vcs.rev").RevType

local eq = helpers.eq

-- Create a temporary file with the given content and return its path.
local function tmpfile(content)
  local path = vim.fn.tempname()
  local f = io.open(path, "w")
  f:write(content)
  f:close()
  return path
end

describe("diffview.scene.views.diff.file_diff_view", function()
  describe("FileDiffView constructor", function()
    local left_path, right_path

    before_each(function()
      left_path = tmpfile("left content\n")
      right_path = tmpfile("right content\n")
    end)

    after_each(function()
      os.remove(left_path)
      os.remove(right_path)
    end)

    it("creates a valid view with two file paths", function()
      local adapter = NullAdapter.create({ toplevel = "/tmp" })
      local view = FileDiffView({
        adapter = adapter,
        left_path = left_path,
        right_path = right_path,
      })

      assert.True(view:is_valid())
      eq(left_path, view.left_path)
      eq(right_path, view.right_path)
    end)

    it("populates files with a single working entry", function()
      local adapter = NullAdapter.create({ toplevel = "/tmp" })
      local view = FileDiffView({
        adapter = adapter,
        left_path = left_path,
        right_path = right_path,
      })

      eq(1, view.files:len())
      eq(1, #view.files.working)
      eq(0, #view.files.staged)
      eq(0, #view.files.conflicting)
    end)

    it("sets the entry path and oldpath correctly", function()
      local adapter = NullAdapter.create({ toplevel = "/tmp" })
      local view = FileDiffView({
        adapter = adapter,
        left_path = left_path,
        right_path = right_path,
      })

      local entry = view.files.working[1]
      eq(right_path, entry.path)
      eq(left_path, entry.oldpath)
    end)

    it("uses LOCAL revs for both sides", function()
      local adapter = NullAdapter.create({ toplevel = "/tmp" })
      local view = FileDiffView({
        adapter = adapter,
        left_path = left_path,
        right_path = right_path,
      })

      local entry = view.files.working[1]
      eq(RevType.LOCAL, entry.revs.a.type)
      eq(RevType.LOCAL, entry.revs.b.type)
    end)

    it("defaults to Diff2Hor layout", function()
      local adapter = NullAdapter.create({ toplevel = "/tmp" })
      local view = FileDiffView({
        adapter = adapter,
        left_path = left_path,
        right_path = right_path,
      })

      local entry = view.files.working[1]
      assert.True(entry.layout:instanceof(Diff2Hor))
    end)

    it("uses a NullAdapter", function()
      local adapter = NullAdapter.create({ toplevel = "/tmp" })
      local view = FileDiffView({
        adapter = adapter,
        left_path = left_path,
        right_path = right_path,
      })

      assert.True(view.adapter:instanceof(NullAdapter))
    end)
  end)

  describe("lib.diffview_diff_files", function()
    it("returns nil when not given exactly two args", function()
      local view = lib.diffview_diff_files({})
      assert.is_nil(view)

      view = lib.diffview_diff_files({ "one_file" })
      assert.is_nil(view)

      view = lib.diffview_diff_files({ "a", "b", "c" })
      assert.is_nil(view)
    end)

    it("returns nil when a file does not exist", function()
      local existing = tmpfile("content\n")
      local view = lib.diffview_diff_files({ existing, "/nonexistent/file" })
      assert.is_nil(view)
      os.remove(existing)
    end)

    it("creates a valid FileDiffView for two existing files", function()
      local left = tmpfile("left\n")
      local right = tmpfile("right\n")

      local view = lib.diffview_diff_files({ left, right })
      assert.is_not_nil(view)
      assert.True(view:is_valid())
      eq(1, view.files:len())

      -- Clean up the view from lib.views.
      for i, v in ipairs(lib.views) do
        if v == view then
          table.remove(lib.views, i)
          break
        end
      end

      os.remove(left)
      os.remove(right)
    end)

    it(
      "parses --scratch-guard[=auto|true|false] and leaves real project files unguarded by default",
      helpers.async_test(function()
        local async = require("diffview.async")
        local proj = vim.uv.cwd()
          .. "/.tests-file-diff-view-"
          .. vim.fn.getpid()
          .. "-"
          .. math.random(1e9)
        vim.fn.mkdir(proj, "p")
        local a_path = proj .. "/a.txt"
        local b_path = proj .. "/b.txt"
        vim.fn.writefile({ "local a = 1" }, a_path)
        vim.fn.writefile({ "local b = 2" }, b_path)

        local function dispose(view)
          for i, v in ipairs(lib.views) do
            if v == view then
              table.remove(lib.views, i)
              break
            end
          end
        end

        local function lsp_guard_count(bufnr)
          local ok, aus = pcall(vim.api.nvim_get_autocmds, {
            group = "diffview_lsp_guard",
            event = "LspAttach",
            buffer = bufnr,
          })
          return ok and #aus or 0
        end

        local created_bufs = {}
        local ok, err = pcall(function()
          -- Default ("auto"): real project files must NOT be guarded.
          local v_auto = lib.diffview_diff_files({ a_path, b_path })
          assert.is_not_nil(v_auto)
          assert.is_nil(v_auto.adapter.scratch_guard)
          local e_auto = v_auto.files.working[1]
          e_auto:set_active(true)
          local ba = async.await(e_auto.layout.a.file:create_buffer())
          local bb = async.await(e_auto.layout.b.file:create_buffer())
          table.insert(created_bufs, ba)
          table.insert(created_bufs, bb)
          assert.is_nil(vim.b[ba].autoformat)
          assert.is_nil(vim.b[bb].autoformat)
          assert.equals(0, lsp_guard_count(ba))
          assert.equals(0, lsp_guard_count(bb))
          dispose(v_auto)

          -- Explicit `--scratch-guard`: forces guard on real project files.
          local v_forced = lib.diffview_diff_files({ "--scratch-guard", "--", a_path, b_path })
          assert.is_not_nil(v_forced)
          assert.is_true(v_forced.adapter.scratch_guard)
          local e_forced = v_forced.files.working[1]
          e_forced:set_active(true)
          local ba2 = async.await(e_forced.layout.a.file:create_buffer())
          local bb2 = async.await(e_forced.layout.b.file:create_buffer())
          assert.is_false(vim.b[ba2].autoformat)
          assert.is_false(vim.b[bb2].autoformat)
          assert.equals(1, lsp_guard_count(ba2))
          assert.equals(1, lsp_guard_count(bb2))

          -- Closing the guarded view releases the LOCAL guard so reopening
          -- with `--scratch-guard=false` restores normal buffer behaviour.
          e_forced:destroy()
          dispose(v_forced)
          assert.is_nil(vim.b[ba2].autoformat)
          assert.is_nil(vim.b[bb2].autoformat)
          assert.equals(0, lsp_guard_count(ba2))
          assert.equals(0, lsp_guard_count(bb2))

          local v_disabled =
            lib.diffview_diff_files({ "--scratch-guard=false", "--", a_path, b_path })
          assert.is_not_nil(v_disabled)
          assert.is_false(v_disabled.adapter.scratch_guard)
          local e_disabled = v_disabled.files.working[1]
          e_disabled:set_active(true)
          local ba3 = async.await(e_disabled.layout.a.file:create_buffer())
          local bb3 = async.await(e_disabled.layout.b.file:create_buffer())
          assert.equals(ba2, ba3)
          assert.equals(bb2, bb3)
          assert.is_nil(vim.b[ba3].autoformat)
          assert.is_nil(vim.b[bb3].autoformat)
          assert.equals(0, lsp_guard_count(ba3))
          assert.equals(0, lsp_guard_count(bb3))

          local detached = false
          local orig_detach = vim.lsp.buf_detach_client
          vim.lsp.buf_detach_client = function()
            detached = true
          end
          vim.api.nvim_exec_autocmds("LspAttach", {
            buffer = ba3,
            data = { client_id = 77 },
          })
          vim.wait(50, function()
            return detached
          end, 10)
          vim.lsp.buf_detach_client = orig_detach
          assert.is_false(detached)

          e_disabled:destroy()
          dispose(v_disabled)
        end)

        for _, bufnr in ipairs(created_bufs) do
          if vim.api.nvim_buf_is_valid(bufnr) then
            pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
          end
        end
        vim.fn.delete(proj, "rf")
        assert.is_true(ok, tostring(err))
      end)
    )

    it("completes --scratch-guard for non-VCS commands", function()
      local diffview = require("diffview")
      for _, cmd in ipairs({ "DiffviewDiffFiles", "DiffviewMergeFiles", "DiffviewDiffDirs" }) do
        local line = cmd .. " --scr"
        local cands = diffview.completion("--scr", line, #line)
        assert.is_table(cands)
        assert.is_true(vim.tbl_contains(cands, "--scratch-guard"))

        local eq_line = cmd .. " --scratch-guard="
        local val_cands = diffview.completion("--scratch-guard=", eq_line, #eq_line)
        assert.is_table(val_cands)
        assert.is_true(vim.tbl_contains(val_cands, "--scratch-guard=auto"))
        assert.is_true(vim.tbl_contains(val_cands, "--scratch-guard=true"))
        assert.is_true(vim.tbl_contains(val_cands, "--scratch-guard=false"))
      end
    end)
  end)

  describe("FileDiffView:update_files", function()
    it("is a no-op", function()
      local left = tmpfile("a\n")
      local right = tmpfile("b\n")
      local adapter = NullAdapter.create({ toplevel = "/tmp" })
      local view = FileDiffView({
        adapter = adapter,
        left_path = left,
        right_path = right,
      })

      -- Calling update_files should not error and should not change the file list.
      assert.has_no.errors(function()
        view:update_files()
      end)
      eq(1, view.files:len())

      os.remove(left)
      os.remove(right)
    end)
  end)
end)
