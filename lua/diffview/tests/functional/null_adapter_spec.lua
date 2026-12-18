local config = require("diffview.config")
local helpers = require("diffview.tests.helpers")
local NullAdapter = require("diffview.vcs.adapters.null").NullAdapter
local NullRev = require("diffview.vcs.adapters.null.rev").NullRev
local RevType = require("diffview.vcs.rev").RevType

local eq = helpers.eq

---Create a unique directory outside the OS temp dir (inside cwd) for testing
---non-scratch paths.
---@return string
local function make_project_tmpdir()
  local dir = vim.uv.cwd() .. "/.tests-scratch-guard-" .. vim.fn.getpid() .. "-" .. math.random(1e9)
  vim.fn.mkdir(dir, "p")
  return dir
end

describe("diffview.vcs.adapters.null", function()
  describe("NullAdapter", function()
    local adapter

    before_each(function()
      adapter = NullAdapter.create({ toplevel = "/tmp/test" })
    end)

    it("sets ctx fields from toplevel", function()
      eq("/tmp/test", adapter.ctx.toplevel)
      eq("/tmp/test", adapter.ctx.dir)
      eq({}, adapter.ctx.path_args)
    end)

    it("is_binary always returns false", function()
      local rev = NullRev(RevType.LOCAL)
      assert.False(adapter:is_binary("any/file.txt", rev))
    end)

    it("head_rev returns nil", function()
      assert.is_nil(adapter:head_rev())
    end)

    it("file_blob_hash returns nil", function()
      assert.is_nil(adapter:file_blob_hash("any/file.txt"))
      assert.is_nil(adapter:file_blob_hash("any/file.txt", ":0"))
    end)

    it("get_command returns a no-op binary", function()
      local cmd = adapter:get_command()
      assert.is_table(cmd)
      assert.True(#cmd >= 1)
    end)

    it("rev_to_pretty_string returns nil", function()
      local left = NullRev(RevType.LOCAL)
      local right = NullRev(RevType.LOCAL)
      assert.is_nil(adapter:rev_to_pretty_string(left, right))
    end)

    it("rev_to_args returns empty table", function()
      local left = NullRev(RevType.LOCAL)
      local right = NullRev(RevType.LOCAL)
      eq({}, adapter:rev_to_args(left, right))
    end)

    it("get_merge_context returns nil", function()
      assert.is_nil(adapter:get_merge_context())
    end)

    it("show_untracked returns false", function()
      assert.False(adapter:show_untracked())
    end)

    it("stage_index_file returns false", function()
      assert.False(adapter:stage_index_file({}))
    end)

    it("add_files returns false", function()
      assert.False(adapter:add_files({ "file.txt" }))
    end)

    it("reset_files returns false", function()
      assert.False(adapter:reset_files({ "file.txt" }))
    end)

    it("force_entry_refresh_on_noop returns false", function()
      local left = NullRev(RevType.LOCAL)
      local right = NullRev(RevType.LOCAL)
      assert.False(adapter:force_entry_refresh_on_noop(left, right))
    end)

    it("rev_candidates returns empty table", function()
      eq({}, adapter:rev_candidates(""))
    end)

    it("get_show_args returns empty table", function()
      eq({}, adapter:get_show_args("file.txt", NullRev(RevType.LOCAL)))
    end)

    it("get_log_args returns empty table", function()
      eq({}, adapter:get_log_args({}))
    end)

    it("bootstrap succeeds", function()
      NullAdapter.run_bootstrap()
      assert.True(NullAdapter.bootstrap.done)
      assert.True(NullAdapter.bootstrap.ok)
    end)

    describe("is_scratch_path", function()
      local cleanup_dirs = {}

      after_each(function()
        for _, d in ipairs(cleanup_dirs) do
          vim.fn.delete(d, "rf")
        end
        cleanup_dirs = {}
      end)

      it("returns true for files inside the OS temp dir", function()
        local scratch = vim.fn.tempname()
        vim.fn.mkdir(scratch, "p")
        table.insert(cleanup_dirs, scratch)
        local file_path = scratch .. "/foo.lua"
        vim.fn.writefile({ "local x = 1" }, file_path)

        assert.is_true(NullAdapter.is_scratch_path(file_path))
      end)

      it("returns true for non-existent leaf files inside the OS temp dir", function()
        local scratch = vim.fn.tempname()
        vim.fn.mkdir(scratch, "p")
        table.insert(cleanup_dirs, scratch)

        assert.is_true(NullAdapter.is_scratch_path(scratch .. "/missing/sub/new.lua"))
      end)

      it("returns false for real project files outside the OS temp dir", function()
        local proj = make_project_tmpdir()
        table.insert(cleanup_dirs, proj)
        local file_path = proj .. "/real.lua"
        vim.fn.writefile({ "local x = 1" }, file_path)

        assert.is_false(NullAdapter.is_scratch_path(file_path))
      end)

      it("enforces a path-separator boundary so <tmpdir>-project does not match", function()
        local base = make_project_tmpdir()
        table.insert(cleanup_dirs, base)
        local fake_tmp = base .. "/tmp"
        local sibling = base .. "/tmp-project"
        vim.fn.mkdir(fake_tmp, "p")
        vim.fn.mkdir(sibling, "p")
        local inside_file = fake_tmp .. "/a.lua"
        local sibling_file = sibling .. "/a.lua"
        vim.fn.writefile({ "a" }, inside_file)
        vim.fn.writefile({ "b" }, sibling_file)

        local orig_os_tmpdir = vim.uv.os_tmpdir
        vim.uv.os_tmpdir = function()
          return fake_tmp
        end
        local ok, err = pcall(function()
          assert.is_true(NullAdapter.is_scratch_path(inside_file))
          assert.is_false(NullAdapter.is_scratch_path(sibling_file))
        end)
        vim.uv.os_tmpdir = orig_os_tmpdir
        assert.is_true(ok, tostring(err))
      end)

      it("canonicalises symlinked temp roots and paths via fs_realpath", function()
        local base = make_project_tmpdir()
        table.insert(cleanup_dirs, base)
        local real_tmp = base .. "/private_tmp"
        local link_tmp = base .. "/link_tmp"
        local real_proj = base .. "/real_proj"
        vim.fn.mkdir(real_tmp, "p")
        vim.fn.mkdir(real_proj, "p")
        vim.uv.fs_symlink(real_tmp, link_tmp)

        local scratch_file = real_tmp .. "/jj-diff/a.lua"
        vim.fn.mkdir(real_tmp .. "/jj-diff", "p")
        vim.fn.writefile({ "x" }, scratch_file)

        -- Symlink inside temp dir pointing to a real project file outside temp.
        local proj_file = real_proj .. "/real.lua"
        vim.fn.writefile({ "y" }, proj_file)
        local link_to_proj = real_tmp .. "/link_to_real.lua"
        vim.uv.fs_symlink(proj_file, link_to_proj)

        local orig_os_tmpdir = vim.uv.os_tmpdir
        vim.uv.os_tmpdir = function()
          return link_tmp
        end
        local ok, err = pcall(function()
          -- Temp root is symlinked, file is addressed via real path (and vice versa).
          assert.is_true(NullAdapter.is_scratch_path(scratch_file))
          assert.is_true(NullAdapter.is_scratch_path(link_tmp .. "/jj-diff/a.lua"))
          -- Non-existent leaf under symlinked temp root.
          assert.is_true(NullAdapter.is_scratch_path(link_tmp .. "/jj-diff/missing.lua"))
          -- Symlink inside temp dir whose target is a real project file outside temp.
          assert.is_false(NullAdapter.is_scratch_path(link_to_proj))
        end)
        vim.uv.os_tmpdir = orig_os_tmpdir
        assert.is_true(ok, tostring(err))
      end)

      it("ignores a filesystem root returned by os_tmpdir", function()
        local proj = make_project_tmpdir()
        table.insert(cleanup_dirs, proj)
        local proj_file = proj .. "/real.lua"
        vim.fn.writefile({ "z" }, proj_file)

        local orig_os_tmpdir = vim.uv.os_tmpdir
        vim.uv.os_tmpdir = function()
          return "/"
        end
        local ok, err = pcall(function()
          assert.is_false(NullAdapter.is_scratch_path(proj_file))
        end)
        vim.uv.os_tmpdir = orig_os_tmpdir
        assert.is_true(ok, tostring(err))
      end)
    end)

    describe("should_guard_local_buffer", function()
      local original_config
      local cleanup_dirs = {}

      before_each(function()
        original_config = vim.deepcopy(config.get_config())
      end)

      after_each(function()
        config.setup(original_config)
        for _, d in ipairs(cleanup_dirs) do
          vim.fn.delete(d, "rf")
        end
        cleanup_dirs = {}
      end)

      it("respects explicit true, false, and 'auto' on the adapter", function()
        local scratch = vim.fn.tempname()
        vim.fn.mkdir(scratch, "p")
        table.insert(cleanup_dirs, scratch)
        local scratch_file = scratch .. "/s.lua"
        vim.fn.writefile({ "a" }, scratch_file)

        local proj = make_project_tmpdir()
        table.insert(cleanup_dirs, proj)
        local proj_file = proj .. "/p.lua"
        vim.fn.writefile({ "b" }, proj_file)

        local a_auto = NullAdapter.create({ toplevel = proj, scratch_guard = "auto" })
        assert.is_true(a_auto:should_guard_local_buffer(scratch_file))
        assert.is_false(a_auto:should_guard_local_buffer(proj_file))

        local a_true = NullAdapter.create({ toplevel = proj, scratch_guard = true })
        assert.is_true(a_true:should_guard_local_buffer(scratch_file))
        assert.is_true(a_true:should_guard_local_buffer(proj_file))

        local a_false = NullAdapter.create({ toplevel = proj, scratch_guard = false })
        assert.is_false(a_false:should_guard_local_buffer(scratch_file))
        assert.is_false(a_false:should_guard_local_buffer(proj_file))
      end)

      it("falls back to config view.scratch_guard when adapter scratch_guard is nil", function()
        local scratch = vim.fn.tempname()
        vim.fn.mkdir(scratch, "p")
        table.insert(cleanup_dirs, scratch)
        local scratch_file = scratch .. "/s.lua"
        vim.fn.writefile({ "a" }, scratch_file)

        local proj = make_project_tmpdir()
        table.insert(cleanup_dirs, proj)
        local proj_file = proj .. "/p.lua"
        vim.fn.writefile({ "b" }, proj_file)

        local a = NullAdapter.create({ toplevel = proj })

        config.setup({ view = { scratch_guard = "auto" } })
        assert.is_true(a:should_guard_local_buffer(scratch_file))
        assert.is_false(a:should_guard_local_buffer(proj_file))

        config.setup({ view = { scratch_guard = true } })
        assert.is_true(a:should_guard_local_buffer(proj_file))

        config.setup({ view = { scratch_guard = false } })
        assert.is_false(a:should_guard_local_buffer(scratch_file))
      end)
    end)
  end)

  describe("NullRev", function()
    it("creates a LOCAL rev", function()
      local rev = NullRev(RevType.LOCAL)
      eq(RevType.LOCAL, rev.type)
      assert.False(rev.track_head)
    end)

    it("to_range returns nil", function()
      local rev = NullRev(RevType.LOCAL)
      assert.is_nil(NullRev.to_range(rev))
    end)

    it("from_name returns nil", function()
      assert.is_nil(NullRev.from_name("HEAD"))
    end)

    it("earliest_commit returns nil", function()
      assert.is_nil(NullRev.earliest_commit({}))
    end)

    it("new_null_tree returns a LOCAL rev", function()
      local rev = NullRev.new_null_tree()
      eq(RevType.LOCAL, rev.type)
    end)

    it("is_head returns false", function()
      local rev = NullRev(RevType.LOCAL)
      assert.False(rev:is_head({}))
    end)

    it("object_name returns LOCAL for LOCAL type", function()
      local rev = NullRev(RevType.LOCAL)
      eq("LOCAL", rev:object_name())
    end)

    it("__tostring returns LOCAL for LOCAL type", function()
      local rev = NullRev(RevType.LOCAL)
      eq("LOCAL", tostring(rev))
    end)
  end)
end)
