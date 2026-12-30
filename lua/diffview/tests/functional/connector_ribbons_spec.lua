local async = require("diffview.async")
local config = require("diffview.config")
local connector_ribbons = require("diffview.scene.connector_ribbons")
local session = require("diffview.session")
local view_mod = require("diffview.scene.view")
-- `vim.opt.diffopt:get()` changed shape in Neovim 0.13 (array of entries
-- to a parsed map keyed by flag name) and `vim.opt.diffopt:remove(x)`
-- with a single string became a no-op on the same version. Funnel reads
-- through the raw-string split and removals through the helper so
-- assertions stay version-stable across the CI matrix.
local get_diffopt_list = view_mod._test.get_diffopt_list
local remove_diffopt_entries = view_mod._test.remove_diffopt_entries
local Diff1 = require("diffview.scene.layouts.diff_1").Diff1
local Diff2Hor = require("diffview.scene.layouts.diff_2_hor").Diff2Hor
local Diff2HorPinned = require("diffview.scene.layouts.diff_2_hor_pinned").Diff2HorPinned
local Diff2Ver = require("diffview.scene.layouts.diff_2_ver").Diff2Ver
local Diff3Hor = require("diffview.scene.layouts.diff_3_hor").Diff3Hor
local Diff3Mixed = require("diffview.scene.layouts.diff_3_mixed").Diff3Mixed
local Diff4Mixed = require("diffview.scene.layouts.diff_4_mixed").Diff4Mixed

local api = vim.api
local eq = assert.are.equal
local rt = connector_ribbons._test
local noop_async = async.void(function() end)

---Create a scratch buffer populated with `lines`.
---@param lines string[]
---@return integer
local function make_buf(lines)
  local buf = api.nvim_create_buf(false, true)
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  return buf
end

---Open a fresh isolated tabpage, returning its tab ID and starting window.
---@return integer tabpage
---@return integer win
local function open_scratch_tab()
  vim.cmd("tabnew")
  return api.nvim_get_current_tabpage(), api.nvim_get_current_win()
end

---Close `tabpage` safely if still valid.
---@param tabpage integer
local function close_tab(tabpage)
  if tabpage and api.nvim_tabpage_is_valid(tabpage) then
    if #api.nvim_list_tabpages() == 1 then
      vim.cmd("tabnew")
    end
    local nr = api.nvim_tabpage_get_number(tabpage)
    pcall(vim.cmd, "tabclose! " .. nr)
  end
end

describe("diffview.scene.connector_ribbons", function()
  local saved_diffopt

  before_each(function()
    saved_diffopt = vim.o.diffopt
    config.setup({})
    rt.clear_hl_cache()
  end)

  after_each(function()
    vim.o.diffopt = saved_diffopt
    config.setup({})
  end)

  describe("config validation", function()
    it("defaults to disabled halfblock ribbons with width 3", function()
      local conf = config.get_config().view.connector_ribbons
      eq(false, conf.enabled)
      eq("halfblock", conf.style)
      eq(3, conf.width)
    end)

    it("accepts valid enabled, style, and width overrides", function()
      config.setup({
        view = {
          connector_ribbons = {
            enabled = true,
            style = "sextant",
            width = 6,
          },
        },
      })
      local conf = config.get_config().view.connector_ribbons
      eq(true, conf.enabled)
      eq("sextant", conf.style)
      eq(6, conf.width)

      for _, s in ipairs({ "wedge", "auto" }) do
        config.setup({
          view = {
            connector_ribbons = {
              enabled = true,
              style = s,
              width = 3,
            },
          },
        })
        eq(s, config.get_config().view.connector_ribbons.style)
      end
    end)

    it("accepts style as an ordered fallback list of concrete styles", function()
      config.setup({
        view = {
          connector_ribbons = { enabled = true, style = { "kitty", "wedge" } },
        },
      })
      assert.are.same({ "kitty", "wedge" }, config.get_config().view.connector_ribbons.style)

      config.setup({
        view = {
          connector_ribbons = { enabled = true, style = { "sextant", "halfblock" } },
        },
      })
      assert.are.same({ "sextant", "halfblock" }, config.get_config().view.connector_ribbons.style)
    end)

    it("filters invalid elements from a style list and warns per element", function()
      local warnings = {}
      local orig_notify = vim.notify
      vim.notify = function(msg, level)
        if level == vim.log.levels.WARN then
          warnings[#warnings + 1] = msg
        end
      end
      local ok, err = pcall(function()
        -- `"auto"` is scalar-only; a bogus element is dropped too; the rest survives.
        config.setup({
          view = {
            connector_ribbons = {
              enabled = true,
              style = { "kitty", "auto", "braille", "wedge" },
            },
          },
        })
        assert.are.same({ "kitty", "wedge" }, config.get_config().view.connector_ribbons.style)
        assert.is_true(#warnings >= 2)
      end)
      vim.notify = orig_notify
      assert.is_true(ok, err)
    end)

    it("restores the default when a style list is empty or drained by filtering", function()
      local warnings = {}
      local orig_notify = vim.notify
      vim.notify = function(msg, level)
        if level == vim.log.levels.WARN then
          warnings[#warnings + 1] = msg
        end
      end
      local ok, err = pcall(function()
        config.setup({
          view = { connector_ribbons = { enabled = true, style = {} } },
        })
        eq("halfblock", config.get_config().view.connector_ribbons.style)

        config.setup({
          view = {
            connector_ribbons = { enabled = true, style = { "auto", "braille" } },
          },
        })
        eq("halfblock", config.get_config().view.connector_ribbons.style)
      end)
      vim.notify = orig_notify
      assert.is_true(ok, err)
    end)

    it("falls back to defaults on invalid style, out-of-range width, or non-table", function()
      local orig_notify = vim.notify
      vim.notify = function() end
      local ok, err = pcall(function()
        config.setup({
          view = {
            connector_ribbons = {
              enabled = "bogus",
              style = "braille",
              width = 99,
            },
          },
        })
        local conf = config.get_config().view.connector_ribbons
        eq(false, conf.enabled)
        eq("halfblock", conf.style)
        eq(3, conf.width)

        config.setup({ view = { connector_ribbons = true } })
        conf = config.get_config().view.connector_ribbons
        eq(false, conf.enabled)
        eq("halfblock", conf.style)
        eq(3, conf.width)
      end)
      vim.notify = orig_notify
      assert.is_true(ok, err)
    end)

    it("warns when both view.connector_ribbons.enabled and diffopt.filler are set", function()
      local warnings = {}
      local orig_notify = vim.notify
      vim.notify = function(msg, level)
        if level == vim.log.levels.WARN then
          warnings[#warnings + 1] = msg
        end
      end
      local ok, err = pcall(function()
        config.setup({
          diffopt = { filler = true },
          view = { connector_ribbons = { enabled = true } },
        })
      end)
      vim.notify = orig_notify
      assert.is_true(ok, err)
      eq(1, #warnings)
      assert.is_truthy(warnings[1]:find("filler", 1, true))
    end)
  end)

  describe("resolve_renderer", function()
    it("accepts a single style string and returns (renderer, resolved_style)", function()
      local renderer, resolved = rt.resolve_renderer("halfblock")
      eq("unicode", renderer.name)
      eq("halfblock", resolved)
    end)

    it("walks a list in order and returns the first available", function()
      -- Kitty is unavailable in this headless session, so `{"kitty","wedge"}`
      -- should fall through to `"wedge"` with the Unicode renderer.
      local renderer, resolved = rt.resolve_renderer({ "kitty", "wedge" })
      eq("unicode", renderer.name)
      eq("wedge", resolved)
    end)

    it("returns the last candidate when none of the list resolves cleanly", function()
      -- Every non-kitty entry passes `effective_raster_style` on a typical
      -- headless font, so pick an all-kitty list to force the exhaustion path.
      local renderer, resolved = rt.resolve_renderer({ "kitty" })
      eq("unicode", renderer.name)
      eq("kitty", resolved)
    end)
  end)

  describe("diffopt parsing", function()
    it("forwards flags, algorithm, linematch, and explicit indent-heuristic", function()
      local opts = rt.parse_diffopt("internal,filler,iwhite,iblank,algorithm:patience,linematch:60")
      eq("indices", opts.result_type)
      eq(false, opts.indent_heuristic)
      eq(true, opts.ignore_whitespace_change)
      eq(true, opts.ignore_blank_lines)
      eq("patience", opts.algorithm)
      eq(60, opts.linematch)

      local opts2, icase2 = rt.parse_diffopt("internal,indent-heuristic,iwhiteall,iwhiteeol,icase")
      eq(true, opts2.indent_heuristic)
      eq(true, opts2.ignore_whitespace)
      eq(true, opts2.ignore_whitespace_change_at_eol)
      eq(true, icase2)
      assert.is_nil(opts2.linematch)
    end)
  end)

  describe("hunk computation", function()
    it("computes 2-way pure additions, pure deletions, and equal changes", function()
      local a = { "one", "two", "three", "four" }
      local b = { "one", "TWO", "three", "added1", "added2", "four" }
      local res = rt.compute_hunks_from_lines({ a, b }, { { 1, 2 } }, { result_type = "indices" })
      eq(1, #res)
      eq(2, #res[1])

      eq("change", res[1][1].kind)
      eq(2, res[1][1].left_start)
      eq(1, res[1][1].left_count)
      eq(2, res[1][1].right_start)
      eq(1, res[1][1].right_count)

      eq("add", res[1][2].kind)
      eq(3, res[1][2].left_start)
      eq(0, res[1][2].left_count)
      eq(4, res[1][2].right_start)
      eq(2, res[1][2].right_count)
    end)

    it(
      "splits unequal 2-way changes into change plus add/delete to match Neovim highlights",
      function()
        local a = { "keep", "old1", "keep2" }
        local b = { "keep", "new1", "new2", "new3", "keep2" }
        local res = rt.compute_hunks_from_lines({ a, b }, { { 1, 2 } }, { result_type = "indices" })
        eq(2, #res[1])
        eq("change", res[1][1].kind)
        eq(1, res[1][1].left_count)
        eq(1, res[1][1].right_count)
        eq("add", res[1][2].kind)
        eq(0, res[1][2].left_count)
        eq(2, res[1][2].right_count)
      end
    )

    it("merges overlapping 3-way blocks consistently with Neovim diff mode", function()
      local ours = { "a", "b", "c", "d" }
      local base = { "a", "B1", "B2", "c", "d" }
      local theirs = { "a", "b", "C1", "d" }
      local res = rt.compute_hunks_from_lines(
        { ours, base, theirs },
        { { 1, 2 }, { 2, 3 } },
        { result_type = "indices" }
      )
      eq(2, #res)
      assert.is_true(#res[1] >= 1)
      assert.is_true(#res[2] >= 1)
    end)

    it("emits an add band when two buffers share lines added relative to a third", function()
      local a = { "x", "y" }
      local b = { "x", "shared", "y" }
      local c = { "x", "shared", "y" }
      local res = rt.compute_hunks_from_lines(
        { a, b, c },
        { { 1, 2 }, { 2, 3 } },
        { result_type = "indices" }
      )
      eq(1, #res[2])
      eq("add", res[2][1].kind)
      eq(2, res[2][1].left_start)
      eq(1, res[2][1].left_count)
      eq(2, res[2][1].right_start)
      eq(1, res[2][1].right_count)
    end)

    it("honours whitespace-ignore options when classifying shared 3-way additions", function()
      -- `iwhiteall`: `"shared"` vs `" shared "` are equal, so both are `add`.
      local opts_all = rt.parse_diffopt("internal,closeoff,iwhiteall")
      local res_all = rt.compute_hunks_from_lines(
        { { "x", "y" }, { "x", "shared", "y" }, { "x", " shared ", "y" } },
        { { 1, 2 }, { 2, 3 } },
        opts_all,
        false
      )
      eq(1, #res_all[2])
      eq("add", res_all[2][1].kind)

      -- `iwhite`: differing whitespace runs collapse, while newly introduced
      -- leading whitespace stays a change.
      local opts_ws = rt.parse_diffopt("internal,closeoff,iwhite")
      local res_ws_same = rt.compute_hunks_from_lines(
        { { "x", "y" }, { "x", "a  b", "y" }, { "x", "a\tb ", "y" } },
        { { 1, 2 }, { 2, 3 } },
        opts_ws,
        false
      )
      eq("add", res_ws_same[2][1].kind)

      local res_ws_diff = rt.compute_hunks_from_lines(
        { { "x", "y" }, { "x", "ab", "y" }, { "x", " ab", "y" } },
        { { 1, 2 }, { 2, 3 } },
        opts_ws,
        false
      )
      eq("change", res_ws_diff[2][1].kind)

      -- `iwhiteeol`: trailing whitespace differences are ignored.
      local opts_eol = rt.parse_diffopt("internal,closeoff,iwhiteeol")
      local res_eol = rt.compute_hunks_from_lines(
        { { "x", "y" }, { "x", "foo", "y" }, { "x", "foo   ", "y" } },
        { { 1, 2 }, { 2, 3 } },
        opts_eol,
        false
      )
      eq("add", res_eol[2][1].kind)
    end)

    it(
      "preserves linematch alignment boundaries for a leading insertion within a changed block",
      function()
        local a = { "hello 1", "hello 2", "hello 3" }
        local b = { "prefix", "hello 1!", "hello 2!", "hello 3!" }
        local opts = rt.parse_diffopt("internal,linematch:60")
        local res = rt.compute_hunks_from_lines({ a, b }, { { 1, 2 } }, opts, false)
        eq(2, #res[1])
        eq("add", res[1][1].kind)
        eq(0, res[1][1].left_count)
        eq(1, res[1][1].right_start)
        eq(1, res[1][1].right_count)
        eq("change", res[1][2].kind)
        eq(1, res[1][2].left_start)
        eq(3, res[1][2].left_count)
        eq(2, res[1][2].right_start)
        eq(3, res[1][2].right_count)

        -- Multi-buffer (3-way) preserves the same leading-insertion boundary too.
        local res3 = rt.compute_hunks_from_lines({ a, b, a }, { { 1, 2 }, { 2, 3 } }, opts, false)
        eq(2, #res3[1])
        eq("add", res3[1][1].kind)
        eq(1, res3[1][1].right_start)
        eq(1, res3[1][1].right_count)
        eq("change", res3[1][2].kind)
        eq(2, res3[1][2].right_start)
        eq(3, res3[1][2].right_count)
      end
    )

    it("preserves linematch alignment with three and four distinct sides", function()
      local a = { "hello 1", "hello 2", "hello 3" }
      local b = { "prefix", "hello 1!", "hello 2!", "hello 3!" }
      local c = { "hello 1?", "hello 2?", "hello 3?" }
      local d = { "hello 1#", "hello 2#", "hello 3#" }
      local opts = rt.parse_diffopt("internal,closeoff,linematch:60")

      local res3 = rt.compute_hunks_from_lines({ a, b, c }, { { 1, 2 }, { 2, 3 } }, opts, false)
      -- Pair (a, b): `prefix` is added at line 1, `hello 1..3` align as change.
      eq(2, #res3[1])
      eq("add", res3[1][1].kind)
      eq(0, res3[1][1].left_count)
      eq(1, res3[1][1].right_start)
      eq(1, res3[1][1].right_count)
      eq("change", res3[1][2].kind)
      eq(1, res3[1][2].left_start)
      eq(3, res3[1][2].left_count)
      eq(2, res3[1][2].right_start)
      eq(3, res3[1][2].right_count)

      -- Pair (b, c): `prefix` is deleted from b, `hello 1!..3!` align with `hello 1?..3?`.
      eq(2, #res3[2])
      eq("delete", res3[2][1].kind)
      eq(1, res3[2][1].left_start)
      eq(1, res3[2][1].left_count)
      eq(0, res3[2][1].right_count)
      eq("change", res3[2][2].kind)
      eq(2, res3[2][2].left_start)
      eq(3, res3[2][2].left_count)
      eq(1, res3[2][2].right_start)
      eq(3, res3[2][2].right_count)

      -- Verify against live Neovim 3-way diff highlights (`prefix` = DiffAdd).
      local tab = open_scratch_tab()
      vim.opt.diffopt = { "internal", "closeoff", "linematch:60" }
      local w1 = api.nvim_get_current_win()
      local b1 = make_buf(a)
      api.nvim_win_set_buf(w1, b1)
      vim.cmd("vsplit")
      local w2 = api.nvim_get_current_win()
      local b2 = make_buf(b)
      api.nvim_win_set_buf(w2, b2)
      vim.cmd("vsplit")
      local w3 = api.nvim_get_current_win()
      local b3 = make_buf(c)
      api.nvim_win_set_buf(w3, b3)
      for _, w in ipairs({ w1, w2, w3 }) do
        api.nvim_win_call(w, function()
          vim.cmd("diffthis")
        end)
      end
      vim.cmd("diffupdate")
      api.nvim_win_call(w2, function()
        eq("DiffAdd", vim.fn.synIDattr(vim.fn.diff_hlID(1, 1), "name"))
        eq("DiffChange", vim.fn.synIDattr(vim.fn.diff_hlID(2, 1), "name"))
        eq("DiffChange", vim.fn.synIDattr(vim.fn.diff_hlID(4, 1), "name"))
      end)
      close_tab(tab)

      -- 4 distinct sides also preserve the leading insertion boundary.
      local res4 = rt.compute_hunks_from_lines(
        { a, b, c, d },
        { { 1, 2 }, { 2, 3 }, { 3, 4 } },
        opts,
        false
      )
      eq(2, #res4[1])
      eq("add", res4[1][1].kind)
      eq(1, res4[1][1].right_start)
      eq(1, res4[1][1].right_count)
      eq("change", res4[1][2].kind)
      eq(2, res4[1][2].right_start)
      eq(3, res4[1][2].right_count)
    end)

    it(
      "merges adjacent changes from different buffers in 3-way diffs to match Neovim diff blocks",
      function()
        local b1 = { "one", "two", "three" }
        local b2 = { "one", "TWO", "three" }
        local b3 = { "two", "three" }
        local opts = rt.parse_diffopt("internal,closeoff")
        local res = rt.compute_hunks_from_lines({ b1, b2, b3 }, { { 1, 2 }, { 2, 3 } }, opts, false)

        -- Lines 1..2 merge into one changed region across all three buffers.
        eq(1, #res[1])
        eq("change", res[1][1].kind)
        eq(1, res[1][1].left_start)
        eq(2, res[1][1].left_count)
        eq(1, res[1][1].right_start)
        eq(2, res[1][1].right_count)

        eq(1, #res[2])
        eq("change", res[2][1].kind)
        eq(1, res[2][1].left_start)
        eq(2, res[2][1].left_count)
        eq(1, res[2][1].right_start)
        eq(1, res[2][1].right_count)
      end
    )

    it(
      "merges transitive 3-way chains when another buffer bridges ranges from the same source",
      function()
        local b1 = { "ee", "ff" }
        local b2 = { "aa", "ee" }
        local b3 = { "ff" }
        local opts = rt.parse_diffopt("internal,closeoff")
        local res = rt.compute_hunks_from_lines({ b1, b2, b3 }, { { 1, 2 }, { 2, 3 } }, opts, false)

        eq(1, #res[1])
        eq("change", res[1][1].kind)
        eq(1, res[1][1].left_start)
        eq(2, res[1][1].left_count)
        eq(1, res[1][1].right_start)
        eq(2, res[1][1].right_count)

        eq(1, #res[2])
        eq("change", res[2][1].kind)
        eq(1, res[2][1].left_start)
        eq(2, res[2][1].left_count)
        eq(1, res[2][1].right_start)
        eq(1, res[2][1].right_count)
      end
    )

    it("matches Neovim diff.c incremental EOF-clamped 3-way block boundaries", function()
      local a = { "cc", "bb", "aa" }
      local b = { "ff" }
      local c = { "dd", "cc", "aa" }

      -- Without `linematch`: `a` has 2 changed + 1 deleted, `b` has 1 changed,
      -- and `c` line 3 (`aa`) falls outside Neovim's diff block.
      local opts_plain = rt.parse_diffopt("internal,closeoff")
      local res = rt.compute_hunks_from_lines(
        { a, b, c },
        { { 1, 2 }, { 2, 3 } },
        opts_plain,
        false
      )

      eq(2, #res[1])
      eq("change", res[1][1].kind)
      eq(1, res[1][1].left_start)
      eq(2, res[1][1].left_count)
      eq(1, res[1][1].right_start)
      eq(1, res[1][1].right_count)

      eq("delete", res[1][2].kind)
      eq(3, res[1][2].left_start)
      eq(1, res[1][2].left_count)
      eq(0, res[1][2].right_count)

      eq(1, #res[2])
      eq("change", res[2][1].kind)
      eq(1, res[2][1].left_start)
      eq(1, res[2][1].left_count)
      eq(1, res[2][1].right_start)
      eq(2, res[2][1].right_count)

      -- With `linematch:40`: `c` line 3 (`aa`) is still excluded, while within
      -- the block `b[1]` (`ff`) aligns with `c[1]` (`dd`) and `a[1]` (`cc`)
      -- aligns with `c[2]` (`cc`), matching Neovim's `linematch` sub-blocks.
      local opts_lm = rt.parse_diffopt("internal,closeoff,linematch:40")
      local res_lm = rt.compute_hunks_from_lines(
        { a, b, c },
        { { 1, 2 }, { 2, 3 } },
        opts_lm,
        false
      )
      eq("change", res_lm[2][1].kind)
      eq(1, res_lm[2][1].left_start)
      eq(1, res_lm[2][1].left_count)
      eq(1, res_lm[2][1].right_start)
      eq(1, res_lm[2][1].right_count)
      eq("add", res_lm[2][2].kind)
      eq(2, res_lm[2][2].right_start)
      eq(1, res_lm[2][2].right_count)
    end)

    it(
      "preserves multi-buffer ranges across insertion-then-deletion hunks without EOF erasure",
      function()
        local a = { "a", "b", "c" }
        local b = { "x" }
        local c = { "z", "a" }

        -- Without `linematch`: Neovim highlights both lines of `c` as changed.
        local opts_plain = rt.parse_diffopt("internal,closeoff")
        local res = rt.compute_hunks_from_lines(
          { a, b, c },
          { { 1, 2 }, { 2, 3 } },
          opts_plain,
          false
        )
        eq(1, #res[2])
        eq("change", res[2][1].kind)
        eq(1, res[2][1].left_start)
        eq(1, res[2][1].left_count)
        eq(1, res[2][1].right_start)
        eq(2, res[2][1].right_count)

        -- With `linematch:60`: `b[1]` aligns with `c[1]`, and `a[1]` aligns with `c[2]`.
        local opts_lm = rt.parse_diffopt("internal,closeoff,linematch:60")
        local res_lm = rt.compute_hunks_from_lines(
          { a, b, c },
          { { 1, 2 }, { 2, 3 } },
          opts_lm,
          false
        )
        eq(2, #res_lm[2])
        eq("change", res_lm[2][1].kind)
        eq(1, res_lm[2][1].left_start)
        eq(1, res_lm[2][1].left_count)
        eq(1, res_lm[2][1].right_start)
        eq(1, res_lm[2][1].right_count)
        eq("add", res_lm[2][2].kind)
        eq(2, res_lm[2][2].right_start)
        eq(1, res_lm[2][2].right_count)
      end
    )

    it(
      "matches Neovim 3-way linematch alignment when two sides share a char and the third is disjoint",
      function()
        local a = { "ay", "ay" }
        local b = { "bx", "bx" }
        local c = { "cx" }
        local opts = rt.parse_diffopt("internal,closeoff,linematch:60")

        local res = rt.compute_hunks_from_lines({ a, b, c }, { { 1, 2 }, { 2, 3 } }, opts, false)
        -- Row 1: `b[1]` vs `c[1]` (`DiffText` on `b[1]` -> change); Row 2: `a[1]`
        -- alone (`DiffAdd` on `a[1]` -> delete vs b); Row 3: `a[2]` vs `b[2]` (change).
        eq(3, #res[1])
        eq("change", res[1][1].kind)
        eq(0, res[1][1].left_count)
        eq(1, res[1][1].right_start)
        eq(1, res[1][1].right_count)
        eq("delete", res[1][2].kind)
        eq(1, res[1][2].left_start)
        eq(1, res[1][2].left_count)
        eq("change", res[1][3].kind)
        eq(2, res[1][3].left_start)
        eq(1, res[1][3].left_count)
        eq(2, res[1][3].right_start)
        eq(1, res[1][3].right_count)

        -- Verify against live Neovim 3-way diff highlights (`a[1]` = DiffAdd, `a[2]` = DiffText).
        local tab = open_scratch_tab()
        vim.opt.diffopt = { "internal", "closeoff", "linematch:60" }
        local w1 = api.nvim_get_current_win()
        api.nvim_win_set_buf(w1, make_buf(a))
        vim.cmd("vsplit")
        local w2 = api.nvim_get_current_win()
        api.nvim_win_set_buf(w2, make_buf(b))
        vim.cmd("vsplit")
        local w3 = api.nvim_get_current_win()
        api.nvim_win_set_buf(w3, make_buf(c))
        for _, w in ipairs({ w1, w2, w3 }) do
          api.nvim_win_call(w, function()
            vim.cmd("diffthis")
          end)
        end
        vim.cmd("diffupdate")
        api.nvim_win_call(w1, function()
          eq("DiffAdd", vim.fn.synIDattr(vim.fn.diff_hlID(1, 1), "name"))
          eq("DiffText", vim.fn.synIDattr(vim.fn.diff_hlID(2, 1), "name"))
        end)
        close_tab(tab)
      end
    )

    it("honours icase in diffopt so case-only differences produce no ribbons", function()
      local a = { "Hello", "World" }
      local b = { "hello", "WORLD" }
      local opts, icase = rt.parse_diffopt("internal,icase")
      eq(true, icase)
      local res = rt.compute_hunks_from_lines({ a, b }, { { 1, 2 } }, opts, icase)
      eq(0, #res[1])
      local res3 = rt.compute_hunks_from_lines({ a, b, a }, { { 1, 2 }, { 2, 3 } }, opts, icase)
      eq(0, #res3[1])
      eq(0, #res3[2])
    end)
  end)

  describe("sextant lookup", function()
    it(
      "maps all 64 6-bit masks to unique valid characters including standard block exceptions",
      function()
        eq(" ", rt.sextant_char(0))
        eq("▌", rt.sextant_char(21))
        eq("▐", rt.sextant_char(42))
        eq("█", rt.sextant_char(63))

        local seen = {}
        for m = 0, 63 do
          local ch = rt.sextant_char(m)
          assert.is_true(#ch > 0)
          assert.is_nil(seen[ch], "duplicate sextant char at mask " .. m)
          seen[ch] = m
        end
      end
    )
  end)

  describe("rasterisation", function()
    local palette = {
      add = { gui = 0x22aa44 },
      delete = { gui = 0xcc3333 },
      change = { gui = 0x3366cc },
    }

    it("produces blank lines and no highlights when there are no ribbons", function()
      for _, style in ipairs({ "halfblock", "sextant" }) do
        local lines, hls = rt.rasterize({}, 4, 5, palette, style)
        eq(5, #lines)
        eq("    ", lines[1])
        eq(0, #hls)
      end
    end)

    it("fills a flat change ribbon across every column in both styles", function()
      local ribbons = {
        { kind = "change", left_top = 1, left_bottom = 3, right_top = 1, right_bottom = 3 },
      }
      for _, style in ipairs({ "halfblock", "sextant" }) do
        local lines, hls = rt.rasterize(ribbons, 4, 5, palette, style)
        eq("    ", lines[1])
        eq("████", lines[2])
        eq("████", lines[3])
        eq("    ", lines[4])
        eq(2, #hls)
      end
    end)

    it("tapers BOF additions visibly at row 0 without vanishing", function()
      local ribbons = {
        { kind = "add", left_top = 0, left_bottom = 0, right_top = 0, right_bottom = 3 },
      }
      for _, style in ipairs({ "halfblock", "sextant" }) do
        local lines, hls = rt.rasterize(ribbons, 4, 5, palette, style)
        assert.is_not.equal("    ", lines[1])
        assert.is_true(#hls >= 3)
      end
    end)

    it("preserves negative off-screen gap endpoints instead of snapping them onto row 0", function()
      local ribbons = {
        { kind = "add", left_top = -4, left_bottom = -4, right_top = -4, right_bottom = 4 },
      }
      for _, style in ipairs({ "halfblock", "sextant" }) do
        local lines = rt.rasterize(ribbons, 4, 5, palette, style)
        -- Leftmost column of row 0 must stay blank because the left gap is 4
        -- rows above the viewport; right columns still show the visible slope.
        eq(" ", lines[1]:sub(1, 1))
        assert.is_true(#lines[1]:gsub(" ", "") > 0)
      end
    end)

    it(
      "preserves transparent background on partially filled halfblock cells and blends touching colours",
      function()
        -- One halfblock-row addition sitting directly above a change ribbon on the same row.
        local ribbons = {
          { kind = "add", left_top = 0, left_bottom = 0, right_top = 0, right_bottom = 0.5 },
          { kind = "change", left_top = 0.5, left_bottom = 1, right_top = 0.5, right_bottom = 1 },
        }
        local lines, hls = rt.rasterize(ribbons, 3, 2, palette, "halfblock")
        eq("▀▀▀", lines[1])
        eq(1, #hls)
        local hl = api.nvim_get_hl(0, { name = hls[1][4], link = false })
        eq(0x22aa44, hl.fg)
        eq(0x3366cc, hl.bg)

        -- Single half-filled cell keeps `bg` unset (transparent).
        local partial = {
          { kind = "add", left_top = 0, left_bottom = 0, right_top = 0, right_bottom = 0.5 },
        }
        local _, phls = rt.rasterize(partial, 3, 2, palette, "halfblock")
        assert.is_true(#phls >= 1)
        local phl = api.nvim_get_hl(0, { name = phls[1][4], link = false })
        eq(0x22aa44, phl.fg)
        assert.is_nil(phl.bg)
      end
    )

    it(
      "falls back to single-column solid cells when ambiwidth=double makes block glyphs double-width",
      function()
        local saved_ambi = vim.o.ambiwidth
        local ok, err = pcall(function()
          vim.o.ambiwidth = "double"
          local ribbons = {
            { kind = "change", left_top = 1, left_bottom = 3, right_top = 1, right_bottom = 3 },
          }
          for _, style in ipairs({ "halfblock", "sextant" }) do
            eq("block", rt.effective_raster_style(style))
            local lines, hls = rt.rasterize(ribbons, 4, 5, palette, style)
            eq(5, #lines)
            for _, line in ipairs(lines) do
              eq(4, vim.fn.strdisplaywidth(line))
            end
            eq(2, #hls)
            local hl = api.nvim_get_hl(0, { name = hls[1][4], link = false })
            eq(0x3366cc, hl.bg)
          end
        end)
        vim.o.ambiwidth = saved_ambi
        assert.is_true(ok, err)
      end
    )

    it("detects Legacy Computing terminal support conservatively for auto style", function()
      local tty_uis = { { stdout_tty = true } }
      local gui_uis = { { stdout_tty = false } }

      assert.is_true(rt.supports_legacy_computing({ KITTY_WINDOW_ID = "1" }, tty_uis))
      assert.is_true(rt.supports_legacy_computing({ TERM = "xterm-kitty" }, tty_uis))
      assert.is_true(
        rt.supports_legacy_computing({ GHOSTTY_RESOURCES_DIR = "/usr/share/ghostty" }, tty_uis)
      )
      assert.is_true(rt.supports_legacy_computing({ TERM_PROGRAM = "WezTerm" }, tty_uis))
      assert.is_true(rt.supports_legacy_computing({ TERM = "foot" }, tty_uis))
      assert.is_true(rt.supports_legacy_computing({ WT_SESSION = "guid" }, tty_uis))
      assert.is_true(rt.supports_legacy_computing({ CONTOUR_PROFILE = "default" }, tty_uis))
      assert.is_true(rt.supports_legacy_computing({ KONSOLE_VERSION = "240200" }, tty_uis))

      -- Alacritty (lacks built-in `U+1FB3C..U+1FB67` wedges), older Konsole,
      -- unknown terminals, multiplexers, and GUIs fall back safely.
      assert.is_false(
        rt.supports_legacy_computing({ ALACRITTY_SOCKET = "/tmp/alac.sock" }, tty_uis)
      )
      assert.is_false(rt.supports_legacy_computing({ KONSOLE_VERSION = "230800" }, tty_uis))
      assert.is_false(rt.supports_legacy_computing({ TERM = "xterm-256color" }, tty_uis))
      assert.is_false(
        rt.supports_legacy_computing(
          { KITTY_WINDOW_ID = "1", TMUX = "/tmp/tmux-1000/default,1,0" },
          tty_uis
        )
      )
      assert.is_false(
        rt.supports_legacy_computing({ KITTY_WINDOW_ID = "1", STY = "1234.pts" }, tty_uis)
      )
      assert.is_false(
        rt.supports_legacy_computing({ KITTY_WINDOW_ID = "1", ZELLIJ = "0" }, tty_uis)
      )
      assert.is_false(
        rt.supports_legacy_computing(
          { KITTY_WINDOW_ID = "1", ZELLIJ_SESSION_NAME = "work" },
          tty_uis
        )
      )
      assert.is_false(rt.supports_legacy_computing({ KITTY_WINDOW_ID = "1" }, gui_uis))
      -- Mixed GUI + TUI sessions must fail closed.
      assert.is_false(
        rt.supports_legacy_computing(
          { KITTY_WINDOW_ID = "1" },
          { { stdout_tty = true }, { stdout_tty = false } }
        )
      )
      -- Remote-UI / mismatched `term_name` sessions must validate the active UI
      -- rather than inheriting the server's `KITTY_WINDOW_ID`.
      assert.is_false(
        rt.supports_legacy_computing(
          { KITTY_WINDOW_ID = "1", TERM = "xterm-kitty" },
          { { stdout_tty = true, term_name = "xterm-256color" } }
        )
      )
      assert.is_true(
        rt.supports_legacy_computing(
          { TERM = "xterm-256color" },
          { { stdout_tty = true, term_name = "xterm-kitty" } }
        )
      )
      assert.is_false(
        rt.supports_legacy_computing({ KITTY_WINDOW_ID = "1", TERM = "xterm-kitty" }, {
          { stdout_tty = true, term_name = "xterm-kitty" },
          { stdout_tty = true, term_name = "alacritty" },
        })
      )
      assert.is_true(rt.supports_legacy_computing({ TERM = "xterm-256color" }, {
        { stdout_tty = true, term_name = "xterm-kitty" },
        { stdout_tty = true, term_name = "xterm-ghostty" },
      }))
    end)

    it(
      "rasterises smooth Legacy Computing wedges, seamless touching diagonals, and thin-band fallbacks",
      function()
        local palette = {
          add = { gui = 0x228833 },
          delete = { gui = 0xaa3344 },
          change = { gui = 0x3355aa },
        }

        -- Verify exact complementary diagonal glyphs for rising, falling, and steep edges.
        local ch_b, sig_b = rt.edge_to_wedge(1, 0, true)
        local ch_a, sig_a = rt.edge_to_wedge(1, 0, false)
        eq("◢", ch_b)
        eq("◤", ch_a)
        eq(sig_b, sig_a)

        local ch_fb, sig_fb = rt.edge_to_wedge(0, 1, true)
        local ch_fa, sig_fa = rt.edge_to_wedge(0, 1, false)
        eq("◣", ch_fb)
        eq("◥", ch_fa)
        eq(sig_fb, sig_fa)

        -- Steep crossing exiting top midpoint uses `U+1FB45` / `U+1FB5B`.
        local ch_st_b, sig_st_b = rt.edge_to_wedge(1, -1, true)
        local ch_st_a, sig_st_a = rt.edge_to_wedge(1, -1, false)
        eq(vim.fn.nr2char(0x1FB45), ch_st_b)
        eq(vim.fn.nr2char(0x1FB5B), ch_st_a)
        eq(sig_st_b, sig_st_a)

        -- Through-cell diagonals crossing both `y = 0` and `y = 1` are exact
        -- horizontal mirrors with matching dual-merge signatures.
        local ch_tr_b, sig_tr_b = rt.edge_to_wedge(2, -2, true)
        local ch_tr_a, sig_tr_a = rt.edge_to_wedge(2, -2, false)
        local ch_tf_b, sig_tf_b = rt.edge_to_wedge(-2, 2, true)
        local ch_tf_a, sig_tf_a = rt.edge_to_wedge(-2, 2, false)
        eq("▐", ch_tr_b)
        eq("▌", ch_tr_a)
        eq(sig_tr_b, sig_tr_a)
        eq("▌", ch_tf_b)
        eq("▐", ch_tf_a)
        eq(sig_tf_b, sig_tf_a)

        -- Flat change ribbon fills every cell cleanly with full blocks.
        local flat_lines = rt.rasterize({
          { kind = "change", left_top = 1, left_bottom = 3, right_top = 1, right_bottom = 3 },
        }, 4, 5, palette, "wedge")
        eq("████", flat_lines[2])
        eq("████", flat_lines[3])

        -- Sloped expanding band produces smooth diagonal wedge characters.
        local sloped_lines, sloped_hls = rt.rasterize({
          { kind = "change", left_top = 1, left_bottom = 3, right_top = 0, right_bottom = 5 },
        }, 4, 6, palette, "wedge")
        local has_wedge = false
        for _, line in ipairs(sloped_lines) do
          for _, cp in ipairs({ 0x25E2, 0x25E3, 0x25E4, 0x25E5 }) do
            if line:find(vim.fn.nr2char(cp), 1, true) then
              has_wedge = true
            end
          end
          for cp = 0x1FB3C, 0x1FB67 do
            if line:find(vim.fn.nr2char(cp), 1, true) then
              has_wedge = true
            end
          end
        end
        assert.is_true(has_wedge)
        assert.is_true(#sloped_hls > 0)

        -- Touching sloped change + add ribbons preserve both colours across every
        -- overlapping boundary cell, even when zero-width tip expansion causes
        -- differing quantized edge signatures (e.g., row 1, columns 1 and 2).
        local dual_lines, dual_hls = rt.rasterize({
          { kind = "change", left_top = 0, left_bottom = 2, right_top = 0, right_bottom = 1 },
          { kind = "add", left_top = 2, left_bottom = 2, right_top = 1, right_bottom = 4 },
        }, 4, 5, palette, "wedge")
        local function cell_hl_at(lines_tbl, hls_tbl, target_row, target_col)
          local line = lines_tbl[target_row + 1]
          local byte_idx = vim.str_byteindex(line, target_col)
          for _, item in ipairs(hls_tbl) do
            if item[1] == target_row and byte_idx >= item[2] and byte_idx < item[3] then
              return item[4]
            end
          end
          return nil
        end
        for _, col in ipairs({ 1, 2 }) do
          local hl_name = cell_hl_at(dual_lines, dual_hls, 1, col)
          assert.is_truthy(
            hl_name and hl_name:find("228833", 1, true) and hl_name:find("3355aa", 1, true)
          )
        end

        -- Partially occupied mixed-colour fallback cells preserve the full union
        -- of occupied sub-cells instead of dropping the secondary ribbon's bits.
        local partial_lines = rt.rasterize({
          { kind = "change", left_top = 0, left_bottom = 1, right_top = 1, right_bottom = 2 },
          { kind = "add", left_top = 1, left_bottom = 1, right_top = 2, right_bottom = 3 },
        }, 3, 4, palette, "wedge")
        local partial_row = partial_lines[2]
        local col1_start = vim.str_byteindex(partial_row, 1)
        local col1_end = vim.str_byteindex(partial_row, 2)
        local col1_char = partial_row:sub(col1_start + 1, col1_end)
        eq(rt.sextant_char(47), col1_char)

        -- Ribbons whose palette entry is nil (cleared diff highlight) are skipped
        -- cleanly instead of drawing normal-fg blocks or overwriting coloured ribbons.
        local no_change_palette = { add = palette.add, delete = palette.delete, change = nil }
        local nil_lines, nil_hls = rt.rasterize({
          { kind = "change", left_top = 0, left_bottom = 2, right_top = 0, right_bottom = 2 },
        }, 3, 2, no_change_palette, "wedge", "│")
        eq(" │ ", nil_lines[1])
        eq(" │ ", nil_lines[2])
        eq("WinSeparator", nil_hls[1][4])
        local overlap_lines, overlap_hls = rt.rasterize({
          { kind = "add", left_top = 0, left_bottom = 2, right_top = 0, right_bottom = 2 },
          { kind = "change", left_top = 0, left_bottom = 2, right_top = 0, right_bottom = 2 },
        }, 3, 2, no_change_palette, "wedge")
        eq("███", overlap_lines[1])
        assert.is_truthy(overlap_hls[1][4]:find("228833", 1, true))

        -- Flat 1-line deletion in wedge style tapers down to a 1/8-cell bottom tip (`▁`)
        -- to blend smoothly into the anchor underline.
        local del_lines = rt.rasterize(
          { { kind = "delete", left_top = 0, left_bottom = 1, right_top = 1, right_bottom = 1 } },
          7,
          2,
          palette,
          "wedge"
        )
        assert.is_truthy(del_lines[1]:find("\226\150\129", 1, true)) -- ▁ (U+2581)

        -- Steep addition and its mirrored deletion in an 8-column wedge divider
        -- keep their anchor columns occupied even when the thin tip crosses a cell boundary.
        local steep_add_lines = rt.rasterize(
          { { kind = "add", left_top = 1, left_bottom = 1, right_top = 9, right_bottom = 10 } },
          8,
          11,
          palette,
          "wedge"
        )
        local steep_add_col0_occupied = false
        for _, line in ipairs(steep_add_lines) do
          if line:sub(1, 1) ~= " " then
            steep_add_col0_occupied = true
            break
          end
        end
        assert.is_true(
          steep_add_col0_occupied,
          "expected steep addition anchor column 0 to stay occupied"
        )

        local steep_del_lines = rt.rasterize(
          { { kind = "delete", left_top = 9, left_bottom = 10, right_top = 1, right_bottom = 1 } },
          8,
          11,
          palette,
          "wedge"
        )
        local steep_del_last_occupied = false
        for _, line in ipairs(steep_del_lines) do
          if line:sub(-1) ~= " " then
            steep_del_last_occupied = true
            break
          end
        end
        assert.is_true(
          steep_del_last_occupied,
          "expected steep deletion anchor column 7 to stay occupied"
        )

        -- Steep width-3 tapered addition and mirrored deletion preserve visible tip
        -- coverage right on the anchor row (row 0) and outermost column (col 0 / col 2).
        local steep_w3_add = rt.rasterize(
          { { kind = "add", left_top = 1, left_bottom = 1, right_top = 4, right_bottom = 5 } },
          3,
          6,
          palette,
          "wedge"
        )
        assert.are_not.equal(" ", steep_w3_add[1]:sub(1, 1))

        local steep_w3_del = rt.rasterize(
          { { kind = "delete", left_top = 4, left_bottom = 5, right_top = 1, right_bottom = 1 } },
          3,
          6,
          palette,
          "wedge"
        )
        assert.are_not.equal(" ", steep_w3_del[1]:sub(-1))

        -- Under `ambiwidth=double`, `wedge` falls back cleanly to single-column `"block"`.
        local orig_ambi = vim.o.ambiwidth
        local ok, err = pcall(function()
          vim.o.ambiwidth = "double"
          eq("block", rt.effective_raster_style("wedge"))
        end)
        vim.o.ambiwidth = orig_ambi
        assert.is_true(ok, err)
      end
    )
  end)

  describe("winhighlight palette resolution", function()
    it("follows window-local winhighlight remaps (e.g., enhanced_diff_hl)", function()
      local tab, win_a = open_scratch_tab()
      vim.cmd("belowright vsplit")
      local win_b = api.nvim_get_current_win()

      api.nvim_set_hl(0, "DiffAdd", { bg = 0x11aa22 })
      api.nvim_set_hl(0, "DiffChange", { bg = 0x2244aa })
      api.nvim_set_hl(0, "DiffviewTestRed", { bg = 0xcc2222 })
      vim.wo[win_a].winhighlight = "DiffAdd:DiffviewTestRed"
      vim.wo[win_b].winhighlight = ""

      local pal = rt.resolve_palette(win_a, win_b)
      eq(0xcc2222, pal.delete.gui)
      eq(0x11aa22, pal.add.gui)
      eq(0x2244aa, pal.change.gui)

      close_tab(tab)
    end)
  end)

  describe("ribbon override groups", function()
    local override_groups = {
      "DiffviewRibbonAdd",
      "DiffviewRibbonChange",
      "DiffviewRibbonDelete",
    }

    local function clear_overrides()
      for _, name in ipairs(override_groups) do
        api.nvim_set_hl(0, name, {})
      end
    end

    before_each(clear_overrides)
    after_each(clear_overrides)

    it("falls back to window-local DiffAdd / DiffChange when unset", function()
      local tab, win_a = open_scratch_tab()
      vim.cmd("belowright vsplit")
      local win_b = api.nvim_get_current_win()

      api.nvim_set_hl(0, "DiffAdd", { bg = 0x11aa22, ctermbg = 2 })
      api.nvim_set_hl(0, "DiffChange", { bg = 0x2244aa, ctermbg = 4 })

      local pal = rt.resolve_palette(win_a, win_b)
      eq(0x11aa22, pal.add.gui)
      eq(2, pal.add.cterm)
      eq(0x11aa22, pal.delete.gui)
      eq(2, pal.delete.cterm)
      eq(0x2244aa, pal.change.gui)
      eq(4, pal.change.cterm)

      close_tab(tab)
    end)

    it("uses DiffviewRibbonAdd / Change / Delete when they have a usable bg", function()
      local tab, win_a = open_scratch_tab()
      vim.cmd("belowright vsplit")
      local win_b = api.nvim_get_current_win()

      api.nvim_set_hl(0, "DiffAdd", { bg = 0x11aa22 })
      api.nvim_set_hl(0, "DiffChange", { bg = 0x2244aa })
      api.nvim_set_hl(0, "DiffviewRibbonAdd", { bg = 0x33ff44, ctermbg = 10 })
      api.nvim_set_hl(0, "DiffviewRibbonChange", { bg = 0x5588ff, ctermbg = 12 })
      api.nvim_set_hl(0, "DiffviewRibbonDelete", { bg = 0xff5566, ctermbg = 9 })

      local pal = rt.resolve_palette(win_a, win_b)
      eq(0x33ff44, pal.add.gui)
      eq(10, pal.add.cterm)
      eq(0x5588ff, pal.change.gui)
      eq(12, pal.change.cterm)
      eq(0xff5566, pal.delete.gui)
      eq(9, pal.delete.cterm)

      close_tab(tab)
    end)

    it("falls back to fg when the override has no bg", function()
      local tab, win_a = open_scratch_tab()
      vim.cmd("belowright vsplit")
      local win_b = api.nvim_get_current_win()

      api.nvim_set_hl(0, "DiffChange", { bg = 0x2244aa })
      api.nvim_set_hl(0, "DiffviewRibbonChange", { fg = 0xdeadbe, ctermfg = 7 })

      local pal = rt.resolve_palette(win_a, win_b)
      eq(0xdeadbe, pal.change.gui)
      eq(7, pal.change.cterm)

      close_tab(tab)
    end)

    it("falls back when the override resolves to an empty group", function()
      local tab, win_a = open_scratch_tab()
      vim.cmd("belowright vsplit")
      local win_b = api.nvim_get_current_win()

      api.nvim_set_hl(0, "DiffChange", { bg = 0x2244aa })
      api.nvim_set_hl(0, "DiffviewRibbonChange", {})

      local pal = rt.resolve_palette(win_a, win_b)
      eq(0x2244aa, pal.change.gui)

      close_tab(tab)
    end)

    it("ignores winhighlight remaps on the override group", function()
      -- The override is read globally, so a per-window remap of
      -- `DiffviewRibbonAdd` must not affect ribbon resolution.
      local tab, win_a = open_scratch_tab()
      vim.cmd("belowright vsplit")
      local win_b = api.nvim_get_current_win()

      api.nvim_set_hl(0, "DiffAdd", { bg = 0x11aa22 })
      api.nvim_set_hl(0, "DiffviewRibbonAdd", { bg = 0x33ff44 })
      api.nvim_set_hl(0, "DiffviewTestAlt", { bg = 0xabcdef })
      vim.wo[win_b].winhighlight = "DiffviewRibbonAdd:DiffviewTestAlt"

      local pal = rt.resolve_palette(win_a, win_b)
      eq(0x33ff44, pal.add.gui)

      close_tab(tab)
    end)

    it("merges GUI-only overrides with the fallback cterm channel", function()
      local tab, win_a = open_scratch_tab()
      vim.cmd("belowright vsplit")
      local win_b = api.nvim_get_current_win()

      api.nvim_set_hl(0, "DiffAdd", { bg = 0x11aa22, ctermbg = 2 })
      api.nvim_set_hl(0, "DiffChange", { bg = 0x2244aa, ctermbg = 4 })
      api.nvim_set_hl(0, "DiffviewRibbonAdd", { bg = 0x33ff44 })
      api.nvim_set_hl(0, "DiffviewRibbonChange", { bg = 0x5588ff })

      local pal = rt.resolve_palette(win_a, win_b)
      eq(0x33ff44, pal.add.gui)
      eq(2, pal.add.cterm)
      eq(0x5588ff, pal.change.gui)
      eq(4, pal.change.cterm)

      close_tab(tab)
    end)

    it("merges cterm-only overrides with the fallback gui channel", function()
      local tab, win_a = open_scratch_tab()
      vim.cmd("belowright vsplit")
      local win_b = api.nvim_get_current_win()

      api.nvim_set_hl(0, "DiffAdd", { bg = 0x11aa22, ctermbg = 2 })
      api.nvim_set_hl(0, "DiffChange", { bg = 0x2244aa, ctermbg = 4 })
      api.nvim_set_hl(0, "DiffviewRibbonAdd", { ctermbg = 10 })
      api.nvim_set_hl(0, "DiffviewRibbonChange", { ctermbg = 12 })

      local pal = rt.resolve_palette(win_a, win_b)
      eq(0x11aa22, pal.add.gui)
      eq(10, pal.add.cterm)
      eq(0x2244aa, pal.change.gui)
      eq(12, pal.change.cterm)

      close_tab(tab)
    end)

    it("keeps a user DiffviewDiffAddAsDelete across a colourscheme rebuild", function()
      local hl = require("diffview.hl")
      local saved = {}
      for _, name in ipairs({ "DiffDelete", "DiffviewDiffAddAsDelete" }) do
        saved[name] = api.nvim_get_hl(0, { name = name, link = true })
      end

      local tab, win_a = open_scratch_tab()
      vim.cmd("belowright vsplit")
      local win_b = api.nvim_get_current_win()

      -- A `DiffDelete` without a background must not replace the user's
      -- delete colour when diffview rebuilds its groups on `ColorScheme`.
      api.nvim_set_hl(0, "DiffDelete", { fg = 0x494d64 })
      api.nvim_set_hl(0, "DiffviewDiffAddAsDelete", { bg = 0x5a2a32 })
      hl.update_diff_hl()
      vim.wo[win_a].winhighlight = "DiffAdd:DiffviewDiffAddAsDelete"
      vim.wo[win_b].winhighlight = ""

      local ok, err = pcall(function()
        eq(0x5a2a32, rt.resolve_palette(win_a, win_b).delete.gui)
      end)

      for name, def in pairs(saved) do
        api.nvim_set_hl(0, name, def)
      end
      close_tab(tab)
      assert.is_true(ok, err)
    end)

    it("applies DiffviewRibbonDelete to delete bands under production winhighlight", function()
      -- `vcs.File` installs `"DiffAdd:DiffviewDiffAdd"` on every real
      -- Diffview pane; only `enhanced_diff_hl` additionally rewrites the
      -- left pane of a 2-way diff to `"DiffAdd:DiffviewDiffAddAsDelete"`.
      -- `DiffviewRibbonDelete` must still pin the delete band in 3-way and
      -- 4-way layouts, and in 2-way with `enhanced_diff_hl` off, so a user
      -- who sets it gets a consistent delete colour across every layout.
      local tab, win_a = open_scratch_tab()
      vim.cmd("belowright vsplit")
      local win_b = api.nvim_get_current_win()

      api.nvim_set_hl(0, "DiffviewDiffAdd", { bg = 0x11aa22, ctermbg = 2 })
      api.nvim_set_hl(0, "DiffviewRibbonAdd", { bg = 0x33ff44, ctermbg = 10 })
      api.nvim_set_hl(0, "DiffviewRibbonDelete", { bg = 0xff5566, ctermbg = 9 })
      vim.wo[win_a].winhighlight = "DiffAdd:DiffviewDiffAdd"
      vim.wo[win_b].winhighlight = "DiffAdd:DiffviewDiffAdd"

      local pal = rt.resolve_palette(win_a, win_b)
      eq(0xff5566, pal.delete.gui)
      eq(9, pal.delete.cterm)
      eq(0x33ff44, pal.add.gui)
      eq(10, pal.add.cterm)

      close_tab(tab)
    end)

    it("preserves enhanced_diff_hl delete colour when the override is unset", function()
      -- `enhanced_diff_hl` relies on a left-window `winhighlight` that remaps
      -- `DiffAdd` to `DiffviewDiffAddAsDelete`; the fallback must still honour
      -- it when `DiffviewRibbonDelete` is not set.
      local tab, win_a = open_scratch_tab()
      vim.cmd("belowright vsplit")
      local win_b = api.nvim_get_current_win()

      api.nvim_set_hl(0, "DiffAdd", { bg = 0x11aa22 })
      api.nvim_set_hl(0, "DiffviewDiffAddAsDelete", { bg = 0xcc2222 })
      vim.wo[win_a].winhighlight = "DiffAdd:DiffviewDiffAddAsDelete"
      vim.wo[win_b].winhighlight = ""

      local pal = rt.resolve_palette(win_a, win_b)
      eq(0xcc2222, pal.delete.gui)
      eq(0x11aa22, pal.add.gui)

      -- Setting the override pins the delete colour independently of the
      -- left window's remap.
      api.nvim_set_hl(0, "DiffviewRibbonDelete", { bg = 0x445566 })
      pal = rt.resolve_palette(win_a, win_b)
      eq(0x445566, pal.delete.gui)
      eq(0x11aa22, pal.add.gui)

      close_tab(tab)
    end)
  end)

  describe("gap style override", function()
    local function clear_gap_style()
      api.nvim_set_hl(0, "DiffviewRibbonGap", {})
    end

    before_each(clear_gap_style)
    after_each(clear_gap_style)

    it("defaults to underdouble GUI + cterm underline when unset", function()
      local style = rt.resolve_gap_style()
      assert.is_true(style.gui.underdouble)
      eq(nil, style.gui.underline)
      eq(nil, style.gui.underdashed)
      eq(nil, style.gui.underdotted)
      eq(nil, style.gui.undercurl)
      assert.is_true(style.cterm.underline)
    end)

    it("honours a GUI underline style on DiffviewRibbonGap", function()
      api.nvim_set_hl(0, "DiffviewRibbonGap", { underline = true })
      local style = rt.resolve_gap_style()
      assert.is_true(style.gui.underline)
      eq(nil, style.gui.underdouble)
      assert.is_true(style.cterm.underline)
    end)

    it("honours all five underline-style keys", function()
      for _, key in ipairs({ "underline", "underdouble", "underdashed", "underdotted", "undercurl" }) do
        api.nvim_set_hl(0, "DiffviewRibbonGap", { [key] = true })
        local style = rt.resolve_gap_style()
        assert.is_true(style.gui[key])
      end
    end)

    it("ignores non-style attributes (bg, fg, sp, bold) on both channels", function()
      -- `nvim_set_hl` mirrors GUI attributes into `cterm` when `cterm` is
      -- omitted, so verify that leaked non-underline keys do not leak onto
      -- either returned channel and neither channel's default is dropped.
      api.nvim_set_hl(0, "DiffviewRibbonGap", {
        bg = 0x112233,
        fg = 0xaabbcc,
        sp = 0xddeeff,
        bold = true,
        italic = true,
      })
      local style = rt.resolve_gap_style()
      assert.is_true(style.gui.underdouble)
      eq(nil, style.gui.bg)
      eq(nil, style.gui.fg)
      eq(nil, style.gui.sp)
      eq(nil, style.gui.bold)
      eq(nil, style.gui.italic)
      assert.is_true(style.cterm.underline)
      eq(nil, style.cterm.bold)
      eq(nil, style.cterm.italic)
    end)

    it("merges GUI-only overrides with the default cterm channel", function()
      -- Use `underdashed` so the `cterm` mirror cannot coincidentally match
      -- the default `underline`; the cterm channel must still fall back.
      api.nvim_set_hl(0, "DiffviewRibbonGap", { underdashed = true, cterm = {} })
      local style = rt.resolve_gap_style()
      assert.is_true(style.gui.underdashed)
      eq(nil, style.gui.underdouble)
      assert.is_true(style.cterm.underline)
      eq(nil, style.cterm.underdashed)
    end)

    it("merges cterm-only overrides with the default GUI channel", function()
      api.nvim_set_hl(0, "DiffviewRibbonGap", { cterm = { undercurl = true } })
      local style = rt.resolve_gap_style()
      -- GUI stays at default underdouble.
      assert.is_true(style.gui.underdouble)
      assert.is_true(style.cterm.undercurl)
      eq(nil, style.cterm.underline)
    end)

    it("falls back to defaults when the group is empty", function()
      api.nvim_set_hl(0, "DiffviewRibbonGap", {})
      local style = rt.resolve_gap_style()
      assert.is_true(style.gui.underdouble)
      assert.is_true(style.cterm.underline)
    end)

    it("produces a DiffviewRibbonGap_ group reflecting the chosen style", function()
      rt.clear_hl_cache()
      api.nvim_set_hl(0, "DiffviewRibbonGap", {
        underline = true,
        cterm = { undercurl = true },
      })
      local palette = require("diffview.scene.connector_ribbons.palette")
      local name = palette.get_gap_line_hl_group({ gui = 0x1f3a1f })
      assert.is_not_nil(name)
      local hl = api.nvim_get_hl(0, { name = name })
      assert.is_true(hl.underline)
      eq(nil, hl.underdouble)
      eq(0x1f3a1f, hl.sp)
      assert.is_true(hl.cterm.undercurl)
      rt.clear_hl_cache()
    end)

    it("combines a custom gap style with gutter bg tint in a single group", function()
      rt.clear_hl_cache()
      api.nvim_set_hl(0, "DiffviewRibbonGap", { undercurl = true })
      local palette = require("diffview.scene.connector_ribbons.palette")
      local name = palette.get_gutter_hl_group({ gui = 0x2244aa, cterm = 4 }, { gui = 0x1f3a1f })
      assert.is_not_nil(name)
      local hl = api.nvim_get_hl(0, { name = name })
      eq(0x2244aa, hl.bg)
      eq(4, hl.ctermbg)
      assert.is_true(hl.undercurl)
      eq(nil, hl.underdouble)
      eq(0x1f3a1f, hl.sp)
      rt.clear_hl_cache()
    end)

    it("refreshes the cached DiffviewRibbonGap_ group when the style changes", function()
      -- Changing `DiffviewRibbonGap` between calls (without clearing the
      -- palette cache) must produce a group whose spec reflects the new
      -- style, so runtime `:hi DiffviewRibbonGap ...` updates take effect.
      rt.clear_hl_cache()
      api.nvim_set_hl(0, "DiffviewRibbonGap", { underline = true })
      local palette = require("diffview.scene.connector_ribbons.palette")
      local name1 = palette.get_gap_line_hl_group({ gui = 0x1f3a1f })
      local hl1 = api.nvim_get_hl(0, { name = name1 })
      assert.is_true(hl1.underline)
      eq(nil, hl1.underdouble)

      api.nvim_set_hl(0, "DiffviewRibbonGap", { undercurl = true })
      local name2 = palette.get_gap_line_hl_group({ gui = 0x1f3a1f })
      local hl2 = api.nvim_get_hl(0, { name = name2 })
      assert.is_true(hl2.undercurl)
      eq(nil, hl2.underline)
      rt.clear_hl_cache()
    end)

    it("recovers correctly on A -> B -> A gap-style transitions", function()
      -- Reverting to a previously used style must re-apply that style's
      -- attributes rather than returning a cached group name whose spec
      -- was overwritten in place by the intermediate style.
      rt.clear_hl_cache()
      local palette = require("diffview.scene.connector_ribbons.palette")
      local gap = { gui = 0x1f3a1f }

      api.nvim_set_hl(0, "DiffviewRibbonGap", { underline = true })
      local name_a1 = palette.get_gap_line_hl_group(gap)
      local hl_a1 = api.nvim_get_hl(0, { name = name_a1 })
      assert.is_true(hl_a1.underline)
      eq(nil, hl_a1.undercurl)

      api.nvim_set_hl(0, "DiffviewRibbonGap", { undercurl = true })
      local name_b = palette.get_gap_line_hl_group(gap)
      local hl_b = api.nvim_get_hl(0, { name = name_b })
      assert.is_true(hl_b.undercurl)
      eq(nil, hl_b.underline)

      api.nvim_set_hl(0, "DiffviewRibbonGap", { underline = true })
      local name_a2 = palette.get_gap_line_hl_group(gap)
      local hl_a2 = api.nvim_get_hl(0, { name = name_a2 })
      assert.is_true(hl_a2.underline)
      eq(nil, hl_a2.undercurl)

      -- Same check for the combined gutter+gap group.
      api.nvim_set_hl(0, "DiffviewRibbonGap", { underline = true })
      local gut_a1 = palette.get_gutter_hl_group({ gui = 0x2244aa, cterm = 4 }, gap)
      local gutter_hl_a1 = api.nvim_get_hl(0, { name = gut_a1 })
      assert.is_true(gutter_hl_a1.underline)
      eq(nil, gutter_hl_a1.undercurl)

      api.nvim_set_hl(0, "DiffviewRibbonGap", { undercurl = true })
      local gut_b = palette.get_gutter_hl_group({ gui = 0x2244aa, cterm = 4 }, gap)
      local gutter_hl_b = api.nvim_get_hl(0, { name = gut_b })
      assert.is_true(gutter_hl_b.undercurl)
      eq(nil, gutter_hl_b.underline)

      api.nvim_set_hl(0, "DiffviewRibbonGap", { underline = true })
      local gut_a2 = palette.get_gutter_hl_group({ gui = 0x2244aa, cterm = 4 }, gap)
      local gutter_hl_a2 = api.nvim_get_hl(0, { name = gut_a2 })
      assert.is_true(gutter_hl_a2.underline)
      eq(nil, gutter_hl_a2.undercurl)

      rt.clear_hl_cache()
    end)
  end)

  describe("layout integration", function()
    it("creates no divider windows when disabled (default)", function()
      local tab, pivot = open_scratch_tab()
      local layout = Diff2Hor({
        a = {
          is_valid = function()
            return false
          end,
        },
        b = {
          is_valid = function()
            return false
          end,
        },
      })
      layout.open_files = noop_async
      layout:create(pivot)

      assert.is_nil(layout.ribbons)
      eq(2, #api.nvim_tabpage_list_wins(tab))

      layout:destroy()
      close_tab(tab)
    end)

    it("creates a narrow divider split between a and b for Diff2Hor and Diff2HorPinned", function()
      config.setup({
        view = {
          connector_ribbons = { enabled = true, style = "halfblock", width = 4 },
        },
      })

      for _, cls in ipairs({ Diff2Hor, Diff2HorPinned }) do
        local tab, pivot = open_scratch_tab()
        local layout = cls({
          a = {
            is_valid = function()
              return false
            end,
          },
          b = {
            is_valid = function()
              return false
            end,
          },
        })
        layout.open_files = noop_async
        layout:create(pivot)

        assert.is_not_nil(layout.ribbons)
        eq(1, #layout.ribbons.slots)
        local slot = layout.ribbons.slots[1]
        assert.is_true(api.nvim_win_is_valid(slot.win))
        eq(3, #api.nvim_tabpage_list_wins(tab))

        -- Divider sits strictly between `a` and `b` horizontally.
        local a_col = api.nvim_win_get_position(layout.a.id)[2]
        local d_col = api.nvim_win_get_position(slot.win)[2]
        local b_col = api.nvim_win_get_position(layout.b.id)[2]
        assert.is_true(a_col < d_col and d_col < b_col)

        -- Divider options keep it narrow, non-diff, and free of gutter chrome.
        -- Total gap `[left_sep, split, right_sep]` equals configured width (4),
        -- so the backing split is `width - 2` (2) columns wide with zero pane occlusion.
        eq(false, vim.wo[slot.win].diff)
        eq(true, vim.wo[slot.win].winfixwidth)
        eq("", vim.wo[slot.win].statuscolumn)
        eq(false, vim.wo[slot.win].number)
        eq(2, api.nvim_win_get_width(slot.win))
        local a_end = a_col + api.nvim_win_get_width(layout.a.id)
        eq(4, b_col - a_end)

        -- Closing the divider window invalidates layout validation.
        assert.is_true(layout:validate().valid)
        api.nvim_win_close(slot.win, true)
        assert.is_false(layout:validate().valid)

        layout:destroy()
        close_tab(tab)
      end
    end)

    it(
      "creates dividers for Diff3Hor, Diff3Mixed, and Diff4Mixed, and none for vertical/single layouts",
      function()
        config.setup({
          view = {
            connector_ribbons = { enabled = true, style = "sextant", width = 3 },
          },
        })

        local dummy = {
          is_valid = function()
            return false
          end,
        }

        -- Diff3Hor: 3 diff wins + 2 dividers = 5 windows.
        do
          local tab, pivot = open_scratch_tab()
          local layout = Diff3Hor({ a = dummy, b = dummy, c = dummy })
          layout.open_files = noop_async
          layout:create(pivot)
          eq(2, #layout.ribbons.slots)
          eq(5, #api.nvim_tabpage_list_wins(tab))
          layout:destroy()
          close_tab(tab)
        end

        -- Diff3Mixed: a | div | c above b (4 windows total, div shares top row with a and c).
        do
          local tab, pivot = open_scratch_tab()
          local layout = Diff3Mixed({ a = dummy, b = dummy, c = dummy })
          layout.open_files = noop_async
          layout:create(pivot)
          eq(1, #layout.ribbons.slots)
          eq(4, #api.nvim_tabpage_list_wins(tab))
          local a_row = api.nvim_win_get_position(layout.a.id)[1]
          local d_row = api.nvim_win_get_position(layout.ribbons.slots[1].win)[1]
          local b_row = api.nvim_win_get_position(layout.b.id)[1]
          eq(a_row, d_row)
          assert.is_true(b_row > d_row)
          layout:destroy()
          close_tab(tab)
        end

        -- Diff4Mixed: a | div1 | d | div2 | c above b (6 windows total).
        do
          local tab, pivot = open_scratch_tab()
          local layout = Diff4Mixed({ a = dummy, b = dummy, c = dummy, d = dummy })
          layout.open_files = noop_async
          layout:create(pivot)
          eq(2, #layout.ribbons.slots)
          eq(6, #api.nvim_tabpage_list_wins(tab))
          layout:destroy()
          close_tab(tab)
        end

        -- Diff2Ver and Diff1 get no dividers.
        for _, item in ipairs({
          { cls = Diff2Ver, opt = { a = dummy, b = dummy }, wins = 2 },
          { cls = Diff1, opt = { b = dummy }, wins = 1 },
        }) do
          local tab, pivot = open_scratch_tab()
          local layout = item.cls(item.opt)
          layout.open_files = noop_async
          layout:create(pivot)
          assert.is_nil(layout.ribbons)
          eq(item.wins, #api.nvim_tabpage_list_wins(tab))
          layout:destroy()
          close_tab(tab)
        end
      end
    )

    it(
      "renders ribbons for live diff buffers, clears for nulled pairs, and bounces focus past dividers",
      function()
        remove_diffopt_entries("filler")
        config.setup({
          view = {
            connector_ribbons = { enabled = true, style = "halfblock", width = 4 },
          },
        })
        api.nvim_set_hl(0, "DiffAdd", { bg = 0x228833 })
        api.nvim_set_hl(0, "DiffChange", { bg = 0x3355aa })

        local tab, pivot = open_scratch_tab()
        local buf_a = make_buf({ "same1", "old_line", "same2", "same3" })
        local buf_b = make_buf({ "same1", "new_line", "extra1", "extra2", "same2", "same3" })

        local layout = Diff2Hor({
          a = {
            is_valid = function()
              return false
            end,
          },
          b = {
            is_valid = function()
              return false
            end,
          },
        })
        layout.open_files = noop_async
        layout:create(pivot)

        api.nvim_win_set_buf(layout.a.id, buf_a)
        api.nvim_win_set_buf(layout.b.id, buf_b)
        layout.a.is_nulled = function()
          return false
        end
        layout.b.is_nulled = function()
          return false
        end

        layout.ribbons:invalidate()
        layout.ribbons:render()

        local slot = layout.ribbons.slots[1]
        local lines = api.nvim_buf_get_lines(slot.buf, 0, -1, false)
        local has_glyph = false
        for _, line in ipairs(lines) do
          if line:match("[^ ]") then
            has_glyph = true
            break
          end
        end
        assert.is_true(has_glyph, "expected divider buffer to contain ribbon glyphs")

        -- Focus bounce: moving from `a` into divider lands on `b`, and vice versa.
        -- On Neovim 0.10 `nvim_set_current_win` returns an error if a `WinEnter`
        -- autocmd redirects the current window (silent on 0.11+), so `pcall` the
        -- call and verify the end state instead of the return.
        api.nvim_set_current_win(layout.a.id)
        pcall(api.nvim_set_current_win, slot.win)
        eq(layout.b.id, api.nvim_get_current_win())
        pcall(api.nvim_set_current_win, slot.win)
        eq(layout.a.id, api.nvim_get_current_win())

        -- Nulled side clears the divider to a single clean vertical separator.
        layout.a.is_nulled = function()
          return true
        end
        layout.ribbons:invalidate()
        layout.ribbons:render()
        lines = api.nvim_buf_get_lines(slot.buf, 0, -1, false)
        for _, line in ipairs(lines) do
          eq("  │ ", line)
        end

        -- Teardown closes both the overlay float and backing split, and deletes augroup.
        local div_win = slot.win
        local float_win = slot.float_win
        local augroup = layout.ribbons.augroup
        layout:teardown_render()
        assert.is_nil(layout.ribbons)
        assert.is_false(api.nvim_win_is_valid(div_win))
        assert.is_false(api.nvim_win_is_valid(float_win))
        local ok_au = pcall(api.nvim_get_autocmds, { group = augroup })
        assert.is_false(ok_au)

        layout:destroy()
        close_tab(tab)
      end
    )

    it("updates ribbons on scroll and recreates dividers cleanly on layout recover", function()
      remove_diffopt_entries("filler")
      config.setup({
        view = {
          connector_ribbons = { enabled = true, style = "sextant", width = 4 },
        },
      })
      api.nvim_set_hl(0, "DiffAdd", { bg = 0x228833 })
      api.nvim_set_hl(0, "DiffChange", { bg = 0x3355aa })

      local lines_a, lines_b = {}, {}
      for i = 1, 60 do
        lines_a[i] = "line " .. i
        lines_b[i] = i == 45 and "CHANGED 45" or ("line " .. i)
      end

      local tab, pivot = open_scratch_tab()
      local buf_a = make_buf(lines_a)
      local buf_b = make_buf(lines_b)

      local layout = Diff2Hor({
        a = {
          is_valid = function()
            return false
          end,
        },
        b = {
          is_valid = function()
            return false
          end,
        },
      })
      layout.open_files = noop_async
      layout:create(pivot)

      api.nvim_win_set_buf(layout.a.id, buf_a)
      api.nvim_win_set_buf(layout.b.id, buf_b)
      layout.a.is_nulled = function()
        return false
      end
      layout.b.is_nulled = function()
        return false
      end

      -- Initially at line 1: hunk at line 45 is below the viewport (separator only).
      layout.ribbons:invalidate()
      layout.ribbons:render()
      local slot = layout.ribbons.slots[1]
      local initial = table.concat(api.nvim_buf_get_lines(slot.buf, 0, -1, false), "")
      eq("", initial:gsub("[ │]", ""))

      -- Scroll both panes down so line 45 enters the viewport and re-render.
      api.nvim_win_call(layout.a.id, function()
        vim.fn.winrestview({ topline = 40, lnum = 45 })
      end)
      api.nvim_win_call(layout.b.id, function()
        vim.fn.winrestview({ topline = 40, lnum = 45 })
      end)
      layout.ribbons:render()
      local scrolled = table.concat(api.nvim_buf_get_lines(slot.buf, 0, -1, false), "")
      assert.is_true(#scrolled:gsub("[ │]", "") > 0)

      -- Closing the divider and calling `recover()` restores a valid 3-window layout
      -- (two diff panes plus one backing divider split).
      api.nvim_win_close(slot.win, true)
      assert.is_false(layout:validate().valid)
      layout:recover()
      assert.is_true(layout:validate().valid)
      eq(3, #api.nvim_tabpage_list_wins(tab))

      layout:destroy()
      close_tab(tab)
    end)

    it("warns once when diffopt contains filler while rendering live ribbons", function()
      config.setup({
        view = {
          connector_ribbons = { enabled = true, style = "halfblock", width = 4 },
        },
      })
      vim.opt.diffopt = { "internal", "filler", "closeoff" }

      local warnings = {}
      local orig_notify = vim.notify
      vim.notify = function(msg, level)
        if level == vim.log.levels.WARN then
          warnings[#warnings + 1] = msg
        end
      end

      local tab, pivot = open_scratch_tab()
      local ok, err = pcall(function()
        local buf_a = make_buf({ "a", "b" })
        local buf_b = make_buf({ "a", "B", "c" })

        local layout = Diff2Hor({
          a = {
            is_valid = function()
              return false
            end,
          },
          b = {
            is_valid = function()
              return false
            end,
          },
        })
        layout.open_files = noop_async
        layout:create(pivot)

        api.nvim_win_set_buf(layout.a.id, buf_a)
        api.nvim_win_set_buf(layout.b.id, buf_b)
        layout.a.is_nulled = function()
          return false
        end
        layout.b.is_nulled = function()
          return false
        end

        -- First live render warns once; subsequent renders do not repeat.
        layout.ribbons:invalidate()
        layout.ribbons:render()
        layout.ribbons:invalidate()
        layout.ribbons:render()
        eq(1, #warnings)
        assert.is_truthy(warnings[1]:find("filler", 1, true))

        -- Removing and re-adding `filler` resets the one-shot guard.
        remove_diffopt_entries("filler")
        layout.ribbons:invalidate()
        layout.ribbons:render()
        eq(1, #warnings)

        vim.opt.diffopt:append("filler")
        layout.ribbons:invalidate()
        layout.ribbons:render()
        eq(2, #warnings)

        layout:destroy()
      end)

      vim.notify = orig_notify
      close_tab(tab)
      assert.is_true(ok, err)
    end)

    it("automatically refreshes ribbons when folds open without changing topline", function()
      remove_diffopt_entries("filler")
      config.setup({
        view = {
          connector_ribbons = { enabled = true, style = "halfblock", width = 4 },
        },
      })
      api.nvim_set_hl(0, "DiffAdd", { bg = 0x228833 })
      api.nvim_set_hl(0, "DiffChange", { bg = 0x3355aa })

      local lines_a, lines_b = {}, {}
      for i = 1, 100 do
        lines_a[i] = "line " .. i
        lines_b[i] = i == 80 and "CHANGED 80" or ("line " .. i)
      end

      local tab, pivot = open_scratch_tab()
      local buf_a = make_buf(lines_a)
      local buf_b = make_buf(lines_b)

      local layout = Diff2Hor({
        a = {
          is_valid = function()
            return false
          end,
        },
        b = {
          is_valid = function()
            return false
          end,
        },
      })
      layout.open_files = noop_async
      layout:create(pivot)

      api.nvim_win_set_buf(layout.a.id, buf_a)
      api.nvim_win_set_buf(layout.b.id, buf_b)
      layout.a.is_nulled = function()
        return false
      end
      layout.b.is_nulled = function()
        return false
      end

      -- Fold lines 5..75 on both windows so line 80 sits inside the viewport.
      for _, wid in ipairs({ layout.a.id, layout.b.id }) do
        api.nvim_win_call(wid, function()
          vim.wo.foldmethod = "manual"
          vim.wo.foldenable = true
          vim.cmd("5,75fold")
        end)
      end

      vim.cmd("redraw")
      layout.ribbons:invalidate()
      layout.ribbons:render()
      local slot = layout.ribbons.slots[1]
      local before = table.concat(api.nvim_buf_get_lines(slot.buf, 0, -1, false), "")
      assert.is_true(#before:gsub("[ │]", "") > 0, "expected visible ribbon while fold is closed")

      -- Opening folds keeps topline = 1 but pushes line 80 off-screen; redraw
      -- triggers the decoration provider to schedule an automatic refresh.
      for _, wid in ipairs({ layout.a.id, layout.b.id }) do
        api.nvim_win_call(wid, function()
          vim.cmd("normal! zR")
        end)
      end
      vim.cmd("redraw")
      vim.wait(200, function()
        local cur = table.concat(api.nvim_buf_get_lines(slot.buf, 0, -1, false), "")
        return cur:gsub("[ │]", "") == ""
      end, 10)
      local after = table.concat(api.nvim_buf_get_lines(slot.buf, 0, -1, false), "")
      eq("", after:gsub("[ │]", ""))

      layout:destroy()
      close_tab(tab)
    end)

    it(
      "names divider buffers with diffview:// so session cleanup closes stale divider tabs",
      function()
        remove_diffopt_entries("filler")
        config.setup({
          view = {
            connector_ribbons = { enabled = true, style = "halfblock", width = 4 },
          },
        })

        -- Keep a normal user tab open so `session.cleanup` can close the stale tab.
        local user_tab = api.nvim_get_current_tabpage()
        local stale_tab, pivot = open_scratch_tab()
        local layout = Diff2Hor({
          a = {
            is_valid = function()
              return false
            end,
          },
          b = {
            is_valid = function()
              return false
            end,
          },
        })
        layout.open_files = noop_async
        layout:create(pivot)

        local div_buf = layout.ribbons.slots[1].split_buf
        assert.is_truthy(api.nvim_buf_get_name(div_buf):match("^diffview://connector/"))

        -- Simulate a session-restored stale diffview tab containing diffview://
        -- buffers plus the restored divider buffer (no live view marker on tab).
        local stale_a = api.nvim_create_buf(false, true)
        pcall(api.nvim_buf_set_name, stale_a, "diffview://stale_test_a")
        local stale_b = api.nvim_create_buf(false, true)
        pcall(api.nvim_buf_set_name, stale_b, "diffview://stale_test_b")
        api.nvim_win_set_buf(layout.a.id, stale_a)
        api.nvim_win_set_buf(layout.b.id, stale_b)

        session.cleanup()
        assert.is_false(api.nvim_tabpage_is_valid(stale_tab))
        assert.is_true(api.nvim_tabpage_is_valid(user_tab))

        layout:destroy()
      end
    )

    it(
      "unregisters the fold decoration provider on destroy, clamps narrow widths, and skips inactive tabs",
      function()
        remove_diffopt_entries("filler")
        config.setup({
          view = {
            connector_ribbons = { enabled = true, style = "halfblock", width = 4 },
          },
        })

        local tab, pivot = open_scratch_tab()
        local layout = Diff2Hor({
          a = {
            is_valid = function()
              return false
            end,
          },
          b = {
            is_valid = function()
              return false
            end,
          },
        })
        layout.open_files = noop_async
        layout:create(pivot)

        assert.is_true(rt.is_fold_provider_installed())

        -- Clamp check: a 24-column row with two panes and width 12 clamps down
        -- to leave room for the diff panes.
        local narrow_layout = {
          a = {
            id = layout.a.id,
            is_valid = function()
              return true
            end,
          },
          b = {
            id = layout.b.id,
            is_valid = function()
              return true
            end,
          },
        }
        local orig_width = api.nvim_win_get_width
        api.nvim_win_get_width = function()
          return 12
        end
        local ok_w, clamped = pcall(rt.clamped_divider_width, narrow_layout, { { "a", "b" } }, 12)
        api.nvim_win_get_width = orig_width
        assert.is_true(ok_w)
        eq(4, clamped)

        -- Switching to another tab and restoring `filler` does not trigger a
        -- background render or warning for the inactive ribbon tab.
        local warnings = {}
        local orig_notify = vim.notify
        vim.notify = function(msg, level)
          if level == vim.log.levels.WARN then
            warnings[#warnings + 1] = msg
          end
        end

        local other_tab = open_scratch_tab()
        vim.opt.diffopt:append("filler")
        layout.ribbons:invalidate()
        layout.ribbons:render()
        vim.notify = orig_notify
        eq(0, #warnings)

        close_tab(other_tab)
        layout:destroy()
        assert.is_false(rt.is_fold_provider_installed())
        close_tab(tab)
      end
    )

    it("renders width=1 directly over the single separator with no extra split", function()
      remove_diffopt_entries("filler")
      config.setup({
        view = {
          connector_ribbons = { enabled = true, style = "halfblock", width = 1 },
        },
      })
      api.nvim_set_hl(0, "DiffAdd", { bg = 0x228833 })
      api.nvim_set_hl(0, "DiffChange", { bg = 0x3355aa })

      local tab, pivot = open_scratch_tab()
      local buf_a = make_buf({ "same", "old" })
      local buf_b = make_buf({ "same", "new", "added" })

      local layout = Diff2Hor({
        a = {
          is_valid = function()
            return false
          end,
        },
        b = {
          is_valid = function()
            return false
          end,
        },
      })
      layout.open_files = noop_async
      layout:create(pivot)

      -- Only 2 normal windows (no extra split), total gap between a and b is 1 column.
      local slot = layout.ribbons.slots[1]
      assert.is_false(slot.uses_split)
      assert.is_nil(slot.win)
      eq(2, #api.nvim_tabpage_list_wins(tab))

      api.nvim_win_set_buf(layout.a.id, buf_a)
      api.nvim_win_set_buf(layout.b.id, buf_b)
      layout.a.is_nulled = function()
        return false
      end
      layout.b.is_nulled = function()
        return false
      end

      layout.ribbons:invalidate()
      layout.ribbons:render()

      assert.is_true(slot.float_win and api.nvim_win_is_valid(slot.float_win))
      eq(1, api.nvim_win_get_width(slot.float_win))
      local a_end = api.nvim_win_get_position(layout.a.id)[2] + api.nvim_win_get_width(layout.a.id)
      eq(a_end, api.nvim_win_get_position(slot.float_win)[2])

      layout:destroy()
      close_tab(tab)
    end)

    it(
      "normalises width=2 (and clamped-to-2) to 1 column so pane content is never occluded",
      function()
        remove_diffopt_entries("filler")
        config.setup({
          view = {
            connector_ribbons = { enabled = true, style = "halfblock", width = 2 },
          },
        })
        api.nvim_set_hl(0, "DiffAdd", { bg = 0x228833 })
        api.nvim_set_hl(0, "DiffChange", { bg = 0x3355aa })

        local tab, pivot = open_scratch_tab()
        local buf_a = make_buf({ "same", "old" })
        local buf_b = make_buf({ "same", "new" })

        local layout = Diff2Hor({
          a = {
            is_valid = function()
              return false
            end,
          },
          b = {
            is_valid = function()
              return false
            end,
          },
        })
        layout.open_files = noop_async
        layout:create(pivot)

        local slot = layout.ribbons.slots[1]
        assert.is_false(slot.uses_split)
        eq(1, slot.target_width)

        api.nvim_win_set_buf(layout.a.id, buf_a)
        api.nvim_win_set_buf(layout.b.id, buf_b)
        layout.a.is_nulled = function()
          return false
        end
        layout.b.is_nulled = function()
          return false
        end

        layout.ribbons:invalidate()
        layout.ribbons:render()

        local a_end = api.nvim_win_get_position(layout.a.id)[2]
          + api.nvim_win_get_width(layout.a.id)
        local b_col = api.nvim_win_get_position(layout.b.id)[2]
        eq(1, api.nvim_win_get_width(slot.float_win))
        eq(a_end, api.nvim_win_get_position(slot.float_win)[2])
        assert.is_true(api.nvim_win_get_position(slot.float_win)[2] + 1 <= b_col)

        -- Clamping to 2 on a 22-column row (2 panes * 10 min = 20 -> 2 remaining)
        -- also normalises to 1.
        local orig_width = api.nvim_win_get_width
        api.nvim_win_get_width = function()
          return 11
        end
        local ok_w, clamped = pcall(rt.clamped_divider_width, layout, { { "a", "b" } }, 4)
        api.nvim_win_get_width = orig_width
        assert.is_true(ok_w)
        eq(1, clamped)

        layout:destroy()
        close_tab(tab)
      end
    )

    it(
      "excludes nulled windows from 3-way hunk computation so surviving panes diff cleanly",
      function()
        remove_diffopt_entries("filler")
        config.setup({
          view = {
            connector_ribbons = { enabled = true, style = "halfblock", width = 3 },
          },
        })
        api.nvim_set_hl(0, "DiffAdd", { bg = 0x228833 })
        api.nvim_set_hl(0, "DiffChange", { bg = 0x3355aa })

        local tab, pivot = open_scratch_tab()
        local buf_null = make_buf({ "" })
        local buf_b = make_buf({ "one", "old", "three" })
        local buf_c = make_buf({ "one", "new", "three" })

        local dummy = {
          is_valid = function()
            return false
          end,
        }
        local layout = Diff3Hor({ a = dummy, b = dummy, c = dummy })
        layout.open_files = noop_async
        layout:create(pivot)

        api.nvim_win_set_buf(layout.a.id, buf_null)
        api.nvim_win_set_buf(layout.b.id, buf_b)
        api.nvim_win_set_buf(layout.c.id, buf_c)
        layout.a.is_nulled = function()
          return true
        end
        layout.b.is_nulled = function()
          return false
        end
        layout.c.is_nulled = function()
          return false
        end

        layout.ribbons:invalidate()
        layout.ribbons:render()

        -- Slot 1 (`a | b`) touches nulled `a` -> separator only.
        local s1_lines = api.nvim_buf_get_lines(layout.ribbons.slots[1].buf, 0, 3, false)
        eq(" │ ", s1_lines[1])
        eq(" │ ", s1_lines[2])
        eq(" │ ", s1_lines[3])

        -- Slot 2 (`b | c`) diffs only `b` vs `c` -> only line 2 has a ribbon!
        local s2_lines = api.nvim_buf_get_lines(layout.ribbons.slots[2].buf, 0, 3, false)
        eq(" │ ", s2_lines[1])
        eq("███", s2_lines[2])
        eq(" │ ", s2_lines[3])

        layout:destroy()
        close_tab(tab)
      end
    )

    it(
      "clears inherited diff options on overlay windows created from a focused diff pane",
      function()
        vim.opt.diffopt = { "internal", "closeoff" }
        config.setup({
          view = {
            connector_ribbons = { enabled = true, style = "halfblock", width = 3 },
          },
        })
        api.nvim_set_hl(0, "DiffAdd", { bg = 0x228833 })
        api.nvim_set_hl(0, "DiffChange", { bg = 0x3355aa })

        local tab, pivot = open_scratch_tab()
        local buf_a = make_buf({ "same 1", "old line", "same 2" })
        local buf_b = make_buf({ "same 1", "new line", "same 2" })

        local layout = Diff2Hor({
          a = {
            is_valid = function()
              return false
            end,
          },
          b = {
            is_valid = function()
              return false
            end,
          },
        })
        layout.open_files = noop_async
        layout:create(pivot)

        api.nvim_win_set_buf(layout.a.id, buf_a)
        api.nvim_win_set_buf(layout.b.id, buf_b)
        layout.a.is_nulled = function()
          return false
        end
        layout.b.is_nulled = function()
          return false
        end

        -- Focus pane `a` and enable diff mode via `vim.wo` (which can set the
        -- default `diff` option inherited by `nvim_open_win`).
        api.nvim_set_current_win(layout.a.id)
        vim.wo[layout.a.id].diff = true
        vim.wo[layout.b.id].diff = true
        vim.cmd("diffupdate")

        layout.ribbons:invalidate()
        layout.ribbons:render()

        local slot = layout.ribbons.slots[1]
        assert.is_true(slot.float_win and api.nvim_win_is_valid(slot.float_win))
        assert.is_false(vim.wo[slot.float_win].diff)
        assert.is_false(vim.wo[slot.float_win].scrollbind)
        assert.is_false(vim.wo[slot.float_win].cursorbind)
        assert.is_false(vim.wo[slot.float_win].foldenable)

        -- Unchanged lines in the diff panes remain unhighlighted (`diff_hlID == 0`).
        api.nvim_win_call(layout.a.id, function()
          eq(0, vim.fn.diff_hlID(1, 1))
          assert.is_true(vim.fn.diff_hlID(2, 1) > 0)
          eq(0, vim.fn.diff_hlID(3, 1))
        end)

        -- Reset global default `'diff'` option so later tests start clean.
        vim.go.diff = false
        layout:destroy()
        close_tab(tab)
      end
    )

    it("closes the overlay instead of stretching when an intervening split is opened", function()
      remove_diffopt_entries("filler")
      config.setup({
        view = {
          connector_ribbons = { enabled = true, style = "halfblock", width = 3 },
        },
      })
      api.nvim_set_hl(0, "DiffAdd", { bg = 0x228833 })
      api.nvim_set_hl(0, "DiffChange", { bg = 0x3355aa })

      local tab, pivot = open_scratch_tab()
      local buf_a = make_buf({ "same", "old" })
      local buf_b = make_buf({ "same", "new" })

      local layout = Diff2Hor({
        a = {
          is_valid = function()
            return false
          end,
        },
        b = {
          is_valid = function()
            return false
          end,
        },
      })
      layout.open_files = noop_async
      layout:create(pivot)

      api.nvim_win_set_buf(layout.a.id, buf_a)
      api.nvim_win_set_buf(layout.b.id, buf_b)
      layout.a.is_nulled = function()
        return false
      end
      layout.b.is_nulled = function()
        return false
      end

      layout.ribbons:invalidate()
      layout.ribbons:render()

      local slot = layout.ribbons.slots[1]
      assert.is_true(slot.float_win and api.nvim_win_is_valid(slot.float_win))
      eq(3, api.nvim_win_get_width(slot.float_win))

      -- Open an intervening split to the left of `b` (between divider and `b`).
      local extra_win
      api.nvim_win_call(layout.b.id, function()
        vim.cmd("aboveleft vsplit")
        extra_win = api.nvim_get_current_win()
      end)

      layout.ribbons:render()
      assert.is_nil(slot.float_win)

      -- Closing the intervening split restores exact adjacency and the 3-col overlay.
      api.nvim_win_close(extra_win, true)
      layout.ribbons:render()
      assert.is_true(slot.float_win and api.nvim_win_is_valid(slot.float_win))
      eq(3, api.nvim_win_get_width(slot.float_win))

      layout:destroy()
      close_tab(tab)
    end)

    it(
      "falls back to separator-only ribbons without E36 when winminwidth prevents backing splits",
      function()
        remove_diffopt_entries("filler")
        config.setup({
          view = {
            connector_ribbons = { enabled = true, style = "halfblock", width = 3 },
          },
        })
        api.nvim_set_hl(0, "DiffAdd", { bg = 0x228833 })
        api.nvim_set_hl(0, "DiffChange", { bg = 0x3355aa })

        local orig_wmw = vim.o.winminwidth
        local tab, pivot = open_scratch_tab()
        local ok, err = pcall(function()
          vim.o.winminwidth = 16
          local dummy = {
            is_valid = function()
              return false
            end,
          }
          local layout = Diff3Hor({ a = dummy, b = dummy, c = dummy })
          layout.open_files = noop_async
          layout:create(pivot)

          eq(2, #layout.ribbons.slots)
          for _, slot in ipairs(layout.ribbons.slots) do
            assert.is_false(slot.uses_split)
            eq(1, slot.target_width)
            assert.is_nil(slot.win)
            assert.is_nil(slot.split_buf)
          end
          -- Only the 3 diff panes exist (no extra split windows or E36).
          eq(3, #api.nvim_tabpage_list_wins(tab))

          layout:destroy()
        end)
        vim.o.winminwidth = orig_wmw
        close_tab(tab)
        assert.is_true(ok, err)
      end
    )

    it(
      "does not re-run teardown_render on inactive cached layouts during StandardView:close()",
      function()
        local StandardView = require("diffview.scene.views.standard.standard_view").StandardView
        local active_torn = 0
        local cached_inline_torn = 0
        local cached_ribbon_destroyed = 0

        local fake_active = {
          teardown_render = function()
            active_torn = active_torn + 1
          end,
        }
        local fake_cached_inline = {
          teardown_render = function()
            cached_inline_torn = cached_inline_torn + 1
          end,
        }
        local fake_cached_ribbon_layout = {
          ribbons = {
            destroy = function()
              cached_ribbon_destroyed = cached_ribbon_destroyed + 1
            end,
          },
          teardown_render = function()
            error("should not call teardown_render on inactive cached layout")
          end,
        }

        local fake_view = {
          cur_layout = fake_active,
          layouts = {
            active = fake_active,
            inline = fake_cached_inline,
            other = fake_cached_ribbon_layout,
          },
          panel = { destroy = function() end },
          closing = { send = function() end },
          _global_callbacks = {},
          emitter = { clear = function() end },
        }

        StandardView.close(fake_view)
        eq(1, active_torn)
        eq(0, cached_inline_torn)
        eq(1, cached_ribbon_destroyed)
        assert.is_nil(fake_cached_ribbon_layout.ribbons)
      end
    )

    it(
      "tints line-number gutters with window-scoped number_hl_group extmarks and clears on destroy",
      function()
        vim.opt.diffopt:remove("filler")
        config.setup({
          view = {
            connector_ribbons = { enabled = true, style = "halfblock", width = 3 },
          },
        })
        api.nvim_set_hl(0, "DiffAdd", { bg = 0x228833 })
        api.nvim_set_hl(0, "DiffChange", { bg = 0x3355aa })

        local tab, pivot = open_scratch_tab()
        local buf_a = make_buf({ "same", "old line", "removed", "tail" })
        local buf_b = make_buf({ "same", "new line", "tail", "added" })

        local layout = Diff2Hor({
          a = {
            is_valid = function()
              return false
            end,
          },
          b = {
            is_valid = function()
              return false
            end,
          },
        })
        layout.open_files = noop_async
        layout:create(pivot)

        api.nvim_win_set_buf(layout.a.id, buf_a)
        api.nvim_win_set_buf(layout.b.id, buf_b)
        layout.a.is_nulled = function()
          return false
        end
        layout.b.is_nulled = function()
          return false
        end

        layout.ribbons:invalidate()
        layout.ribbons:render()

        local ns = layout.ribbons._gutter_ns
        local marks_a = api.nvim_buf_get_extmarks(buf_a, ns, 0, -1, { details = true })
        local marks_b = api.nvim_buf_get_extmarks(buf_b, ns, 0, -1, { details = true })

        -- `buf_a` lines 2 (`change`) and 3 (`delete`) get gutter tints, plus line 4
        -- (`tail`) gets a 0-line gap underline anchoring the EOF addition `added`.
        eq(4, #marks_a)
        eq(1, marks_a[1][2]) -- 0-indexed row 1 (line 2)
        assert.is_truthy(marks_a[1][4].number_hl_group:match("^DiffviewRibbonGutter_"))
        eq(2, marks_a[2][2]) -- 0-indexed row 2 (line 3)
        assert.is_truthy(marks_a[2][4].number_hl_group:match("^DiffviewRibbonGutter_"))
        eq(3, marks_a[3][2]) -- 0-indexed row 3 (line 4, gap anchor)
        assert.is_truthy(marks_a[3][4].number_hl_group:match("^DiffviewRibbonGutter_"))
        eq(3, marks_a[4][2])
        assert.is_truthy(marks_a[4][4].hl_group:match("^DiffviewRibbonGap_"))
        assert.is_true(marks_a[4][4].hl_eol)

        -- `buf_b` line 2 combines a change tint and deletion anchor; line 4 gets an add tint.
        eq(3, #marks_b)
        eq(1, marks_b[1][2])
        eq(1, marks_b[2][2])
        eq(3, marks_b[3][2])
        assert.is_truthy(marks_b[3][4].number_hl_group:match("^DiffviewRibbonGutter_"))

        -- Unchanged line 1 has no gutter extmark.
        eq(0, #api.nvim_buf_get_extmarks(buf_a, ns, { 0, 0 }, { 0, -1 }, {}))

        -- Window scoping tracks only the layout's diff windows (no leakage to other
        -- windows). The stable `nvim_win_add_ns`/`nvim__ns_set` pair that drives
        -- `_sync_gutter_scope` is absent on Neovim 0.10, where the method short-circuits
        -- to the shared-namespace fallback and `_gutter_scoped_wins` stays empty.
        local win_scope_supported = api.nvim_win_add_ns ~= nil or api["nvim__ns_set"] ~= nil
        if win_scope_supported then
          assert.is_true(layout.ribbons._gutter_scoped_wins[layout.a.id])
          assert.is_true(layout.ribbons._gutter_scoped_wins[layout.b.id])
        end

        -- Destroying ribbons clears all gutter extmarks from both buffers.
        layout:destroy()
        eq(0, #api.nvim_buf_get_extmarks(buf_a, ns, 0, -1, {}))
        eq(0, #api.nvim_buf_get_extmarks(buf_b, ns, 0, -1, {}))
        close_tab(tab)
      end
    )

    it("delegates slot rendering and teardown through the renderer backend interface", function()
      vim.opt.diffopt:remove("filler")
      config.setup({
        view = {
          connector_ribbons = { enabled = true, style = "halfblock", width = 3 },
        },
      })
      api.nvim_set_hl(0, "DiffAdd", { bg = 0x228833 })
      api.nvim_set_hl(0, "DiffChange", { bg = 0x3355aa })

      local tab, pivot = open_scratch_tab()
      local buf_a = make_buf({ "same", "old" })
      local buf_b = make_buf({ "same", "new" })
      local layout = Diff2Hor({
        a = {
          is_valid = function()
            return false
          end,
        },
        b = {
          is_valid = function()
            return false
          end,
        },
      })
      layout.open_files = noop_async
      layout:create(pivot)

      api.nvim_win_set_buf(layout.a.id, buf_a)
      api.nvim_win_set_buf(layout.b.id, buf_b)
      layout.a.is_nulled = function()
        return false
      end
      layout.b.is_nulled = function()
        return false
      end

      local rendered = 0
      local destroyed = 0
      local orig_unicode = rt.renderers.unicode
      local spy_renderer = {
        name = "spy",
        render_slot = function(ctx)
          rendered = rendered + 1
          assert.is_false(ctx.is_empty)
          assert.is_true(#ctx.ribbons >= 1)
          orig_unicode.render_slot(ctx)
        end,
        destroy_slot = function(slot)
          destroyed = destroyed + 1
          orig_unicode.destroy_slot(slot)
        end,
      }
      rt.renderers.halfblock = spy_renderer

      local ok, err = pcall(function()
        layout.ribbons:invalidate()
        layout.ribbons:render()
        eq(1, rendered)
        layout:destroy()
        eq(1, destroyed)
      end)
      rt.renderers.halfblock = nil
      close_tab(tab)
      assert.is_true(ok, err)
    end)

    it("aligns the winbar divider column with the centred ribbon divider below", function()
      local tab, pivot = open_scratch_tab()
      local orig_diffopt = vim.o.diffopt
      vim.opt.diffopt = { "internal", "closeoff" }
      config.setup({
        view = {
          connector_ribbons = { enabled = true, style = "halfblock", width = 5 },
        },
      })

      local buf_a = make_buf({ "same", "old", "tail" })
      local buf_b = make_buf({ "same", "new", "tail" })
      local layout = Diff2Hor({
        a = {
          is_valid = function()
            return false
          end,
        },
        b = {
          is_valid = function()
            return false
          end,
        },
      })
      layout.open_files = noop_async
      layout:create(pivot)

      api.nvim_win_set_buf(layout.a.id, buf_a)
      api.nvim_win_set_buf(layout.b.id, buf_b)
      layout.a.is_nulled = function()
        return false
      end
      layout.b.is_nulled = function()
        return false
      end
      vim.wo[layout.a.id].winbar = "left-context"
      vim.wo[layout.b.id].winbar = "right-context"

      layout.ribbons:invalidate()
      layout.ribbons:render()
      vim.cmd("redrawstatus!")
      vim.cmd("redraw!")

      local slot = layout.ribbons.slots[1]
      local div_info = vim.fn.getwininfo(slot.win)[1]
      local ocfg = api.nvim_win_get_config(slot.float_win)
      -- Overlay covers the winbar row plus all text rows (`div_info.height + 1`).
      eq(div_info.winrow - 1, ocfg.row)
      eq(div_info.height + 1, ocfg.height)

      local ov_lines = api.nvim_buf_get_lines(slot.buf, 0, 2, false)
      -- Row 0 is the winbar cap with centred separator at col 2 (`math.floor(5 / 2)`).
      eq("  │  ", ov_lines[1])

      -- Live screen columns on the winbar row and the unchanged first text row
      -- both render `│` at the exact same screen column (`ocfg.col + 3`, 1-based).
      local sep_screen_col = ocfg.col + 3
      eq("│", vim.fn.screenstring(div_info.winrow, sep_screen_col))
      eq("│", vim.fn.screenstring(div_info.winrow + 1, sep_screen_col))
      -- Left edge of the divider on the winbar row no longer shows an off-centre `│`.
      eq(" ", vim.fn.screenstring(div_info.winrow, ocfg.col + 1))

      layout:destroy()
      vim.o.diffopt = orig_diffopt
      close_tab(tab)
    end)

    it(
      "draws thin coloured gap underlines on 0-line insertion/deletion anchor lines and combines with gutter tints",
      function()
        local tab, pivot = open_scratch_tab()
        local orig_diffopt = vim.o.diffopt
        vim.opt.diffopt = { "internal", "closeoff" }
        config.setup({
          view = {
            connector_ribbons = { enabled = true, style = "halfblock", width = 3 },
          },
        })

        -- Pure addition after line 1 (`new_add`), pure deletion after line 2 (`del_only`),
        -- and an unequal 2->1 change (`old1`, `old2` -> `changed1`) whose trailing delete
        -- anchors on the changed right line itself.
        local buf_a = make_buf({ "a1", "a2", "del_only", "a3", "old1", "old2", "tail" })
        local buf_b = make_buf({ "a1", "new_add", "a2", "a3", "changed1", "tail" })
        local layout = Diff2Hor({
          a = {
            is_valid = function()
              return false
            end,
          },
          b = {
            is_valid = function()
              return false
            end,
          },
        })
        layout.open_files = noop_async
        layout:create(pivot)

        api.nvim_win_set_buf(layout.a.id, buf_a)
        api.nvim_win_set_buf(layout.b.id, buf_b)
        layout.a.is_nulled = function()
          return false
        end
        layout.b.is_nulled = function()
          return false
        end
        api.nvim_set_hl(0, "DiffAdd", { bg = 0x1f3a1f })
        api.nvim_set_hl(0, "DiffChange", { bg = 0x1f2f4a })
        api.nvim_set_hl(0, "DiffviewDiffAddAsDelete", { bg = 0x4a1f1f })
        vim.wo[layout.a.id].winhighlight = "DiffAdd:DiffviewDiffAddAsDelete"

        layout.ribbons:invalidate()
        layout.ribbons:render()

        local ns = layout.ribbons._gutter_ns
        local marks_a = api.nvim_buf_get_extmarks(buf_a, ns, 0, -1, { details = true })
        local marks_b = api.nvim_buf_get_extmarks(buf_b, ns, 0, -1, { details = true })
        local by_row_a, by_row_b = {}, {}
        for _, m in ipairs(marks_a) do
          local row = m[2] + 1
          by_row_a[row] = vim.tbl_extend("force", by_row_a[row] or {}, m[4])
        end
        for _, m in ipairs(marks_b) do
          local row = m[2] + 1
          by_row_b[row] = vim.tbl_extend("force", by_row_b[row] or {}, m[4])
        end

        -- Left line 1 (`a1`) anchors pure addition `new_add` with a composable green double underline.
        assert.is_not_nil(by_row_a[1])
        assert.is_nil(by_row_a[1].line_hl_group)
        assert.is_not_nil(by_row_a[1].hl_group)
        assert.is_true(by_row_a[1].hl_eol)
        local add_gap_hl = api.nvim_get_hl(0, { name = by_row_a[1].hl_group })
        assert.is_true(add_gap_hl.underdouble)
        eq(0x1f3a1f, add_gap_hl.sp)

        -- Right line 3 (`a2`) anchors pure deletion `del_only` with a composable red double underline.
        assert.is_not_nil(by_row_b[3])
        assert.is_nil(by_row_b[3].line_hl_group)
        assert.is_not_nil(by_row_b[3].hl_group)
        assert.is_true(by_row_b[3].hl_eol)
        local del_gap_hl = api.nvim_get_hl(0, { name = by_row_b[3].hl_group })
        assert.is_true(del_gap_hl.underdouble)
        eq(0x4a1f1f, del_gap_hl.sp)

        -- Right line 5 (`changed1`) has BOTH blue `DiffChange` gutter tint AND red
        -- trailing-deletion gap underline combined on `number_hl_group` + `hl_group`.
        assert.is_not_nil(by_row_b[5])
        assert.is_not_nil(by_row_b[5].number_hl_group)
        assert.is_not_nil(by_row_b[5].hl_group)
        assert.is_true(by_row_b[5].hl_eol)
        local combo_num_hl = api.nvim_get_hl(0, { name = by_row_b[5].number_hl_group })
        eq(0x1f2f4a, combo_num_hl.bg)
        assert.is_true(combo_num_hl.underdouble)
        eq(0x4a1f1f, combo_num_hl.sp)

        -- Anchor underlines and combined tints must stop before the next line's gutter.
        local saved_winopts = {}
        for _, win in ipairs({ layout.a.id, layout.b.id }) do
          saved_winopts[win] = {}
          for _, opt in ipairs({
            "number",
            "relativenumber",
            "signcolumn",
            "cursorline",
            "cursorcolumn",
          }) do
            saved_winopts[win][opt] = vim.wo[win][opt]
          end
          vim.wo[win].number = true
          vim.wo[win].relativenumber = true
          vim.wo[win].signcolumn = "yes"
          vim.wo[win].cursorline = false
          vim.wo[win].cursorcolumn = false
        end
        vim.cmd("redraw!")
        local function number_attr(win, lnum)
          local pos = vim.fn.screenpos(win, lnum, 1)
          return vim.fn.screenattr(pos.row, pos.col - 2)
        end
        eq(number_attr(layout.a.id, 4), number_attr(layout.a.id, 2))
        eq(number_attr(layout.b.id, 4), number_attr(layout.b.id, 6))
        assert.are_not.equal(number_attr(layout.b.id, 4), number_attr(layout.b.id, 5))
        for win, opts in pairs(saved_winopts) do
          for opt, value in pairs(opts) do
            vim.wo[win][opt] = value
          end
        end

        -- Composable gap underline preserves lower-priority `line_hl_group` backgrounds
        -- (e.g., breakpoint or GitSigns line highlights) instead of clobbering them.
        local bg_ns = api.nvim_create_namespace("diffview_test_gap_bg")
        api.nvim_set_hl(0, "DiffviewTestLineBg", { bg = 0x112233 })
        api.nvim_set_hl(0, "DiffviewTestLineBgCombo", {
          bg = 0x112233,
          underdouble = true,
          cterm = { underline = true },
          sp = 0x1f3a1f,
        })
        api.nvim_buf_set_extmark(
          buf_a,
          bg_ns,
          0,
          0,
          { line_hl_group = "DiffviewTestLineBg", priority = 10 }
        )
        api.nvim_buf_set_extmark(
          buf_a,
          bg_ns,
          6,
          0,
          { line_hl_group = "DiffviewTestLineBgCombo", priority = 10 }
        )
        vim.cmd("redraw!")
        local sp_anchor = vim.fn.screenpos(layout.a.id, 1, 1)
        local sp_ref = vim.fn.screenpos(layout.a.id, 7, 1)
        eq(
          vim.fn.screenattr(sp_ref.row, sp_ref.col),
          vim.fn.screenattr(sp_anchor.row, sp_anchor.col)
        )
        api.nvim_buf_clear_namespace(buf_a, bg_ns, 0, -1)

        -- Wrapped anchor line underlines ONLY its final display row (both normally
        -- and when its first display row is scrolled out of view).
        local wrap_tab, wrap_pivot = open_scratch_tab()
        local long_anchor = string.rep("abcdefghij", 8) -- wraps across 2+ display rows
        local w_lines_a = { long_anchor }
        local w_lines_b = { long_anchor, "inserted_after_wrap" }
        for i = 2, 30 do
          w_lines_a[#w_lines_a + 1] = "ctx_" .. i
          w_lines_b[#w_lines_b + 1] = "ctx_" .. i
        end
        local wbuf_a = make_buf(w_lines_a)
        local wbuf_b = make_buf(w_lines_b)
        local wlayout = Diff2Hor({
          a = {
            is_valid = function()
              return false
            end,
          },
          b = {
            is_valid = function()
              return false
            end,
          },
        })
        wlayout.open_files = noop_async
        wlayout:create(wrap_pivot)
        api.nvim_win_set_buf(wlayout.a.id, wbuf_a)
        api.nvim_win_set_buf(wlayout.b.id, wbuf_b)
        wlayout.a.is_nulled = function()
          return false
        end
        wlayout.b.is_nulled = function()
          return false
        end
        vim.wo[wlayout.a.id].wrap = true
        vim.wo[wlayout.a.id].smoothscroll = true
        vim.wo[wlayout.a.id].scrolloff = 0
        vim.wo[wlayout.b.id].wrap = true
        vim.cmd("redraw!")

        wlayout.ribbons:invalidate()
        wlayout.ribbons:render()
        vim.cmd("redraw!")

        local sp_w_first = vim.fn.screenpos(wlayout.a.id, 1, 1)
        local sp_w_last = vim.fn.screenpos(wlayout.a.id, 1, #long_anchor)
        assert.is_true(sp_w_last.row > sp_w_first.row, "expected anchor line to wrap")
        local sp_w_plain = vim.fn.screenpos(wlayout.a.id, 2, 1)
        -- Row 1 of wrapped anchor has normal (un-underlined) attributes; final row has gap underline.
        eq(
          vim.fn.screenattr(sp_w_plain.row, sp_w_plain.col),
          vim.fn.screenattr(sp_w_first.row, sp_w_first.col)
        )
        assert.are_not.equal(
          vim.fn.screenattr(sp_w_plain.row, sp_w_plain.col),
          vim.fn.screenattr(sp_w_last.row, sp_w_last.col)
        )

        -- Scroll the first display row of the wrapped anchor out of view; the visible
        -- final display row still carries the gap underline.
        api.nvim_set_current_win(wlayout.a.id)
        vim.cmd("normal! \x05")
        vim.cmd("redraw!")
        wlayout.ribbons:invalidate()
        wlayout.ribbons:render()
        vim.cmd("redraw!")
        local sp_sc_first = vim.fn.screenpos(wlayout.a.id, 1, 1)
        local sp_sc_last = vim.fn.screenpos(wlayout.a.id, 1, #long_anchor)
        local sp_sc_plain = vim.fn.screenpos(wlayout.a.id, 2, 1)
        eq(0, sp_sc_first.row)
        assert.is_true(sp_sc_last.row > 0)
        assert.are_not.equal(
          vim.fn.screenattr(sp_sc_plain.row, sp_sc_plain.col),
          vim.fn.screenattr(sp_sc_last.row, sp_sc_last.col)
        )

        wlayout:destroy()
        close_tab(wrap_tab)

        -- Shared buffer displayed in two differently-sized wrapped panes (3-way layout)
        -- computes independent final-row gap underlines per window with no cross-leakage.
        -- This path exercises the per-window namespace API; on Neovim 0.10 (no
        -- `nvim_win_add_ns`/`nvim__ns_set`), `_render_gutter` deliberately skips
        -- window-dependent wrapped underlines on shared buffers rather than
        -- misprojecting across panes, so the per-window assertions below cannot hold.
        local win_scope_supported = api.nvim_win_add_ns ~= nil or api["nvim__ns_set"] ~= nil
        if win_scope_supported then
          local multi_tab, multi_pivot = open_scratch_tab()
          local shared_anchor = string.rep("x", 81)
          local shared_buf = make_buf({ shared_anchor, "plain", "reference" })
          local mid_buf = make_buf({ shared_anchor, "inserted", "plain", "reference" })
          local mlayout = Diff3Hor({
            a = {
              is_valid = function()
                return false
              end,
            },
            b = {
              is_valid = function()
                return false
              end,
            },
            c = {
              is_valid = function()
                return false
              end,
            },
          })
          mlayout.open_files = noop_async
          mlayout:create(multi_pivot)
          api.nvim_win_set_buf(mlayout.a.id, shared_buf)
          api.nvim_win_set_buf(mlayout.b.id, mid_buf)
          api.nvim_win_set_buf(mlayout.c.id, shared_buf)
          mlayout.a.is_nulled = function()
            return false
          end
          mlayout.b.is_nulled = function()
            return false
          end
          mlayout.c.is_nulled = function()
            return false
          end
          for _, wid in ipairs({ mlayout.a.id, mlayout.b.id, mlayout.c.id }) do
            vim.wo[wid].wrap = true
            vim.wo[wid].number = false
            vim.wo[wid].signcolumn = "no"
          end
          api.nvim_win_set_width(mlayout.a.id, 20)
          api.nvim_win_set_width(mlayout.c.id, 30)
          vim.cmd("redraw!")

          mlayout.ribbons:invalidate()
          mlayout.ribbons:render()
          -- Headless Neovim needs a second `redraw!` after a ribbon render that
          -- opens or repositions float overlays before `screenpos`/`screenattr`
          -- reflect the composited frame; a single `redraw!` paints the pre-float
          -- layout and leaves the overlay cells unread.
          vim.cmd("redraw!")
          vim.cmd("redraw!")

          -- Pane `a` (width 20 -> 5 rows, final row starts at byte 80) keeps col 61 plain and col 81 underlined.
          local a_plain = vim.fn.screenpos(mlayout.a.id, 2, 1)
          local a_c61 = vim.fn.screenpos(mlayout.a.id, 1, 61)
          local a_c81 = vim.fn.screenpos(mlayout.a.id, 1, 81)
          eq(vim.fn.screenattr(a_plain.row, a_plain.col), vim.fn.screenattr(a_c61.row, a_c61.col))
          assert.are_not.equal(
            vim.fn.screenattr(a_plain.row, a_plain.col),
            vim.fn.screenattr(a_c81.row, a_c81.col)
          )

          -- Pane `c` (width 30 -> 3 rows, final row starts at byte 60) keeps col 31 plain and col 61 underlined.
          local c_plain = vim.fn.screenpos(mlayout.c.id, 2, 1)
          local c_c31 = vim.fn.screenpos(mlayout.c.id, 1, 31)
          local c_c61 = vim.fn.screenpos(mlayout.c.id, 1, 61)
          eq(vim.fn.screenattr(c_plain.row, c_plain.col), vim.fn.screenattr(c_c31.row, c_c31.col))
          assert.are_not.equal(
            vim.fn.screenattr(c_plain.row, c_plain.col),
            vim.fn.screenattr(c_c61.row, c_c61.col)
          )

          -- Per-window namespaces also keep empty and non-empty anchors off the next gutter.
          for _, win in ipairs({ mlayout.a.id, mlayout.c.id }) do
            vim.wo[win].wrap = false
            vim.wo[win].number = true
            vim.wo[win].relativenumber = false
            vim.wo[win].signcolumn = "yes"
            vim.wo[win].cursorline = false
            vim.wo[win].cursorcolumn = false
          end
          for _, anchor in ipairs({ shared_anchor, "" }) do
            api.nvim_buf_set_lines(shared_buf, 0, -1, false, { anchor, "plain", "reference" })
            api.nvim_buf_set_lines(
              mid_buf,
              0,
              -1,
              false,
              { anchor, "inserted", "plain", "reference" }
            )
            mlayout.ribbons:invalidate()
            mlayout.ribbons:render()
            vim.cmd("redraw!")
            vim.cmd("redraw!")
            for _, win in ipairs({ mlayout.a.id, mlayout.c.id }) do
              eq(number_attr(win, 3), number_attr(win, 2))
              assert.are_not.equal(number_attr(win, 3), number_attr(win, 1))
              local pos = vim.fn.screenpos(win, 1, 1)
              local plain = vim.fn.screenpos(win, 2, 1)
              assert.are_not.equal(
                vim.fn.screenattr(plain.row, plain.col),
                vim.fn.screenattr(pos.row, pos.col)
              )
            end
          end
          for _, win in ipairs({ mlayout.a.id, mlayout.c.id }) do
            vim.wo[win].wrap = true
            vim.wo[win].number = false
            vim.wo[win].signcolumn = "no"
          end

          -- Switching pane `c` away from `shared_buf` retires its per-window
          -- namespace and must clear all extmarks from `shared_buf` so marks never
          -- leak into unrelated windows displaying `shared_buf`.
          local c_win_ns = mlayout.ribbons._gutter_win_ns[mlayout.c.id]
          assert.is_not_nil(c_win_ns)
          local other_buf = make_buf({ shared_anchor, "plain" })
          api.nvim_win_set_buf(mlayout.c.id, other_buf)
          mlayout.ribbons:invalidate()
          mlayout.ribbons:render()
          assert.is_nil(mlayout.ribbons._gutter_win_ns[mlayout.c.id])
          eq(0, #api.nvim_buf_get_extmarks(shared_buf, c_win_ns, 0, -1, {}))

          -- Wrapped anchor whose trailing `listchars=eol:$` overflows onto a final
          -- empty display row underlines only that overflow row, leaving row 1 plain.
          local eol_buf = make_buf({ string.rep("z", 20), "plain" })
          local eol_mid = make_buf({ string.rep("z", 20), "inserted", "plain" })
          api.nvim_win_set_buf(mlayout.a.id, eol_buf)
          api.nvim_win_set_buf(mlayout.b.id, eol_mid)
          api.nvim_win_set_buf(mlayout.c.id, eol_mid)
          vim.wo[mlayout.a.id].list = true
          vim.wo[mlayout.a.id].listchars = "eol:$"
          api.nvim_win_set_width(mlayout.a.id, 20)
          vim.cmd("redraw!")
          mlayout.ribbons:invalidate()
          mlayout.ribbons:render()
          vim.cmd("redraw!")
          local eol_plain = vim.fn.screenpos(mlayout.a.id, 2, 1)
          local eol_r1 = vim.fn.screenpos(mlayout.a.id, 1, 1)
          eq(
            vim.fn.screenattr(eol_plain.row, eol_plain.col),
            vim.fn.screenattr(eol_r1.row, eol_r1.col)
          )
          assert.are_not.equal(
            vim.fn.screenattr(eol_plain.row, eol_plain.col),
            vim.fn.screenattr(eol_r1.row + 1, eol_r1.col)
          )

          mlayout:destroy()
          close_tab(multi_tab)
        end -- if win_scope_supported

        layout:destroy()
        eq(0, #api.nvim_buf_get_extmarks(buf_a, ns, 0, -1, {}))
        eq(0, #api.nvim_buf_get_extmarks(buf_b, ns, 0, -1, {}))
        vim.o.diffopt = orig_diffopt
        close_tab(tab)
      end
    )
  end)

  describe("view diffopt filler management", function()
    it(
      "strips filler while a ribbon layout is active and restores it on vertical swap or leave",
      function()
        vim.opt.diffopt = { "internal", "filler", "closeoff" }
        config.setup({
          view = {
            connector_ribbons = { enabled = true },
          },
        })

        local cur_tab = api.nvim_get_current_tabpage()
        local fake_view = {
          tabpage = cur_tab,
          cur_layout = { ribbon_pairs = { { "a", "b" } } },
          is_cur_tabpage = function(self)
            return self.tabpage == api.nvim_get_current_tabpage()
          end,
        }

        view_mod._test.apply_diffopt(fake_view)
        assert.is_false(vim.tbl_contains(get_diffopt_list(), "filler"))

        -- Swapping to a vertical layout restores `filler`.
        fake_view.cur_layout = { ribbon_pairs = {} }
        view_mod._test.sync_diffopt(fake_view)
        assert.is_true(vim.tbl_contains(get_diffopt_list(), "filler"))

        -- Swapping back to a horizontal layout strips `filler` again.
        fake_view.cur_layout = { ribbon_pairs = { { "a", "b" } } }
        view_mod._test.sync_diffopt(fake_view)
        assert.is_false(vim.tbl_contains(get_diffopt_list(), "filler"))

        -- Disabling ribbons at runtime and calling `sync_diffopt` restores `filler`.
        config.setup({ view = { connector_ribbons = { enabled = false } } })
        view_mod._test.sync_diffopt(fake_view)
        assert.is_true(vim.tbl_contains(get_diffopt_list(), "filler"))

        -- Leaving or closing restores the original `'diffopt'`.
        view_mod._test.restore_diffopt(fake_view)
        assert.is_true(vim.tbl_contains(get_diffopt_list(), "filler"))
      end
    )

    it("reconciles saved diffopt overrides when config changes at runtime", function()
      vim.opt.diffopt = { "internal", "filler", "closeoff" }
      config.setup({
        diffopt = { algorithm = "histogram", filler = false },
        view = { connector_ribbons = { enabled = false } },
      })

      local fake_view = {
        tabpage = api.nvim_get_current_tabpage(),
        cur_layout = { ribbon_pairs = { { "a", "b" } } },
        is_cur_tabpage = function(self)
          return self.tabpage == api.nvim_get_current_tabpage()
        end,
      }

      view_mod._test.apply_diffopt(fake_view)
      assert.is_false(vim.tbl_contains(get_diffopt_list(), "filler"))
      assert.is_true(vim.tbl_contains(get_diffopt_list(), "algorithm:histogram"))

      -- Clearing `config.diffopt` at runtime and syncing restores saved options.
      config.setup({
        diffopt = {},
        view = { connector_ribbons = { enabled = false } },
      })
      view_mod._test.sync_diffopt(fake_view)
      assert.is_true(vim.tbl_contains(get_diffopt_list(), "filler"))
      assert.is_false(vim.tbl_contains(get_diffopt_list(), "algorithm:histogram"))
      assert.is_nil(fake_view._saved_diffopt)
    end)

    it(
      "does not write diffopt redundantly when repeated apply_diffopt produces no change",
      function()
        vim.opt.diffopt = { "internal", "filler", "closeoff" }
        config.setup({ view = { connector_ribbons = { enabled = true } } })
        local fake_view = {
          tabpage = api.nvim_get_current_tabpage(),
          cur_layout = { ribbon_pairs = { { "a", "b" } } },
          is_cur_tabpage = function(self)
            return self.tabpage == api.nvim_get_current_tabpage()
          end,
        }

        local writes = 0
        local orig_set_opt = api.nvim_set_option_value
        api.nvim_set_option_value = function(name, val, opts)
          if name == "diffopt" then
            writes = writes + 1
          end
          return orig_set_opt(name, val, opts)
        end

        local ok, err = pcall(function()
          view_mod._test.apply_diffopt(fake_view)
          view_mod._test.apply_diffopt(fake_view)
          eq(1, writes)
        end)
        api.nvim_set_option_value = orig_set_opt
        view_mod._test.restore_diffopt(fake_view)
        assert.is_true(ok, err)
      end
    )

    it("propagates diffopt.filler when configured explicitly", function()
      vim.opt.diffopt = { "internal", "filler", "closeoff" }
      config.setup({ diffopt = { filler = false } })
      local fake_view = {
        tabpage = api.nvim_get_current_tabpage(),
        cur_layout = { ribbon_pairs = {} },
        is_cur_tabpage = function(self)
          return self.tabpage == api.nvim_get_current_tabpage()
        end,
      }
      view_mod._test.apply_diffopt(fake_view)
      assert.is_false(vim.tbl_contains(get_diffopt_list(), "filler"))
      view_mod._test.restore_diffopt(fake_view)
      assert.is_true(vim.tbl_contains(get_diffopt_list(), "filler"))
    end)

    it("does not emit a spurious filler warning across DiffviewOpen and tab switches", function()
      local tmp = vim.fn.tempname()
      vim.fn.mkdir(tmp, "p")
      local orig_cwd = vim.fn.getcwd()
      local orig_notify = vim.notify
      local warnings = {}

      local ok, err = pcall(function()
        vim.fn.system("git -C " .. vim.fn.shellescape(tmp) .. " init -q")
        vim.fn.system("git -C " .. vim.fn.shellescape(tmp) .. " config user.email test@test")
        vim.fn.system("git -C " .. vim.fn.shellescape(tmp) .. " config user.name test")
        vim.fn.writefile({ "a", "b", "c", "d" }, tmp .. "/foo.txt")
        vim.fn.system(
          "git -C "
            .. vim.fn.shellescape(tmp)
            .. " add foo.txt && git -C "
            .. vim.fn.shellescape(tmp)
            .. " commit -qm init"
        )
        vim.fn.writefile({ "a", "B", "x", "y", "c", "d" }, tmp .. "/foo.txt")

        -- Set `'diffopt'` and `cd` BEFORE monkey-patching `vim.notify` so any
        -- warnings a leaked ribbon from an earlier failing test might emit in
        -- response to the `OptionSet` do not land in `warnings` and spuriously
        -- fail this assertion. Drain the scheduler to flush those callbacks.
        vim.opt.diffopt = { "internal", "filler", "closeoff", "linematch:40" }
        config.setup({ view = { connector_ribbons = { enabled = true } } })
        vim.cmd("cd " .. vim.fn.fnameescape(tmp))
        vim.wait(50)

        vim.notify = function(msg, level)
          if level == vim.log.levels.WARN then
            warnings[#warnings + 1] = msg
          end
        end

        local diffview = require("diffview")
        diffview.open()
        vim.wait(400)
        assert.is_false(vim.tbl_contains(get_diffopt_list(), "filler"))

        vim.cmd("tabprev")
        vim.wait(50)
        assert.is_true(vim.tbl_contains(get_diffopt_list(), "filler"))

        vim.cmd("tabnext")
        vim.wait(100)
        assert.is_false(vim.tbl_contains(get_diffopt_list(), "filler"))

        diffview.close()
        vim.wait(50)
        assert.is_true(vim.tbl_contains(get_diffopt_list(), "filler"))
        eq(0, #warnings)
      end)

      pcall(function()
        require("diffview").close()
      end)
      vim.cmd("cd " .. vim.fn.fnameescape(orig_cwd))
      vim.notify = orig_notify
      vim.fn.delete(tmp, "rf")
      assert.is_true(ok, err)
    end)

    it(
      "does not emit a spurious filler warning when cycling from diff1_inline to diff2_horizontal",
      function()
        local tmp = vim.fn.tempname()
        vim.fn.mkdir(tmp, "p")
        local orig_cwd = vim.fn.getcwd()
        local orig_notify = vim.notify
        local warnings = {}
        vim.notify = function(msg, level)
          -- Ignore the Neovim-0.10-only `diff1_inline` extmark-scope warning
          -- from `inline_diff.lua` since it is orthogonal to filler handling.
          if level == vim.log.levels.WARN and not msg:find("diff1_inline", 1, true) then
            warnings[#warnings + 1] = msg
          end
        end

        local ok, err = pcall(function()
          vim.fn.system("git -C " .. vim.fn.shellescape(tmp) .. " init -q")
          vim.fn.system("git -C " .. vim.fn.shellescape(tmp) .. " config user.email test@test")
          vim.fn.system("git -C " .. vim.fn.shellescape(tmp) .. " config user.name test")
          vim.fn.writefile({ "a", "b", "c", "d" }, tmp .. "/foo.txt")
          vim.fn.system(
            "git -C "
              .. vim.fn.shellescape(tmp)
              .. " add foo.txt && git -C "
              .. vim.fn.shellescape(tmp)
              .. " commit -qm init"
          )
          vim.fn.writefile({ "a", "B", "x", "y", "c", "d" }, tmp .. "/foo.txt")

          vim.opt.diffopt = { "internal", "filler", "closeoff", "linematch:40" }
          config.setup({
            diffopt = { algorithm = "histogram", linematch = 60 },
            view = {
              default = { layout = "diff1_inline" },
              connector_ribbons = { enabled = true },
              one_sided_layout = "raw",
            },
          })
          vim.cmd("cd " .. vim.fn.fnameescape(tmp))

          local diffview = require("diffview")
          local actions = require("diffview.actions")
          diffview.open()
          vim.wait(400)
          -- In `diff1_inline`, `filler` and configured `linematch:60` remain active.
          assert.is_true(vim.tbl_contains(get_diffopt_list(), "filler"))
          assert.is_true(vim.tbl_contains(get_diffopt_list(), "linematch:60"))

          -- Cycle `diff1_inline` -> `diff2_horizontal` (`g<c-x>`): both `filler`
          -- and `linematch:*` are stripped so Neovim cannot draw ghost filler rows.
          actions.cycle_layout()
          vim.wait(300)
          assert.is_false(vim.tbl_contains(get_diffopt_list(), "filler"))
          assert.is_false(vim.tbl_contains(get_diffopt_list(), "linematch:60"))
          assert.is_false(vim.tbl_contains(get_diffopt_list(), "linematch:40"))

          -- Cycle `diff2_horizontal` -> `diff2_vertical`: restores `filler` and `linematch:60`.
          actions.cycle_layout()
          vim.wait(300)
          assert.is_true(vim.tbl_contains(get_diffopt_list(), "filler"))
          assert.is_true(vim.tbl_contains(get_diffopt_list(), "linematch:60"))

          -- Cycle back to `diff1_inline` and then `diff2_horizontal` again.
          actions.cycle_layout()
          vim.wait(300)
          actions.cycle_layout()
          vim.wait(300)
          assert.is_false(vim.tbl_contains(get_diffopt_list(), "filler"))
          assert.is_false(vim.tbl_contains(get_diffopt_list(), "linematch:60"))

          diffview.close()
          vim.wait(50)
          assert.is_true(vim.tbl_contains(get_diffopt_list(), "filler"))
          assert.is_true(vim.tbl_contains(get_diffopt_list(), "linematch:40"))
          assert.is_false(vim.tbl_contains(get_diffopt_list(), "linematch:60"))
          eq(0, #warnings)
        end)

        pcall(function()
          require("diffview").close()
        end)
        vim.cmd("cd " .. vim.fn.fnameescape(orig_cwd))
        vim.notify = orig_notify
        vim.fn.delete(tmp, "rf")
        assert.is_true(ok, err)
      end
    )

    it(
      "does not emit a spurious filler warning when navigating between a modified and an added file",
      function()
        local tmp = vim.fn.tempname()
        vim.fn.mkdir(tmp, "p")
        local orig_cwd = vim.fn.getcwd()
        local orig_notify = vim.notify
        local warnings = {}

        local ok, err = pcall(function()
          vim.fn.system("git -C " .. vim.fn.shellescape(tmp) .. " init -q")
          vim.fn.system("git -C " .. vim.fn.shellescape(tmp) .. " config user.email test@test")
          vim.fn.system("git -C " .. vim.fn.shellescape(tmp) .. " config user.name test")
          vim.fn.writefile({ "a", "b", "c", "d" }, tmp .. "/modified.txt")
          vim.fn.system(
            "git -C "
              .. vim.fn.shellescape(tmp)
              .. " add modified.txt && git -C "
              .. vim.fn.shellescape(tmp)
              .. " commit -qm init"
          )
          -- Modify the tracked file and drop an untracked companion. Under
          -- `one_sided_layout = "raw"` the untracked entry renders as
          -- `Diff1Raw` (no ribbons) while the modified entry renders as
          -- `Diff2Hor` (with ribbons); navigating between them crosses the
          -- layout-class boundary exercised by the swap branch in
          -- `StandardView:_set_file`.
          vim.fn.writefile({ "a", "B", "x", "y", "c", "d" }, tmp .. "/modified.txt")
          vim.fn.writefile({ "untracked content" }, tmp .. "/added.txt")

          vim.opt.diffopt = { "internal", "filler", "closeoff", "linematch:40" }
          config.setup({
            view = {
              default = { layout = "diff2_horizontal" },
              one_sided_layout = "raw",
              connector_ribbons = { enabled = true },
            },
          })
          vim.cmd("cd " .. vim.fn.fnameescape(tmp))
          vim.wait(50)

          local diffview = require("diffview")
          diffview.open({ "-uall" })
          vim.wait(400)

          local view = require("diffview.lib").get_current_view()
          assert.is_not_nil(view, "expected a DiffView after :DiffviewOpen")
          ---@cast view DiffView
          assert.is_true(
            view.files:len() >= 2,
            "test precondition: expected both modified.txt and added.txt in the view"
          )

          -- Locate both entries by path so the navigation order is
          -- deterministic regardless of panel sort.
          local modified_entry, raw_entry
          for _, f in view.files:iter() do
            if f.path == "modified.txt" then
              modified_entry = f
            elseif f.path == "added.txt" then
              raw_entry = f
            end
          end
          assert.is_not_nil(modified_entry, "expected a FileEntry for modified.txt")
          assert.is_not_nil(raw_entry, "expected a FileEntry for added.txt")
          eq(Diff2Hor, modified_entry.layout.class)
          assert.are_not.equal(Diff2Hor, raw_entry.layout.class)

          -- Land on `modified.txt` first so the outgoing ribbon layout is
          -- live when we trigger the swap we care about. Install the
          -- warning collector only after the initial stripping settles,
          -- so the test fails only on warnings raised by the subsequent
          -- swap into the added file's non-ribbon layout.
          view:set_file(modified_entry, false, false)
          vim.wait(300)
          eq(Diff2Hor, view.cur_layout.class)
          assert.is_false(vim.tbl_contains(get_diffopt_list(), "filler"))

          vim.notify = function(msg, level)
            if level == vim.log.levels.WARN then
              warnings[#warnings + 1] = msg
            end
          end

          -- Swap into the added-file entry (Diff2Hor -> non-ribbon layout).
          -- Before the suspend/resume fix, restoring `filler` for the
          -- incoming layout fired `OptionSet` into the outgoing ribbons
          -- and scheduled a render that emitted a filler warning before
          -- `old_layout:destroy()` tore the instance down.
          view:set_file(raw_entry, false, false)
          vim.wait(400)
          assert.are_not.equal(Diff2Hor, view.cur_layout.class)
          assert.is_true(vim.tbl_contains(get_diffopt_list(), "filler"))

          -- Swap back (non-ribbon -> Diff2Hor); the incoming ribbon layout
          -- strips `filler` again. No live outgoing ribbon exists on this
          -- direction, so no warning is possible even without the fix.
          view:set_file(modified_entry, false, false)
          vim.wait(400)
          eq(Diff2Hor, view.cur_layout.class)
          assert.is_false(vim.tbl_contains(get_diffopt_list(), "filler"))

          eq(0, #warnings)
        end)

        pcall(function()
          require("diffview").close()
        end)
        vim.cmd("cd " .. vim.fn.fnameescape(orig_cwd))
        vim.notify = orig_notify
        vim.fn.delete(tmp, "rf")
        assert.is_true(ok, err)
      end
    )

    it("suspend() short-circuits refresh() and resume() restores it", function()
      local win = api.nvim_get_current_win()
      -- Minimal mock layout: one window in the current tabpage so
      -- `_is_tab_active()` returns true and the `_suspended` guard is the
      -- only short-circuit under test.
      local layout = {
        windows = {
          {
            is_valid = function()
              return true
            end,
            id = win,
          },
        },
      }
      local cr = connector_ribbons.ConnectorRibbons(layout)

      -- Baseline: a non-suspended `refresh` starts a debounce timer.
      cr:refresh(10)
      assert.is_not_nil(cr.timer, "test precondition: refresh() should arm a timer")
      cr.timer:stop()
      cr.timer:close()
      cr.timer = nil

      -- After `suspend()`, `refresh` no-ops: no timer is armed, so no
      -- scheduled render ever reaches `_check_filler_warning`.
      cr:suspend()
      assert.is_true(cr._suspended)
      cr:refresh(10)
      assert.is_nil(cr.timer, "refresh() must not arm a timer while suspended")

      -- `resume()` clears the flag and schedules a fresh refresh so changes
      -- missed while suspended are picked up on the next tick.
      cr:resume()
      assert.is_false(cr._suspended)
      assert.is_not_nil(cr.timer, "resume() should arm a fresh timer")
      cr.timer:stop()
      cr.timer:close()
    end)

    it(
      "strips linematch alongside filler, preserves manual edits, and avoids Neovim ghost filler rows",
      function()
        vim.opt.diffopt = { "internal", "filler", "closeoff", "linematch:40" }
        config.setup({
          diffopt = { algorithm = "histogram", linematch = 60 },
          view = { connector_ribbons = { enabled = true } },
        })

        local fake_view = {
          tabpage = api.nvim_get_current_tabpage(),
          cur_layout = { ribbon_pairs = { { "a", "b" } } },
          is_cur_tabpage = function(self)
            return self.tabpage == api.nvim_get_current_tabpage()
          end,
        }

        view_mod._test.apply_diffopt(fake_view)
        local active = get_diffopt_list()
        assert.is_false(vim.tbl_contains(active, "filler"))
        assert.is_false(vim.tbl_contains(active, "linematch:40"))
        assert.is_false(vim.tbl_contains(active, "linematch:60"))
        assert.is_true(vim.tbl_contains(active, "algorithm:histogram"))

        -- Verify live Neovim diff rendering draws zero ghost filler rows when
        -- both `filler` and `linematch:*` are stripped.
        local orig_fc = vim.o.fillchars
        vim.opt.fillchars:append({ diff = "/" })
        local b1 = api.nvim_create_buf(false, true)
        local b2 = api.nvim_create_buf(false, true)
        api.nvim_buf_set_lines(
          b1,
          0,
          -1,
          false,
          { "ctx1", "del1", "del2", "ctx2", "old1", "old2", "ctx3" }
        )
        api.nvim_buf_set_lines(b2, 0, -1, false, { "ctx1", "ctx2", "new1", "new2", "ctx3" })
        api.nvim_win_set_buf(0, b1)
        local w1 = api.nvim_get_current_win()
        vim.cmd("vsplit")
        local w2 = api.nvim_get_current_win()
        api.nvim_win_set_buf(w2, b2)
        vim.wo[w1].diff = true
        vim.wo[w2].diff = true
        vim.cmd("redraw!")

        local info2 = vim.fn.getwininfo(w2)[1]
        local sp3 = vim.fn.screenpos(w2, 3, 1)
        local row_text = {}
        for c = info2.wincol, info2.wincol + 3 do
          row_text[#row_text + 1] = vim.fn.screenstring(sp3.row, c)
        end
        eq("new1", table.concat(row_text))
        vim.o.fillchars = orig_fc

        -- Manual mid-session `linematch:80` is preserved across `restore_diffopt`.
        vim.opt.diffopt:append("linematch:80")
        view_mod._test.restore_diffopt(fake_view)
        local after_manual = get_diffopt_list()
        assert.is_true(vim.tbl_contains(after_manual, "linematch:80"))
        assert.is_false(vim.tbl_contains(after_manual, "linematch:40"))
        assert.is_true(vim.tbl_contains(after_manual, "filler"))

        -- Without manual edits, `restore_diffopt` restores the original `linematch:40`.
        vim.opt.diffopt = { "internal", "filler", "closeoff", "linematch:40" }
        view_mod._test.apply_diffopt(fake_view)
        assert.is_false(vim.tbl_contains(get_diffopt_list(), "linematch:40"))
        view_mod._test.restore_diffopt(fake_view)
        assert.is_true(vim.tbl_contains(get_diffopt_list(), "linematch:40"))
        assert.is_true(vim.tbl_contains(get_diffopt_list(), "filler"))
      end
    )

    it(
      "warns once when linematch is manually re-added without filler while ribbons are active",
      function()
        local orig_notify = vim.notify
        local warnings = {}
        vim.notify = function(msg, level)
          if level == vim.log.levels.WARN then
            warnings[#warnings + 1] = msg
          end
        end

        local ok, err = pcall(function()
          vim.opt.diffopt = { "internal", "closeoff", "linematch:60" }
          local cr = connector_ribbons.ConnectorRibbons({ windows = {} })
          cr:_check_filler_warning()
          eq(1, #warnings)
          assert.is_truthy(warnings[1]:match("linematch:60"))

          -- Idempotent while unchanged.
          cr:_check_filler_warning()
          eq(1, #warnings)

          -- Resets once removed, and warns again if re-added later.
          vim.opt.diffopt = { "internal", "closeoff" }
          cr:_check_filler_warning()
          vim.opt.diffopt = { "internal", "closeoff", "linematch:40" }
          cr:_check_filler_warning()
          eq(2, #warnings)
        end)

        vim.notify = orig_notify
        assert.is_true(ok, err)
      end
    )

    it(
      "aligns ribbon bounds with screenpos across virt_lines_above, virt_lines below, and topfill",
      function()
        local tab = open_scratch_tab()
        local b1 = api.nvim_create_buf(false, true)
        local b2 = api.nvim_create_buf(false, true)
        local l1, l2 = {}, {}
        for i = 1, 20 do
          l1[i] = "line " .. i
          l2[i] = "line " .. i
        end
        l2[6] = "CHANGED 6"
        l2[7] = "CHANGED 7"
        api.nvim_buf_set_lines(b1, 0, -1, false, l1)
        api.nvim_buf_set_lines(b2, 0, -1, false, l2)

        api.nvim_win_set_buf(0, b1)
        local w1 = api.nvim_get_current_win()
        vim.cmd("vsplit")
        local w2 = api.nvim_get_current_win()
        api.nvim_win_set_buf(w2, b2)

        local vl_ns = api.nvim_create_namespace("test_ribbon_virt_lines")
        -- Two virtual lines above line 6, and one below line 7 on the right pane.
        api.nvim_buf_set_extmark(b2, vl_ns, 5, 0, {
          virt_lines = { { { "above1", "Comment" } }, { { "above2", "Comment" } } },
          virt_lines_above = true,
        })
        api.nvim_buf_set_extmark(b2, vl_ns, 6, 0, {
          virt_lines = { { { "below1", "Comment" } } },
        })
        vim.cmd("redraw!")

        local hunks = {
          { kind = "change", left_start = 6, left_count = 2, right_start = 6, right_count = 2 },
        }
        local lvp = rt.measure_viewport(w1)
        local rvp = rt.measure_viewport(w2)
        local spans = rt.compute_ribbons(hunks, lvp, rvp, lvp.text_row, lvp.height)
        eq(1, #spans)
        local sp_r6 = vim.fn.screenpos(w2, 6, 1)
        local sp_r7 = vim.fn.screenpos(w2, 7, 1)
        eq(sp_r6.row - 1 - rvp.text_row, spans[1].right_top)
        eq(sp_r7.row - rvp.text_row, spans[1].right_bottom)

        -- Scroll right window partway into `virt_lines_above` (`topfill = 1`).
        api.nvim_win_call(w2, function()
          vim.fn.winrestview({ topline = 6, topfill = 1, lnum = 6 })
        end)
        vim.cmd("redraw!")

        local lvp2 = rt.measure_viewport(w1)
        local rvp2 = rt.measure_viewport(w2)
        local spans2 = rt.compute_ribbons(hunks, lvp2, rvp2, lvp2.text_row, lvp2.height)
        eq(1, #spans2)
        local sp2_r6 = vim.fn.screenpos(w2, 6, 1)
        local sp2_r7 = vim.fn.screenpos(w2, 7, 1)
        eq(sp2_r6.row - 1 - rvp2.text_row, spans2[1].right_top)
        eq(sp2_r7.row - rvp2.text_row, spans2[1].right_bottom)

        close_tab(tab)
      end
    )

    it(
      "toggles connector ribbons live via actions.toggle_connector_ribbons and :DiffviewToggleRibbons",
      function()
        local tmp = vim.fn.tempname()
        vim.fn.mkdir(tmp, "p")
        local orig_cwd = vim.fn.getcwd()
        local orig_notify = vim.notify
        local warnings = {}
        vim.notify = function(msg, level)
          if level == vim.log.levels.WARN then
            warnings[#warnings + 1] = msg
          end
        end

        local ok, err = pcall(function()
          vim.fn.system("git -C " .. vim.fn.shellescape(tmp) .. " init -q")
          vim.fn.system("git -C " .. vim.fn.shellescape(tmp) .. " config user.email test@test")
          vim.fn.system("git -C " .. vim.fn.shellescape(tmp) .. " config user.name test")
          vim.fn.writefile({ "a", "b", "c", "d" }, tmp .. "/foo.txt")
          vim.fn.system(
            "git -C "
              .. vim.fn.shellescape(tmp)
              .. " add foo.txt && git -C "
              .. vim.fn.shellescape(tmp)
              .. " commit -qm init"
          )
          vim.fn.writefile({ "a", "B", "x", "y", "c", "d" }, tmp .. "/foo.txt")

          vim.opt.diffopt = { "internal", "filler", "closeoff" }
          config.setup({ view = { connector_ribbons = { enabled = false, width = 3 } } })
          vim.cmd("cd " .. vim.fn.fnameescape(tmp))

          local diffview = require("diffview")
          local actions = require("diffview.actions")
          local lib = require("diffview.lib")
          diffview.open()
          vim.wait(400)

          local view = lib.get_current_view()
          assert.is_not_nil(view)
          assert.is_nil(view.cur_layout.ribbons)
          assert.is_true(vim.tbl_contains(get_diffopt_list(), "filler"))

          -- Toggle ON via action: strips `filler`, creates ribbons + gutter marks,
          -- leaves global config unchanged, emits zero warnings.
          actions.toggle_connector_ribbons()
          vim.wait(100)
          assert.is_not_nil(view.cur_layout.ribbons)
          assert.is_true(view.cur_layout.ribbons:is_valid())
          assert.is_false(vim.tbl_contains(get_diffopt_list(), "filler"))
          assert.is_false(config.get_config().view.connector_ribbons.enabled)

          local ns = view.cur_layout.ribbons._gutter_ns
          local right_buf = api.nvim_win_get_buf(view.cur_layout.b.id)
          assert.is_true(#api.nvim_buf_get_extmarks(right_buf, ns, 0, -1, {}) > 0)

          -- Cycling layout to vertical restores `filler`; cycling back to horizontal
          -- preserves the per-view toggled-ON ribbon state.
          actions.cycle_layout()
          vim.wait(250)
          assert.is_true(vim.tbl_contains(get_diffopt_list(), "filler"))
          actions.cycle_layout()
          vim.wait(250)
          assert.is_not_nil(view.cur_layout.ribbons)
          assert.is_false(vim.tbl_contains(get_diffopt_list(), "filler"))

          -- Toggle OFF via `:DiffviewToggleRibbons`: removes ribbons, clears gutter
          -- marks, and restores `filler` immediately.
          vim.cmd("runtime plugin/diffview.lua")
          local ns2 = view.cur_layout.ribbons._gutter_ns
          local right_buf2 = api.nvim_win_get_buf(view.cur_layout.b.id)
          vim.cmd("DiffviewToggleRibbons")
          vim.wait(100)
          assert.is_nil(view.cur_layout.ribbons)
          assert.is_true(vim.tbl_contains(get_diffopt_list(), "filler"))
          eq(0, #api.nvim_buf_get_extmarks(right_buf2, ns2, 0, -1, {}))

          diffview.close()
          vim.wait(50)
          assert.is_true(vim.tbl_contains(get_diffopt_list(), "filler"))
          eq(0, #warnings)
        end)

        pcall(function()
          require("diffview").close()
        end)
        vim.cmd("cd " .. vim.fn.fnameescape(orig_cwd))
        vim.notify = orig_notify
        vim.fn.delete(tmp, "rf")
        assert.is_true(ok, err)
      end
    )
  end)
end)
