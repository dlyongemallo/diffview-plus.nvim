local FileEntry = require("diffview.scene.file_entry").FileEntry
local async = require("diffview.async")
local Diff1 = require("diffview.scene.layouts.diff_1").Diff1
local Diff1Inline = require("diffview.scene.layouts.diff_1_inline").Diff1Inline
local Diff1Raw = require("diffview.scene.layouts.diff_1_raw").Diff1Raw
local Diff1Pinned = require("diffview.scene.layouts.diff_1_pinned").Diff1Pinned
local Diff2Hor = require("diffview.scene.layouts.diff_2_hor").Diff2Hor
local Diff2HorPinned = require("diffview.scene.layouts.diff_2_hor_pinned").Diff2HorPinned
local Diff2VerPinned = require("diffview.scene.layouts.diff_2_ver_pinned").Diff2VerPinned
local RevType = require("diffview.vcs.rev").RevType
local config = require("diffview.config")
local helpers = require("diffview.tests.helpers")

local function commit_rev()
  return {
    type = RevType.COMMIT,
    commit = "abc1234567",
    object_name = function(_, n)
      return ("abc1234567"):sub(1, n or 10)
    end,
  }
end

local function local_rev()
  -- `vcs.File:init` always evaluates the winbar `object_path` substitution
  -- via `rev:object_name`, regardless of rev type. Stub it for LOCAL too.
  return {
    type = RevType.LOCAL,
    object_name = function(_, n)
      return ("0"):rep(n or 10)
    end,
  }
end

local function make_entry(status, opts)
  opts = opts or {}
  local adapter = { ctx = { toplevel = vim.uv.cwd() } }
  return FileEntry.with_layout(opts.layout_class or Diff2Hor, {
    adapter = adapter,
    path = opts.path or "foo.txt",
    oldpath = opts.oldpath,
    status = status,
    kind = "working",
    revs = opts.revs or { a = commit_rev(), b = local_rev() },
    pinned_b_file = opts.pinned_b_file,
  })
end

describe("view.one_sided_layout", function()
  local original

  before_each(function()
    original = vim.deepcopy(config.get_config())
  end)

  after_each(function()
    config.setup(original)
  end)

  describe("config schema", function()
    it('defaults to "default"', function()
      config.setup({})
      assert.equals("default", config.get_config().view.one_sided_layout)
    end)

    it('can be set to "raw" via user config', function()
      config.setup({ view = { one_sided_layout = "raw" } })
      assert.equals("raw", config.get_config().view.one_sided_layout)
    end)

    it("does not affect unrelated view options when toggled", function()
      config.setup({ view = { one_sided_layout = "raw" } })
      local conf = config.get_config()
      assert.equals("diff2_horizontal", conf.view.default.layout)
      assert.equals(0, conf.view.foldlevel)
    end)
  end)

  describe("FileEntry.with_layout layout selection", function()
    it('falls through to the default layout when option is "default"', function()
      config.setup({})
      local entry = make_entry("A")
      assert.equals(Diff2Hor, entry.layout.class)
    end)

    it('substitutes Diff1Raw for an added (A) Diff2 entry when "raw"', function()
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("A")
      assert.equals(Diff1Raw, entry.layout.class)
    end)

    it('substitutes Diff1Raw for an untracked (?) Diff2 entry when "raw"', function()
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("?")
      assert.equals(Diff1Raw, entry.layout.class)
    end)

    it('substitutes Diff1Raw for a deleted (D) Diff2 entry when "raw"', function()
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("D")
      assert.equals(Diff1Raw, entry.layout.class)
    end)

    it('substitutes Diff1Raw for an added (A) Diff1 entry when "raw"', function()
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("A", { layout_class = Diff1 })
      assert.equals(Diff1Raw, entry.layout.class)
    end)

    it('substitutes Diff1Raw for a deleted (D) Diff1 entry when "raw"', function()
      -- The substitution is more than cosmetic for status D: Diff1.should_null
      -- nulls the b-side, but Diff1Raw shows pre-deletion content from revs.a.
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("D", { layout_class = Diff1 })
      assert.equals(Diff1Raw, entry.layout.class)
    end)

    it("leaves Diff1Inline entries alone (coherent one-sided rendering)", function()
      -- `diff1_inline` renders one-sided content itself, so `"raw"` doesn't
      -- substitute `Diff1Raw` for it (#199).
      config.setup({ view = { one_sided_layout = "raw" } })
      assert.equals(Diff1Inline, make_entry("A", { layout_class = Diff1Inline }).layout.class)
      assert.equals(Diff1Inline, make_entry("D", { layout_class = Diff1Inline }).layout.class)
    end)

    it("leaves modified (M) files on the default Diff2 layout", function()
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("M")
      assert.equals(Diff2Hor, entry.layout.class)
    end)

    it("leaves renamed (R) files on the default Diff2 layout", function()
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("R", { oldpath = "old.txt" })
      assert.equals(Diff2Hor, entry.layout.class)
    end)

    it("leaves pinned_b_file entries on the pin-aware Diff2 layout", function()
      config.setup({ view = { one_sided_layout = "raw" } })
      local Diff2HorPinned = require("diffview.scene.layouts.diff_2_hor_pinned").Diff2HorPinned
      local rev_b = local_rev()
      local shared = {
        path = "foo.txt",
        absolute_path = vim.fn.tempname() .. "-missing",
      } --[[@as vcs.File ]]
      local entry = make_entry("D", {
        layout_class = Diff2HorPinned,
        revs = { a = commit_rev(), b = rev_b },
        pinned_b_file = shared,
      })
      assert.equals(Diff2HorPinned, entry.layout.class)
    end)
  end)

  describe("b-side rev substitution", function()
    it("uses the LOCAL b-rev for added files (editable on-disk buffer)", function()
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("A")
      assert.equals(RevType.LOCAL, entry.layout.b.file.rev.type)
    end)

    it("swaps in revs.a for deleted files (pre-deletion content)", function()
      config.setup({ view = { one_sided_layout = "raw" } })
      local rev_a = commit_rev()
      local entry = make_entry("D", { revs = { a = rev_a, b = local_rev() } })
      assert.equals(rev_a, entry.layout.b.file.rev)
    end)

    it("drops the unwindowed a-side File when the b-side is substituted", function()
      -- Avoids fetching the same scratch content twice.
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("D")
      assert.is_nil(entry.layout.a_file)
    end)

    it("keeps the unwindowed a-side File for non-substituted Diff1Raw entries", function()
      -- Needed by `convert_layout` to round-trip back to Diff2 without
      -- losing the COMMIT-side file metadata.
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("A")
      assert.is_not_nil(entry.layout.a_file)
    end)
  end)

  describe("Diff1Raw layout shape", function()
    it("owned_files includes the unwindowed a_file", function()
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("A")
      local owned = entry.layout:owned_files()
      assert.is_true(vim.tbl_contains(owned, entry.layout.a_file))
      assert.is_true(vim.tbl_contains(owned, entry.layout.b.file))
    end)

    it("get_file_for('a') returns the unwindowed a_file", function()
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("A")
      assert.equals(entry.layout.a_file, entry.layout:get_file_for("a"))
    end)

    it("get_file_for('b') returns nil when the b-side was substituted", function()
      -- convert_layout's fallback rebuilds a natural b-side with the right
      -- nulled flag instead of carrying the substituted COMMIT-rev File
      -- into a Diff2's b-slot.
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("D")
      assert.is_nil(entry.layout:get_file_for("b"))
    end)

    it("get_file_for('b') delegates to the base when not substituted", function()
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("A")
      assert.equals(entry.layout.b.file, entry.layout:get_file_for("b"))
    end)

    it("should_null returns false for the b slot", function()
      assert.is_false(Diff1Raw.should_null(local_rev(), "A", "b"))
      assert.is_false(Diff1Raw.should_null(commit_rev(), "D", "b"))
    end)

    it("registers as a known layout name", function()
      local cls = config.name_to_layout("diff1_raw")
      assert.equals(Diff1Raw, cls)
    end)
  end)

  describe("FileEntry:convert_layout layout selection", function()
    it("substitutes Diff1Raw when cycling onto a Diff2 target for an added file", function()
      -- Regression test for the `g<C-x>` path: `select_layout_for_status`
      -- used to fire only at entry construction, so cycling to a Diff2
      -- target would leave a one-sided entry with the Diff2's empty pane
      -- instead of the configured `Diff1Raw` substitution.
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("A", { layout_class = Diff1Inline })
      assert.equals(Diff1Inline, entry.layout.class)
      entry:convert_layout(Diff2Hor)
      assert.equals(Diff1Raw, entry.layout.class)
    end)

    it("substitutes Diff1Raw when cycling onto a Diff2 target for a deleted file", function()
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("D", { layout_class = Diff1Inline })
      entry:convert_layout(Diff2Hor)
      assert.equals(Diff1Raw, entry.layout.class)
      -- Status `D` requires the b-side to be rebuilt pointing at revs.a so
      -- the single pane shows the pre-deletion content instead of being
      -- empty.
      assert.is_true(entry.layout._b_substituted)
      assert.equals(RevType.COMMIT, entry.layout.b.file.rev.type)
    end)

    it("leaves Diff1Inline alone when cycling onto it from a Diff2", function()
      -- The selector short-circuits on Diff1Inline (already single-pane),
      -- so cycling TO Diff1Inline should not be rewritten to Diff1Raw.
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("A", { layout_class = Diff2Hor })
      assert.equals(Diff1Raw, entry.layout.class)
      entry:convert_layout(Diff1Inline)
      assert.equals(Diff1Inline, entry.layout.class)
    end)

    it("round-trips Diff1Raw back to Diff2 when the file is no longer one-sided", function()
      -- `one_sided_layout = "default"` taking effect mid-session (or a
      -- modified file reached via a path that initially chose Diff1Raw)
      -- should promote back to the Diff2 target without carrying the
      -- raw substitution.
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("A", { layout_class = Diff2Hor })
      assert.equals(Diff1Raw, entry.layout.class)
      config.setup({ view = { one_sided_layout = "default" } })
      entry:convert_layout(Diff2Hor)
      assert.equals(Diff2Hor, entry.layout.class)
    end)

    it('is a no-op when the setting is "default"', function()
      config.setup({ view = { one_sided_layout = "default" } })
      local entry = make_entry("A", { layout_class = Diff2Hor })
      assert.equals(Diff2Hor, entry.layout.class)
      entry:convert_layout(Diff1Inline)
      assert.equals(Diff1Inline, entry.layout.class)
      entry:convert_layout(Diff2Hor)
      assert.equals(Diff2Hor, entry.layout.class)
    end)

    it("leaves modified files on the Diff2 target", function()
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("M", { layout_class = Diff1Inline })
      entry:convert_layout(Diff2Hor)
      assert.equals(Diff2Hor, entry.layout.class)
    end)

    it("leaves pinned Diff2 targets alone when cycling an added file", function()
      -- Pinned classes list "b" in `shared_symbols`: the view owns the
      -- working-tree b-File. Substituting to `Diff1Raw` would transfer
      -- ownership to the entry, so `FileEntry:destroy` would tear down
      -- the shared File on the next swap.
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("A", { layout_class = Diff1Inline })
      entry:convert_layout(Diff2HorPinned)
      assert.equals(Diff2HorPinned, entry.layout.class)
    end)

    it("leaves pinned Diff2 targets alone when cycling a deleted file", function()
      -- For a historical deletion in pinned mode, `revs.a` is the deletion
      -- commit itself (missing the file); substituting the raw b-side to
      -- `revs.a` would fail buffer loading.
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("D", { layout_class = Diff1Inline })
      entry:convert_layout(Diff2VerPinned)
      assert.equals(Diff2VerPinned, entry.layout.class)
    end)

    it("leaves pinned Diff1 targets alone when cycling a one-sided file", function()
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("A", { layout_class = Diff1Inline })
      entry:convert_layout(Diff1Pinned)
      assert.equals(Diff1Pinned, entry.layout.class)
    end)
  end)

  -- `FileEntry:convert_layout` rebuilds slots via `create_file` whenever the
  -- old layout's `get_file_for(sym)` returns nil. When that nil hides a file
  -- the old layout actually owned (e.g. `Diff1Raw.get_file_for("b")` with
  -- `_b_substituted`, or the forced-rebuild b in the substituted branch), the
  -- old File is dropped from the layout graph; a buffer on it would outlive
  -- the entry. The fix snapshots `old_owned` before reassigning `self.layout`
  -- and funnels any file the new `owned_files()` doesn't cover into
  -- `_extra_owned` so `FileEntry:destroy` can tear it down.
  describe("FileEntry:convert_layout orphan cleanup", function()
    local Diff2Ver = require("diffview.scene.layouts.diff_2_ver").Diff2Ver

    it(
      "re-substituting Diff1Raw on status D moves the old substituted b to _extra_owned",
      function()
        config.setup({ view = { one_sided_layout = "raw" } })
        local entry = make_entry("D")
        assert.equals(Diff1Raw, entry.layout.class)
        assert.is_true(entry.layout._b_substituted)

        local old_b = entry.layout.b.file
        helpers.eq(0, #entry._extra_owned)

        entry:convert_layout(Diff2Hor)

        -- Re-substitution produced a fresh Diff1Raw with a new windowed b.
        assert.equals(Diff1Raw, entry.layout.class)
        assert.is_true(entry.layout._b_substituted)
        assert.are_not.equal(old_b, entry.layout.b.file)

        -- The previous substituted b is now parked for teardown on
        -- `FileEntry:destroy`.
        assert.is_true(vim.tbl_contains(entry._extra_owned, old_b))
      end
    )

    it("destroying an entry tears down the orphaned substituted b", function()
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("D")
      local old_b = entry.layout.b.file

      local destroyed = false
      old_b.destroy = function(_, _)
        destroyed = true
      end

      entry:convert_layout(Diff2Hor)
      entry:destroy()

      assert.is_true(destroyed)
    end)

    it("cycling Diff1Raw back to Diff2 under default parks the substituted b", function()
      -- Entry starts as substituted Diff1Raw (status D, raw). Flipping
      -- the option to `"default"` disables re-substitution at cycle
      -- time, so the ELSE branch rebuilds a natural b via `create_file`
      -- (Diff1Raw.get_file_for("b") returns nil while _b_substituted).
      config.setup({ view = { one_sided_layout = "raw" } })
      local entry = make_entry("D")
      assert.is_true(entry.layout._b_substituted)
      local old_b = entry.layout.b.file

      config.setup({ view = { one_sided_layout = "default" } })
      entry:convert_layout(Diff2Hor)

      assert.equals(Diff2Hor, entry.layout.class)
      assert.is_true(vim.tbl_contains(entry._extra_owned, old_b))
    end)

    it("Diff2 → Diff2 cycle with a reused b leaves _extra_owned empty", function()
      config.setup({ view = { one_sided_layout = "default" } })
      local entry = make_entry("M", { layout_class = Diff2Hor })
      helpers.eq(0, #entry._extra_owned)

      local old_a = entry.layout.a.file
      local old_b = entry.layout.b.file

      entry:convert_layout(Diff2Ver)

      assert.equals(Diff2Ver, entry.layout.class)
      helpers.eq(0, #entry._extra_owned)
      -- Both windowed files are carried through by `get_file_for`.
      assert.equals(old_a, entry.layout.a.file)
      assert.equals(old_b, entry.layout.b.file)
    end)

    it("Diff1Inline → Diff2 cycle for a modified file leaves _extra_owned empty", function()
      -- `Diff1Inline:get_file_for("a")` exposes the unwindowed a_file, so
      -- the Diff2 target reuses it rather than minting a fresh one.
      config.setup({ view = { one_sided_layout = "default" } })
      local entry = make_entry("M", { layout_class = Diff1Inline })
      local old_a = entry.layout.a_file
      local old_b = entry.layout.b.file

      entry:convert_layout(Diff2Hor)

      assert.equals(Diff2Hor, entry.layout.class)
      helpers.eq(0, #entry._extra_owned)
      assert.equals(old_a, entry.layout.a.file)
      assert.equals(old_b, entry.layout.b.file)
    end)

    it("pinned-layout cycle keeps the view-owned shared b out of _extra_owned", function()
      -- The pinned b is listed in `shared_symbols`, so `Layout:owned_files`
      -- skips it in both old and new layouts: the view owns it. The fix
      -- must not drag it through `_extra_owned` and hand its teardown back
      -- to the entry.
      config.setup({ view = { one_sided_layout = "raw" } })
      local shared = {
        path = "foo.txt",
        absolute_path = vim.fn.tempname() .. "-not-used",
      } --[[@as vcs.File ]]
      local entry = make_entry("M", {
        layout_class = Diff2HorPinned,
        revs = { a = commit_rev(), b = local_rev() },
        pinned_b_file = shared,
      })
      assert.equals(shared, entry.layout.b.file)
      helpers.eq(0, #entry._extra_owned)

      entry:convert_layout(Diff2VerPinned)

      assert.equals(Diff2VerPinned, entry.layout.class)
      assert.equals(shared, entry.layout.b.file)
      assert.is_false(vim.tbl_contains(entry._extra_owned, shared))
    end)
  end)

  describe("Diff1Inline old-side binary gating", function()
    -- Minimal `self` for `_load_old_lines`: an a-side file plus a b-side
    -- window. The mock adapter records each `is_binary` probe.
    local function make_self(opts)
      local calls = {}
      local a_file = {
        path = "foo.txt",
        rev = commit_rev(),
        nulled = false,
        adapter = {
          is_binary = function()
            calls[#calls + 1] = true
            return opts.is_binary_result
          end,
        },
        is_valid = function()
          return false
        end,
        produce_data = async.wrap(function(_, callback)
          callback(nil, opts.old_lines or { "x" })
        end),
      }
      return { a_file = a_file, b = { file = { nulled = opts.b_nulled } } }, calls
    end

    it(
      "treats a deleted file's binary old side as binary",
      helpers.async_test(function()
        config.setup({})
        local self, calls = make_self({ b_nulled = true, is_binary_result = true })
        helpers.eq({}, async.await(Diff1Inline._load_old_lines(self)))
        assert.equals(1, #calls)
      end)
    )

    it(
      "skips the old-side probe for a non-nulled (modified) b-side",
      helpers.async_test(function()
        config.setup({})
        local self, calls = make_self({ b_nulled = false, is_binary_result = true })
        helpers.eq({ "x" }, async.await(Diff1Inline._load_old_lines(self)))
        assert.equals(0, #calls)
      end)
    )
  end)
end)
