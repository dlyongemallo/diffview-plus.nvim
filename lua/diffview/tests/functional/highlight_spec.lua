local api = vim.api

describe("highlight setup", function()
  it("defines diff fallbacks without loading diff syntax", function()
    assert.equals(0, vim.fn.hlexists("diffAdded"))
    api.nvim_buf_set_lines(0, 0, -1, false, {
      "- unchanged markdown",
      "+ unchanged markdown",
    })

    require("diffview.hl").setup()

    assert.is_nil(vim.b.current_syntax)
    assert.equals("", vim.fn.synIDattr(vim.fn.synID(1, 1, true), "name"))
    assert.equals("", vim.fn.synIDattr(vim.fn.synID(2, 1, true), "name"))
    assert.equals("Added", api.nvim_get_hl(0, { name = "diffAdded" }).link)
    assert.equals("Removed", api.nvim_get_hl(0, { name = "diffRemoved" }).link)
    assert.equals("Changed", api.nvim_get_hl(0, { name = "diffChanged" }).link)
  end)

  describe("with user-defined diff highlight groups", function()
    local saved

    before_each(function()
      saved = {
        diffAdded = api.nvim_get_hl(0, { name = "diffAdded" }),
        diffRemoved = api.nvim_get_hl(0, { name = "diffRemoved" }),
        diffChanged = api.nvim_get_hl(0, { name = "diffChanged" }),
      }
    end)

    after_each(function()
      for name, def in pairs(saved) do
        api.nvim_set_hl(0, name, def)
      end
    end)

    it("preserves them across setup()", function()
      api.nvim_set_hl(0, "diffAdded", { fg = 0x112233 })
      api.nvim_set_hl(0, "diffRemoved", { fg = 0x223344 })
      api.nvim_set_hl(0, "diffChanged", { fg = 0x334455 })

      require("diffview.hl").setup()

      assert.equals(0x112233, api.nvim_get_hl(0, { name = "diffAdded" }).fg)
      assert.equals(0x223344, api.nvim_get_hl(0, { name = "diffRemoved" }).fg)
      assert.equals(0x334455, api.nvim_get_hl(0, { name = "diffChanged" }).fg)
    end)
  end)

  describe("DiffviewDiffAddAsDelete", function()
    local hl = require("diffview.hl")
    local groups = { "DiffDelete", "DiffviewDiffAddAsDelete" }
    local saved, saved_derived

    -- Mimic a `:colorscheme` that wipes the groups, defines them, then lets
    -- diffview rebuild its derived groups on `ColorScheme`.
    local function load_colorscheme(defs)
      for _, name in ipairs(groups) do
        api.nvim_set_hl(0, name, defs[name] or {})
      end
      hl.update_diff_hl()
    end

    before_each(function()
      saved = {}
      for _, name in ipairs(groups) do
        saved[name] = api.nvim_get_hl(0, { name = name, link = true })
      end
      saved_derived = vim.deepcopy(DiffviewGlobal.state.derived_hl.DiffviewDiffAddAsDelete)
    end)

    after_each(function()
      for name, def in pairs(saved) do
        api.nvim_set_hl(0, name, def)
      end
      DiffviewGlobal.state.derived_hl.DiffviewDiffAddAsDelete = saved_derived
    end)

    it("is derived from DiffDelete and tracks colourscheme changes", function()
      load_colorscheme({ DiffDelete = { bg = 0x440000 } })
      assert.equals(0x440000, api.nvim_get_hl(0, { name = "DiffviewDiffAddAsDelete" }).bg)

      load_colorscheme({ DiffDelete = { bg = 0x550000 } })
      assert.equals(0x550000, api.nvim_get_hl(0, { name = "DiffviewDiffAddAsDelete" }).bg)

      -- Without a wipe in between, the group still holds diffview's own
      -- value, so it must be rebuilt rather than kept as an override.
      api.nvim_set_hl(0, "DiffDelete", { bg = 0x660000 })
      hl.update_diff_hl()
      assert.equals(0x660000, api.nvim_get_hl(0, { name = "DiffviewDiffAddAsDelete" }).bg)
    end)

    it("keeps a value set by the colourscheme or the user", function()
      load_colorscheme({
        DiffDelete = { fg = 0x494d64 },
        DiffviewDiffAddAsDelete = { bg = 0x5a2a32 },
      })

      local def = api.nvim_get_hl(0, { name = "DiffviewDiffAddAsDelete" })
      assert.equals(0x5a2a32, def.bg)
      assert.is_nil(def.fg)
    end)
  end)
end)
