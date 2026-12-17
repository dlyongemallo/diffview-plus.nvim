local api = vim.api

describe("diffview.scene.view", function()
  local view_mod = require("diffview.scene.view")
  local View = view_mod.View
  local EventEmitter = require("diffview.events").EventEmitter
  local config = require("diffview.config")
  -- `vim.opt.diffopt:get()` changed shape in Neovim 0.13 (array of entries
  -- to a parsed map keyed by flag name) and `vim.opt.diffopt:remove(x)`
  -- with a single string became a no-op on the same version. Funnel reads
  -- through the raw-string split and removals through the helper so
  -- assertions stay version-stable across the CI matrix.
  local get_diffopt_list = view_mod._test.get_diffopt_list
  local remove_diffopt_entries = view_mod._test.remove_diffopt_entries

  local orig_emitter

  before_each(function()
    orig_emitter = DiffviewGlobal.emitter
    DiffviewGlobal.emitter = EventEmitter()
  end)

  after_each(function()
    DiffviewGlobal.emitter = orig_emitter
  end)

  describe("View:close()", function()
    -- Regression: closing a view whose tabpage contains a modified buffer
    -- must not error. `tabclose` raises E445 in this case, so the code
    -- falls back to `tabclose!`.
    it("closes a tabpage that contains a modified buffer", function()
      local view = View({ default_layout = {} })

      vim.cmd("tabnew")
      view.tabpage = api.nvim_get_current_tabpage()

      -- Create a scratch buffer only in this tabpage, mark it as modified,
      -- and display it in a non-current window. This is the exact E445
      -- trigger: modified buffer, only in this tab, in an "other" window.
      vim.cmd("split")
      local buf = api.nvim_create_buf(true, true)
      api.nvim_buf_set_lines(buf, 0, -1, false, { "unsaved change" })
      vim.bo[buf].modified = true
      api.nvim_win_set_buf(0, buf)
      vim.cmd("wincmd j")

      view:close()

      assert.is_false(api.nvim_tabpage_is_valid(view.tabpage))
      -- The modified buffer should still be in the buffer list (no data loss).
      assert.is_true(api.nvim_buf_is_valid(buf))

      api.nvim_buf_delete(buf, { force = true })
    end)

    it("closes a tabpage with only unmodified buffers", function()
      local view = View({ default_layout = {} })

      vim.cmd("tabnew")
      view.tabpage = api.nvim_get_current_tabpage()

      view:close()

      assert.is_false(api.nvim_tabpage_is_valid(view.tabpage))
    end)

    -- When the view's tabpage is the only one, close should create a new
    -- tabpage first (to avoid closing Neovim) and then close the original.
    it("creates a replacement tabpage when closing the last one", function()
      local view = View({ default_layout = {} })

      while #api.nvim_list_tabpages() > 1 do
        vim.cmd("tabclose")
      end

      view.tabpage = api.nvim_get_current_tabpage()

      view:close()

      assert.is_true(#api.nvim_list_tabpages() >= 1)
      assert.is_false(api.nvim_tabpage_is_valid(view.tabpage))
    end)
  end)

  -- Regression: `vim.opt.diffopt:get()` changed shape in Neovim 0.13 (array
  -- to a flag-keyed map). Pin `get_diffopt_list` to the array shape so a
  -- future refactor can't silently regress every downstream reader.
  describe("get_diffopt_list helper", function()
    local orig_diffopt

    before_each(function()
      orig_diffopt = vim.deepcopy(get_diffopt_list())
    end)

    after_each(function()
      vim.opt.diffopt = vim.deepcopy(orig_diffopt)
    end)

    it("returns 'diffopt' as the raw array of comma-separated entries", function()
      vim.opt.diffopt = { "internal", "filler", "linematch:30", "algorithm:patience" }
      assert.are.same(
        { "internal", "filler", "linematch:30", "algorithm:patience" },
        get_diffopt_list()
      )
    end)
  end)

  -- Regression: saved diffopt must be per-view so multiple views don't
  -- clobber each other's saved state.
  describe("per-view diffopt", function()
    local orig_config
    local orig_diffopt

    before_each(function()
      orig_config = vim.deepcopy(config.get_config())
      orig_diffopt = vim.deepcopy(get_diffopt_list())
      config.setup({ diffopt = { algorithm = "patience" } })
    end)

    after_each(function()
      config.setup(orig_config)
      vim.opt.diffopt = vim.deepcopy(orig_diffopt)
    end)

    it("stores saved diffopt independently per view", function()
      local view_a = View({ default_layout = {} })
      local view_b = View({ default_layout = {} })

      local baseline = get_diffopt_list()

      -- Simulate view A entering its tab.
      view_mod._test.apply_diffopt(view_a)
      assert.is_not_nil(view_a._saved_diffopt)
      assert.is_nil(view_b._saved_diffopt)

      -- Simulate switching: A leaves, B enters.
      view_mod._test.restore_diffopt(view_a)
      view_mod._test.apply_diffopt(view_b)
      assert.is_nil(view_a._saved_diffopt)
      assert.is_not_nil(view_b._saved_diffopt)

      -- Closing view A must not wipe view B's saved state.
      view_mod._test.restore_diffopt(view_a) -- no-op: A has no saved state
      assert.is_not_nil(view_b._saved_diffopt)

      -- View B can still restore cleanly.
      view_mod._test.restore_diffopt(view_b)
      assert.are.same(baseline, get_diffopt_list())
    end)

    it("preserves mid-session manual diffopt edits to unrelated flags on restore", function()
      vim.opt.diffopt = { "internal", "filler", "closeoff" }
      config.setup({ diffopt = { algorithm = "histogram", linematch = 60 } })

      local view = View({ default_layout = {} })
      view_mod._test.apply_diffopt(view)

      -- User toggles unrelated flags mid-session (e.g., `:set diffopt+=iwhite`).
      vim.opt.diffopt:append("iwhite")
      remove_diffopt_entries("filler")

      view_mod._test.restore_diffopt(view)
      local opts = get_diffopt_list()
      assert.is_false(vim.tbl_contains(opts, "algorithm:histogram"))
      assert.is_false(vim.tbl_contains(opts, "linematch:60"))
      assert.is_true(vim.tbl_contains(opts, "iwhite"))
      assert.is_false(vim.tbl_contains(opts, "filler"))
    end)

    it("respects mid-session manual overrides of configured keys on restore", function()
      vim.opt.diffopt = { "internal", "filler", "closeoff", "linematch:30" }
      config.setup({ diffopt = { algorithm = "histogram", linematch = 60 } })

      local view = View({ default_layout = {} })
      view_mod._test.apply_diffopt(view)

      -- User manually changes `algorithm` mid-session, leaving `linematch` untouched.
      remove_diffopt_entries("algorithm:histogram")
      vim.opt.diffopt:append("algorithm:patience")

      view_mod._test.restore_diffopt(view)
      local opts = get_diffopt_list()
      assert.is_true(vim.tbl_contains(opts, "algorithm:patience"))
      assert.is_false(vim.tbl_contains(opts, "algorithm:histogram"))
      assert.is_true(vim.tbl_contains(opts, "linematch:30"))
      assert.is_false(vim.tbl_contains(opts, "linematch:60"))
    end)

    it("removes temporary prefix overrides when user appends manual alternatives", function()
      vim.opt.diffopt = { "internal", "filler", "closeoff", "linematch:30" }
      config.setup({
        diffopt = { algorithm = "histogram", context = 3, linematch = 60 },
      })

      local view = View({ default_layout = {} })
      view_mod._test.apply_diffopt(view)

      -- User appends alternatives without first removing Diffview's entries
      -- (e.g., `:set diffopt+=algorithm:patience`).
      vim.opt.diffopt:append({ "algorithm:patience", "context:5", "linematch:80" })

      view_mod._test.restore_diffopt(view)
      local opts = get_diffopt_list()
      assert.is_true(vim.tbl_contains(opts, "algorithm:patience"))
      assert.is_false(vim.tbl_contains(opts, "algorithm:histogram"))
      assert.is_true(vim.tbl_contains(opts, "context:5"))
      assert.is_false(vim.tbl_contains(opts, "context:3"))
      assert.is_true(vim.tbl_contains(opts, "linematch:80"))
      assert.is_false(vim.tbl_contains(opts, "linematch:60"))
      assert.is_false(vim.tbl_contains(opts, "linematch:30"))

      -- Removing the manual entries afterward must not expose leaked Diffview overrides.
      remove_diffopt_entries({ "algorithm:patience", "context:5", "linematch:80" })
      opts = get_diffopt_list()
      assert.is_false(vim.tbl_contains(opts, "algorithm:histogram"))
      assert.is_false(vim.tbl_contains(opts, "context:3"))
      assert.is_false(vim.tbl_contains(opts, "linematch:60"))
    end)

    it("restores all duplicate baseline prefix entries after an unrelated edit", function()
      vim.opt.diffopt = { "internal", "filler", "context:3", "context:9" }
      config.setup({ diffopt = { context = 60 } })

      local view = View({ default_layout = {} })
      view_mod._test.apply_diffopt(view)

      vim.opt.diffopt:append("icase")

      view_mod._test.restore_diffopt(view)
      local opts = get_diffopt_list()
      assert.is_false(vim.tbl_contains(opts, "context:60"))
      assert.is_true(vim.tbl_contains(opts, "icase"))

      local context_entries = vim.tbl_filter(function(v)
        return v:match("^context:") ~= nil
      end, opts)
      assert.are.same({ "context:3", "context:9" }, context_entries)
    end)

    it("preserves mid-session edits even across repeated apply_diffopt calls", function()
      vim.opt.diffopt = { "internal", "filler", "closeoff" }
      config.setup({ diffopt = { algorithm = "histogram" } })

      local view = View({ default_layout = {} })
      view_mod._test.apply_diffopt(view)
      vim.opt.diffopt:append("icase")
      view_mod._test.apply_diffopt(view)

      view_mod._test.restore_diffopt(view)
      local opts = get_diffopt_list()
      assert.is_false(vim.tbl_contains(opts, "algorithm:histogram"))
      assert.is_true(vim.tbl_contains(opts, "icase"))
    end)

    it("preserves manual edits to configured keys across repeated apply_diffopt calls", function()
      vim.opt.diffopt = { "internal", "filler", "closeoff", "linematch:30" }
      config.setup({
        diffopt = { algorithm = "histogram", context = 3, linematch = 60, iwhite = true },
      })

      local view = View({ default_layout = {} })
      view_mod._test.apply_diffopt(view)

      -- Replace `algorithm`, append an alternative `context`, and remove `iwhite`,
      -- leaving `linematch` untouched.
      remove_diffopt_entries({ "algorithm:histogram", "iwhite" })
      vim.opt.diffopt:append({ "algorithm:patience", "context:5" })

      -- Reapplying on the same view must not overwrite the user's manual edits.
      view_mod._test.apply_diffopt(view)
      local opts = get_diffopt_list()
      assert.is_true(vim.tbl_contains(opts, "algorithm:patience"))
      assert.is_false(vim.tbl_contains(opts, "algorithm:histogram"))
      assert.is_true(vim.tbl_contains(opts, "context:5"))
      assert.is_false(vim.tbl_contains(opts, "iwhite"))
      assert.is_true(vim.tbl_contains(opts, "linematch:60"))

      -- Restoring preserves the manual edits and restores untouched keys.
      view_mod._test.restore_diffopt(view)
      opts = get_diffopt_list()
      assert.is_true(vim.tbl_contains(opts, "algorithm:patience"))
      assert.is_false(vim.tbl_contains(opts, "algorithm:histogram"))
      assert.is_true(vim.tbl_contains(opts, "context:5"))
      assert.is_false(vim.tbl_contains(opts, "context:3"))
      assert.is_false(vim.tbl_contains(opts, "iwhite"))
      assert.is_true(vim.tbl_contains(opts, "linematch:30"))
      assert.is_false(vim.tbl_contains(opts, "linematch:60"))
    end)
  end)

  describe("diffopt linematch override", function()
    local orig_config
    local orig_diffopt

    before_each(function()
      orig_config = vim.deepcopy(config.get_config())
      orig_diffopt = vim.deepcopy(get_diffopt_list())
    end)

    after_each(function()
      config.setup(orig_config)
      vim.opt.diffopt = vim.deepcopy(orig_diffopt)
    end)

    local function find_linematch(opts)
      for _, v in ipairs(opts) do
        local n = v:match("^linematch:(%d+)$")
        if n then
          return tonumber(n)
        end
      end
      return nil
    end

    it("applies linematch:N when configured", function()
      remove_diffopt_entries(vim.tbl_filter(function(v)
        return v:match("^linematch:")
      end, get_diffopt_list()))
      config.setup({ diffopt = { linematch = 60 } })

      local view = View({ default_layout = {} })
      view_mod._test.apply_diffopt(view)

      assert.are.equal(60, find_linematch(get_diffopt_list()))

      view_mod._test.restore_diffopt(view)
      assert.is_nil(find_linematch(get_diffopt_list()))
    end)

    it("replaces an existing linematch:N entry", function()
      remove_diffopt_entries(vim.tbl_filter(function(v)
        return v:match("^linematch:")
      end, get_diffopt_list()))
      vim.opt.diffopt:append({ "linematch:30" })
      config.setup({ diffopt = { linematch = 60 } })

      local view = View({ default_layout = {} })
      view_mod._test.apply_diffopt(view)

      -- Only the configured value should remain (no duplicate).
      local matches = vim.tbl_filter(function(v)
        return v:match("^linematch:")
      end, get_diffopt_list())
      assert.are.equal(1, #matches)
      assert.are.equal(60, find_linematch(get_diffopt_list()))

      -- Restoring brings back the pre-view value.
      view_mod._test.restore_diffopt(view)
      assert.are.equal(30, find_linematch(get_diffopt_list()))
    end)

    it("leaves linematch untouched when not configured", function()
      remove_diffopt_entries(vim.tbl_filter(function(v)
        return v:match("^linematch:")
      end, get_diffopt_list()))
      vim.opt.diffopt:append({ "linematch:45" })
      config.setup({ diffopt = { algorithm = "patience" } })

      local view = View({ default_layout = {} })
      view_mod._test.apply_diffopt(view)

      assert.are.equal(45, find_linematch(get_diffopt_list()))

      view_mod._test.restore_diffopt(view)
      assert.are.equal(45, find_linematch(get_diffopt_list()))
    end)
  end)

  -- Regression: configuring a boolean flag whose name is a prefix of another
  -- (e.g. `iwhite` vs `iwhiteall`/`iwhiteeol`) must not remove the longer
  -- flags from diffopt.
  describe("diffopt boolean flag override", function()
    local orig_config
    local orig_diffopt

    before_each(function()
      orig_config = vim.deepcopy(config.get_config())
      orig_diffopt = vim.deepcopy(get_diffopt_list())
    end)

    after_each(function()
      config.setup(orig_config)
      vim.opt.diffopt = vim.deepcopy(orig_diffopt)
    end)

    it("does not strip iwhiteall/iwhiteeol when iwhite is configured", function()
      remove_diffopt_entries({ "iwhite", "iwhiteall", "iwhiteeol" })
      vim.opt.diffopt:append({ "iwhiteall", "iwhiteeol" })
      config.setup({ diffopt = { iwhite = true } })

      local view = View({ default_layout = {} })
      view_mod._test.apply_diffopt(view)

      local opts = get_diffopt_list()
      assert.is_true(vim.tbl_contains(opts, "iwhite"))
      assert.is_true(vim.tbl_contains(opts, "iwhiteall"))
      assert.is_true(vim.tbl_contains(opts, "iwhiteeol"))
    end)

    it("removes only the exact flag when disabled", function()
      remove_diffopt_entries({ "iwhite", "iwhiteall", "iwhiteeol" })
      vim.opt.diffopt:append({ "iwhite", "iwhiteall", "iwhiteeol" })
      config.setup({ diffopt = { iwhite = false } })

      local view = View({ default_layout = {} })
      view_mod._test.apply_diffopt(view)

      local opts = get_diffopt_list()
      assert.is_false(vim.tbl_contains(opts, "iwhite"))
      assert.is_true(vim.tbl_contains(opts, "iwhiteall"))
      assert.is_true(vim.tbl_contains(opts, "iwhiteeol"))
    end)
  end)

  describe("per-view scrollopt", function()
    local StandardView = require("diffview.scene.views.standard.standard_view").StandardView
    local orig_scrollopt

    before_each(function()
      orig_scrollopt = vim.o.scrollopt
    end)

    after_each(function()
      vim.o.scrollopt = orig_scrollopt
    end)

    it("applies on StandardView and restores on tab leave and close", function()
      vim.o.scrollopt = "ver"
      local view = StandardView({ default_layout = {}, panel = {} })

      view_mod._test.apply_scrollopt(view)
      assert.equals("ver,hor,jump", vim.o.scrollopt)
      assert.equals("ver", view._saved_scrollopt)

      -- Works for revision-only views too (no LOCAL buffers tracked).
      view_mod._test.restore_scrollopt(view)
      assert.equals("ver", vim.o.scrollopt)
      assert.is_nil(view._saved_scrollopt)
    end)

    it("does not mutate scrollopt for base Views that do not opt in", function()
      vim.o.scrollopt = "ver"
      local view = View({ default_layout = {} })

      view_mod._test.apply_scrollopt(view)
      assert.equals("ver", vim.o.scrollopt)
      assert.is_nil(view._saved_scrollopt)
    end)

    it("hands off scrollopt cleanly between two views", function()
      vim.o.scrollopt = "ver,jump"
      local view_a = StandardView({ default_layout = {}, panel = {} })
      local view_b = StandardView({ default_layout = {}, panel = {} })

      -- View A enters.
      view_mod._test.apply_scrollopt(view_a)
      assert.equals("ver,hor,jump", vim.o.scrollopt)

      -- Switch from View A to View B: A leaves (restores), B enters (captures baseline).
      view_mod._test.restore_scrollopt(view_a)
      assert.equals("ver,jump", vim.o.scrollopt)
      view_mod._test.apply_scrollopt(view_b)
      assert.equals("ver,hor,jump", vim.o.scrollopt)
      assert.equals("ver,jump", view_b._saved_scrollopt)

      -- Closing inactive View A is a no-op and must not clobber View B.
      view_mod._test.restore_scrollopt(view_a)
      assert.equals("ver,hor,jump", vim.o.scrollopt)
      assert.equals("ver,jump", view_b._saved_scrollopt)

      -- Leaving/closing View B restores the user's original scrollopt.
      view_mod._test.restore_scrollopt(view_b)
      assert.equals("ver,jump", vim.o.scrollopt)
      assert.is_nil(view_b._saved_scrollopt)
    end)

    it("preserves manual mid-session edits across repeated apply and restore", function()
      vim.o.scrollopt = "ver,jump"
      local view = StandardView({ default_layout = {}, panel = {} })

      view_mod._test.apply_scrollopt(view)
      assert.equals("ver,hor,jump", vim.o.scrollopt)

      -- User manually changes scrollopt mid-session.
      vim.o.scrollopt = "ver"

      -- Repeated apply must not overwrite the manual edit.
      view_mod._test.apply_scrollopt(view)
      assert.equals("ver", vim.o.scrollopt)

      -- Restore must preserve the manual edit and clear saved state.
      view_mod._test.restore_scrollopt(view)
      assert.equals("ver", vim.o.scrollopt)
      assert.is_nil(view._saved_scrollopt)
    end)

    it("restores scrollopt on tab_leave even in a multi-pane layout", function()
      vim.o.scrollopt = "ver"
      local view = StandardView({ default_layout = {}, panel = {} })
      view.tabpage = vim.api.nvim_get_current_tabpage()

      view_mod._test.apply_scrollopt(view)
      assert.equals("ver,hor,jump", vim.o.scrollopt)

      view.emitter:emit("tab_leave")
      assert.equals("ver", vim.o.scrollopt)
      assert.is_nil(view._saved_scrollopt)
    end)
  end)
end)
