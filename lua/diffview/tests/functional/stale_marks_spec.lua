local config = require("diffview.config")
local fingerprint = require("diffview.diff_fingerprint")
local helpers = require("diffview.tests.helpers")
local lib = require("diffview.lib")

local eq = helpers.eq

describe("diff_fingerprint.hash", function()
  local old = helpers.body("line", 20)

  ---Change line 10 of `lines`.
  local function changed(lines, text)
    local out = vim.deepcopy(lines)
    out[10] = text
    return out
  end

  local function hash(a, b)
    return fingerprint.hash(table.concat(a, "\n") .. "\n", table.concat(b, "\n") .. "\n")
  end

  it("ignores where the change is and what surrounds it", function()
    local prefix = helpers.body("upstream", 7)
    local shifted_old = vim.list_extend(vim.deepcopy(prefix), old)
    local shifted_new = vim.list_extend(vim.deepcopy(prefix), changed(old, "new"))
    eq(hash(old, changed(old, "new")), hash(shifted_old, shifted_new))
  end)

  it("ignores context added between two changes", function()
    eq(hash({ "a", "b" }, { "A", "B" }), hash({ "a", "up", "b" }, { "A", "up", "B" }))
  end)

  it("differs when the changed text differs", function()
    helpers.neq(hash(old, changed(old, "new")), hash(old, changed(old, "newer")))
  end)

  it("tells an addition from a deletion", function()
    helpers.neq(fingerprint.hash("", "x\n"), fingerprint.hash("x\n", ""))
  end)

  it("sees a change to the final newline, but not to the line ending", function()
    helpers.neq(fingerprint.hash("a\n", "b\n"), fingerprint.hash("a\n", "b"))
    helpers.neq(fingerprint.hash("a\n", "a\n"), fingerprint.hash("a\n", "a"))
    eq(fingerprint.hash("a\n", "b\n"), fingerprint.hash("a\n", "b\r\n"))
  end)
end)

describe("diff_fingerprint content", function()
  local RevType = require("diffview.vcs.rev").RevType
  local dir, max

  before_each(function()
    dir, max = vim.fn.tempname(), fingerprint.MAX_BYTES
    vim.fn.mkdir(dir)
  end)

  after_each(function()
    fingerprint.MAX_BYTES = max
    vim.cmd("silent! %bwipeout!")
    vim.fn.delete(dir, "rf")
  end)

  local function request(status, oldpath)
    return fingerprint.request({
      path = "f.txt",
      oldpath = oldpath,
      status = status,
      kind = "working",
      revs = { a = { type = RevType.COMMIT, commit = "x" }, b = { type = RevType.LOCAL } },
      layout = {
        owned_files = function()
          return {}
        end,
      },
      adapter = { ctx = { toplevel = dir } },
    })
  end

  it("expects no new side for files that Mercurial lists as removed or missing", function()
    assert.is_nil(request("R").new)
    assert.is_nil(request("!").new)
    assert.is_not_nil(request("R", "old.txt").new)
    assert.is_not_nil(request("M").new)
  end)

  it("does not copy a large buffer", function()
    fingerprint.MAX_BYTES = 100
    helpers.write(dir, "f.txt", { "small" })
    vim.cmd.edit(dir .. "/f.txt")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, helpers.body("large", 50))
    local side = request("M").new
    assert.is_nil(side.text)
    assert.is_true(side.large)
  end)

  it("captures a buffer as writing it would store it", function()
    for _, opts in ipairs({
      { fenc = "latin1", ff = "mac", bomb = false },
      { fenc = "utf-16le", ff = "dos", bomb = true },
    }) do
      vim.cmd("silent! %bwipeout!")
      helpers.write(dir, "f.txt", { "x" })
      vim.cmd.edit(dir .. "/f.txt")
      vim.bo.fileencoding, vim.bo.fileformat, vim.bo.bomb = opts.fenc, opts.ff, opts.bomb
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { "café", "naïve" })
      local text = request("M").new.text
      vim.cmd("silent write")
      local fd = assert(io.open(dir .. "/f.txt", "rb"))
      eq(fd:read("*a"), text)
      fd:close()
    end
  end)

  local function compute(request)
    local done, result = false, nil
    fingerprint.compute({}, request, nil, function(value)
      done, result = true, value
    end)
    assert.is_true(vim.wait(5000, function()
      return done
    end))
    return result
  end

  it("does not read the index in place of a large index buffer", function()
    local rev = { type = RevType.STAGE, stage = 0 }
    assert.is_nil(
      compute({ new = { path = "f.txt", absolute_path = "", rev = rev, large = true } })
    )
  end)

  it("stops reading a file that grew too large after it was checked", function()
    fingerprint.MAX_BYTES = 100
    helpers.write(dir, "f.txt", helpers.body("large", 50))
    local fs_lstat = vim.uv.fs_lstat
    vim.uv.fs_lstat = function(path)
      local stat = fs_lstat(path)
      if stat then
        stat.size = 1
      end
      return stat
    end
    local ok, result = pcall(compute, {
      new = { path = "f.txt", absolute_path = dir .. "/f.txt", rev = { type = RevType.LOCAL } },
    })
    vim.uv.fs_lstat = fs_lstat
    assert(ok, result)
    assert.is_nil(result)
  end)

  it("does not open a named pipe, which would block", function()
    helpers.run({ "mkfifo", dir .. "/pipe" }, dir)
    local done, result = false, nil
    fingerprint.compute(
      {},
      {
        new = { path = "pipe", absolute_path = dir .. "/pipe", rev = { type = RevType.LOCAL } },
      },
      nil,
      function(value)
        done, result = true, value
      end
    )
    assert.is_true(vim.wait(5000, function()
      return done
    end))
    assert.is_nil(result)
  end)
end)

describe("file_panel.expire_marks", function()
  local repo, view, original, store, notify

  local function setup(opts)
    config.setup(vim.tbl_deep_extend("force", {
      file_panel = { expire_marks = true },
      persist_selections = { enabled = true, path = store },
    }, opts or {}))
  end

  local function open(args)
    view = lib.diffview_open(vim.list_extend({ "-C=" .. repo }, args or {}))
    view:open()
    assert.is_true(vim.wait(10000, function()
      return view.ready and view.initialized and view.cur_entry ~= nil
    end))
  end

  local function entry(path)
    for _, file in view.files:iter() do
      if file.path == path then
        return file
      end
    end
  end

  local function is_marked(path)
    return view.panel:is_selected(entry(path))
  end

  local function mark(path)
    view.panel:select_file(entry(path))
    assert.is_true(vim.wait(5000, function()
      local baseline = view._mark_baselines["working:" .. path]
      return baseline and baseline.fingerprint ~= nil
    end))
  end

  ---Refresh, and wait for the marks to have been checked.
  local function refresh()
    local done, checked = false, false
    local find = view._check_marks
    view._check_marks = require("diffview.async").wrap(function(self, callback)
      local expired = require("diffview.async").await(find(self))
      checked = true
      callback(expired)
    end)
    view:update_files(function()
      done = true
    end)
    assert.is_true(vim.wait(10000, function()
      return done and checked and not view._refreshing_marks
    end))
    view._check_marks = nil
  end

  before_each(function()
    original = vim.deepcopy(config.get_config())
    notify, vim.notify = vim.notify, function() end
    store = vim.fn.tempname()
    repo = helpers.make_repo()
    helpers.write(repo, "a.txt", helpers.body("a", 20))
    helpers.write(repo, "b.txt", helpers.body("b", 20))
    vim.fn.writefile({}, repo .. "/empty.txt")
    helpers.commit(repo, "base")
    helpers.write(repo, "a.txt", vim.list_extend(helpers.body("a", 20), { "reviewed" }))
    helpers.write(repo, "b.txt", vim.list_extend(helpers.body("b", 20), { "reviewed" }))
    helpers.write(repo, "empty.txt", { "reviewed" })
    helpers.write(repo, "new.txt", { "reviewed" })
    setup()
  end)

  after_each(function()
    helpers.close_view(view)
    view = nil
    config.setup(original)
    vim.notify = notify
    vim.cmd("silent! %bwipeout!")
    vim.fn.delete(repo, "rf")
    vim.fn.delete(store)
  end)

  it("unmarks only the files that were rewritten", function()
    open()
    for _, path in ipairs({ "a.txt", "b.txt", "empty.txt", "new.txt" }) do
      mark(path)
    end
    refresh()
    for _, path in ipairs({ "a.txt", "b.txt", "empty.txt", "new.txt" }) do
      assert.is_true(is_marked(path), path)
    end

    for _, path in ipairs({ "a.txt", "empty.txt", "new.txt" }) do
      helpers.write(repo, path, { "rewritten" })
    end
    refresh()
    assert.is_false(is_marked("a.txt"))
    assert.is_false(is_marked("empty.txt"))
    assert.is_false(is_marked("new.txt"))
    assert.is_true(is_marked("b.txt"))
  end)

  ---Hold back every `compute` until its entry in the returned list is called.
  local function hold_compute()
    local original_compute, held = fingerprint.compute, {}
    fingerprint.compute = require("diffview.async").wrap(function(_, _, _, callback)
      held[#held + 1] = callback
    end, 4)
    return held, function()
      fingerprint.compute = original_compute
    end
  end

  local function wait_for(held, count)
    assert.is_true(vim.wait(5000, function()
      return #held >= count
    end))
  end

  it("ignores a check that a newer refresh superseded", function()
    open()
    mark("b.txt")
    vim.wait(200)
    local current = view._mark_baselines["working:b.txt"].fingerprint
    local held, restore = hold_compute()
    local ok, err = pcall(function()
      view:refresh_marks()
      wait_for(held, 1)
      view:refresh_marks()
      held[1]("outdated")
      wait_for(held, 2)
      assert.is_true(is_marked("b.txt"))
      held[2](current)
      vim.wait(50)
      assert.is_true(is_marked("b.txt"))
    end)
    restore()
    assert(ok, err)
  end)

  it("saves only the newest pending fingerprint when the view closes", function()
    open()
    local held, restore = hold_compute()
    local ok, err = pcall(function()
      view.panel:select_file(entry("b.txt"))
      view.panel:deselect_file(entry("b.txt"))
      view.panel:select_file(entry("b.txt"))
      wait_for(held, 2)
      helpers.close_view(view)
      held[1]("outdated")
      vim.wait(50)
      held[2]("newest")
      local saved
      vim.wait(5000, function()
        saved = select(3, require("diffview.selection_store").load(repo .. ":"))
        return saved["working:b.txt"] == "newest"
      end)
      eq("newest", saved["working:b.txt"])
    end)
    restore()
    assert(ok, err)
  end)

  it("still checks marks after an error while fingerprinting", function()
    open()
    local compute = fingerprint.compute
    fingerprint.compute = function()
      error("boom")
    end
    for _, path in ipairs({ "a.txt", "b.txt" }) do
      pcall(view.panel.select_file, view.panel, entry(path))
    end
    vim.wait(100)
    fingerprint.compute = compute
    refresh()
    assert.is_true(is_marked("b.txt"))
    helpers.write(repo, "b.txt", { "rewritten" })
    refresh()
    assert.is_false(is_marked("b.txt"))
    assert.is_true(is_marked("a.txt"))
  end)

  describe("content that changes around marking", function()
    before_each(function()
      setup({ file_panel = { expire_marks = false } })
    end)

    local function is_stale(path)
      return view.panel:is_stale(entry(path))
    end

    local function show(path)
      view:set_file(entry(path), true)
      assert.is_true(vim.wait(5000, function()
        local file = view.cur_layout.b.file
        return view.cur_entry.path == path and file:is_valid()
      end))
      return view.cur_layout.b.file.bufnr
    end

    it("does not adopt a rewrite made right after marking an unopened file", function()
      open()
      view.panel:select_file(entry("b.txt"))
      helpers.write(repo, "b.txt", { "unseen" })
      refresh()
      vim.wait(5000, function()
        return is_stale("b.txt")
      end)
      assert.is_true(is_stale("b.txt"))
      view.panel:deselect_file(entry("b.txt"))
      mark("b.txt")
      refresh()
      assert.is_false(is_stale("b.txt"))
    end)

    it("does not adopt a change staged right after marking an unopened file", function()
      helpers.run({ "git", "add", "b.txt" }, repo)
      open({ "--cached" })
      view.panel:select_file(entry("b.txt"))
      helpers.write(repo, "b.txt", { "unseen" })
      helpers.run({ "git", "add", "b.txt" }, repo)
      refresh()
      vim.wait(5000, function()
        return is_stale("b.txt")
      end)
      assert.is_true(is_stale("b.txt"))
    end)

    it("ignores a change staged to another file right after marking", function()
      helpers.run({ "git", "add", "a.txt", "b.txt" }, repo)
      open({ "--cached" })
      view.panel:select_file(entry("b.txt"))
      helpers.run({ "git", "add", "new.txt" }, repo)
      refresh()
      refresh()
      assert.is_false(is_stale("b.txt"))
    end)

    it("compares against an empty buffer on display, not an unseen rewrite", function()
      vim.fn.writefile({}, repo .. "/b.txt")
      open()
      local bufnr = show("b.txt")
      mark("b.txt")
      refresh()
      assert.is_false(is_stale("b.txt"))
      view.panel:deselect_file(entry("b.txt"))
      helpers.write(repo, "b.txt", { "unseen" })
      mark("b.txt")
      refresh()
      assert.is_true(is_stale("b.txt"))

      -- Having been told so and reloaded the buffer, the user can mark the
      -- rewrite.
      vim.api.nvim_buf_call(bufnr, function()
        vim.cmd("edit")
      end)
      view.panel:deselect_file(entry("b.txt"))
      mark("b.txt")
      refresh()
      assert.is_false(is_stale("b.txt"))
    end)

    it("compares against an empty buffer opened by the user", function()
      vim.fn.writefile({}, repo .. "/b.txt")
      open()
      vim.cmd.split(repo .. "/b.txt")
      helpers.write(repo, "b.txt", { "unseen" })
      mark("b.txt")
      refresh()
      assert.is_true(is_stale("b.txt"))
    end)

    it("tells an empty buffer from one holding an empty line", function()
      vim.fn.writefile({ "" }, repo .. "/b.txt")
      open()
      vim.cmd.split(repo .. "/b.txt")
      mark("b.txt")
      refresh()
      assert.is_false(is_stale("b.txt"))
      vim.fn.writefile({}, repo .. "/b.txt")
      refresh()
      assert.is_true(is_stale("b.txt"))
    end)

    it("follows unsaved edits of an index buffer", function()
      helpers.run({ "git", "add", "b.txt" }, repo)
      open({ "--cached" })
      local bufnr = show("b.txt")
      local function edit(text)
        vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, { text })
      end
      mark("b.txt")
      refresh()
      assert.is_false(is_stale("b.txt"))
      edit("edited")
      refresh()
      assert.is_true(is_stale("b.txt"))

      view.panel:deselect_file(entry("b.txt"))
      mark("b.txt")
      refresh()
      assert.is_false(is_stale("b.txt"))
      vim.api.nvim_buf_call(bufnr, function()
        vim.cmd("silent write")
      end)
      assert.is_false(vim.bo[bufnr].modified)
      refresh()
      assert.is_false(is_stale("b.txt"))
    end)

    it("compares against the index buffer on display, not an unseen change", function()
      helpers.run({ "git", "add", "b.txt" }, repo)
      open({ "--cached" })
      show("b.txt")
      helpers.write(repo, "a.txt", { "unrelated" })
      helpers.run({ "git", "add", "a.txt" }, repo)
      mark("b.txt")
      refresh()
      assert.is_false(is_stale("b.txt"))
      view.panel:deselect_file(entry("b.txt"))
      show("b.txt")
      helpers.write(repo, "b.txt", { "unseen" })
      helpers.run({ "git", "add", "b.txt" }, repo)
      mark("b.txt")
      refresh()
      assert.is_true(is_stale("b.txt"))
    end)
  end)

  it("ignores warnings printed while reading from the VCS", function()
    open()
    local request = fingerprint.request(entry("b.txt"))
    local function compute(adapter)
      local result
      fingerprint.compute(adapter, request, nil, function(value)
        result = value
      end)
      vim.wait(5000, function()
        return result ~= nil
      end)
      return result
    end
    local noisy = setmetatable({
      bin = function()
        return "sh"
      end,
      get_show_args = function(_, ...)
        local args = view.adapter:get_show_args(...)
        return vim.list_extend(
          { "-c", 'echo warning >&2; exec "$@"', "sh", view.adapter:bin() },
          args
        )
      end,
    }, { __index = view.adapter })
    eq(assert(compute(view.adapter)), compute(noisy))
  end)

  it("stops reading large content from the VCS", function()
    helpers.write(repo, "b.txt", helpers.body("large", 100000))
    helpers.commit(repo, "large")
    helpers.write(repo, "b.txt", { "small" })
    open()
    local Job = require("diffview.job").Job
    local max, kill, kills = fingerprint.MAX_BYTES, Job.kill, 0
    fingerprint.MAX_BYTES = 1000
    Job.kill = function(...)
      kills = kills + 1
      return kill(...)
    end
    local done, result, memo = false, nil, nil
    local ok, err = pcall(function()
      fingerprint.compute(
        view.adapter,
        fingerprint.request(entry("b.txt")),
        nil,
        function(value, new_memo)
          done, result, memo = true, value, new_memo
        end
      )
      assert.is_true(vim.wait(5000, function()
        return done
      end))
    end)
    fingerprint.MAX_BYTES, Job.kill = max, kill
    assert(ok, err)
    eq(1, kills)
    assert.is_nil(result)
    -- Remembered, so that the next refresh does not read it again.
    assert.is_nil(assert(memo).fingerprint)
  end)

  describe("when disabled", function()
    local selections = require("diffview.api").selections

    before_each(function()
      setup({ file_panel = { expire_marks = false } })
    end)

    local function panel_text()
      return table.concat(vim.api.nvim_buf_get_lines(view.panel.bufid, 0, -1, false), "\n")
    end

    it("shows rewritten files as stale until the rewrite is undone", function()
      open()
      mark("a.txt")
      mark("b.txt")
      refresh()
      assert.is_nil(panel_text():find("stale", 1, true))

      local changes = 0
      local function on_change()
        changes = changes + 1
      end
      DiffviewGlobal.emitter:on("selection_changed", on_change)
      local reviewed = vim.fn.readfile(repo .. "/b.txt")
      helpers.write(repo, "b.txt", { "rewritten" })
      refresh()
      refresh()
      DiffviewGlobal.emitter:off(on_change)
      eq(1, changes)
      assert.is_true(is_marked("b.txt"))
      assert.is_true(selections.is_stale("b.txt"))
      assert.is_false(selections.is_stale("a.txt"))
      assert.is_truthy(panel_text():find("◪ b.txt", 1, true) or panel_text():find("◪ .*b%.txt"))
      assert.is_truthy(panel_text():find("1 reviewed file(s) stale", 1, true))

      helpers.write(repo, "b.txt", reviewed)
      refresh()
      assert.is_false(selections.is_stale("b.txt"))
      assert.is_nil(panel_text():find("stale", 1, true))
    end)

    it("clears the flag once the file is marked again", function()
      open()
      mark("b.txt")
      helpers.write(repo, "b.txt", { "rewritten" })
      refresh()
      view.panel:deselect_file(entry("b.txt"))
      assert.is_false(selections.is_stale("b.txt"))
      mark("b.txt")
      refresh()
      assert.is_true(is_marked("b.txt"))
      assert.is_false(selections.is_stale("b.txt"))
    end)

    ---Press `w` with the panel cursor on `path`.
    local function toggle(path)
      view.panel:focus()
      view.panel:highlight_file(entry(path))
      view.emitter:emit("toggle_select_entry")
    end

    it("marks a stale file as reviewed again on toggle, then unmarks it", function()
      open()
      mark("b.txt")
      helpers.write(repo, "b.txt", { "rewritten" })
      refresh()
      assert.is_true(selections.is_stale("b.txt"))

      toggle("b.txt")
      assert.is_true(is_marked("b.txt"))
      assert.is_false(selections.is_stale("b.txt"))
      assert.is_true(vim.wait(5000, function()
        return view._mark_baselines["working:b.txt"].fingerprint ~= nil
      end))
      refresh()
      assert.is_false(selections.is_stale("b.txt"))

      helpers.write(repo, "b.txt", { "rewritten again" })
      refresh()
      assert.is_true(selections.is_stale("b.txt"))
      toggle("b.txt")
      toggle("b.txt")
      assert.is_false(is_marked("b.txt"))
    end)

    it("keeps a mark stale when a tool restores the selection", function()
      open()
      mark("b.txt")
      helpers.write(repo, "b.txt", { "rewritten" })
      refresh()
      selections.set(selections.get_paths())
      selections.select({ "b.txt" })
      assert.is_true(selections.is_stale("b.txt"))
    end)

    it("does not hide stale files", function()
      open()
      mark("a.txt")
      mark("b.txt")
      view.panel:toggle_hide_selected()
      helpers.write(repo, "b.txt", { "rewritten" })
      refresh()
      local shown = vim.tbl_map(function(file)
        return file.path
      end, view.panel:ordered_file_list())
      eq({ "b.txt", "empty.txt", "new.txt" }, shown)
      assert.is_truthy(panel_text():find("b.txt", 1, true))
      assert.is_nil(panel_text():find("a.txt", 1, true))
      assert.is_truthy(panel_text():find("1 reviewed file(s) hidden", 1, true))
    end)

    it("marks a stale file anew when its old buffer is still loaded", function()
      open()
      view:set_file(entry("b.txt"))
      assert.is_true(vim.wait(5000, function()
        return vim.fn.bufloaded(repo .. "/b.txt") == 1
      end))
      mark("b.txt")
      view:set_file(entry("new.txt"))
      assert.is_true(vim.wait(5000, function()
        return vim.fn.bufwinid(repo .. "/b.txt") == -1
      end))
      helpers.write(repo, "b.txt", { "rewritten" })
      refresh()
      assert.is_true(selections.is_stale("b.txt"))

      mark("b.txt")
      refresh()
      assert.is_false(selections.is_stale("b.txt"))
    end)

    it("notices an unsaved deletion of the whole text", function()
      open()
      view:set_file(entry("b.txt"))
      assert.is_true(vim.wait(5000, function()
        return vim.fn.bufloaded(repo .. "/b.txt") == 1
      end))
      mark("b.txt")
      vim.api.nvim_buf_set_lines(vim.fn.bufnr(repo .. "/b.txt"), 0, -1, false, {})
      refresh()
      assert.is_true(selections.is_stale("b.txt"))
    end)

    it("notices an unsaved edit of a buffer with a byte order mark", function()
      local lines = vim.list_extend(helpers.body("b", 20), { "reviewed" })
      lines[1] = "\239\187\191" .. lines[1]
      vim.fn.writefile(lines, repo .. "/b.txt", "b")
      open()
      view:set_file(entry("b.txt"))
      assert.is_true(vim.wait(5000, function()
        return vim.fn.bufloaded(repo .. "/b.txt") == 1
      end))
      local bufnr = vim.fn.bufnr(repo .. "/b.txt")
      assert.is_true(vim.bo[bufnr].bomb)
      mark("b.txt")
      refresh()
      assert.is_false(selections.is_stale("b.txt"))
      vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, { "unsaved" })
      refresh()
      assert.is_true(selections.is_stale("b.txt"))
    end)

    it("notices a removed final newline", function()
      open()
      mark("b.txt")
      local lines = vim.list_extend(helpers.body("b", 20), { "reviewed" })
      vim.fn.writefile(lines, repo .. "/b.txt", "b")
      refresh()
      assert.is_true(selections.is_stale("b.txt"))
    end)

    it("compares where a symlink points, not what it points to", function()
      vim.fn.writefile({ "same" }, repo .. "/one")
      vim.fn.writefile({ "same" }, repo .. "/two")
      local link = repo .. "/link"
      assert(vim.uv.fs_symlink("one", link))
      open()
      mark("link")
      vim.fn.writefile({ "different" }, repo .. "/one")
      refresh()
      assert.is_false(selections.is_stale("link"))
      vim.fn.delete(link)
      assert(vim.uv.fs_symlink("two", link))
      refresh()
      assert.is_true(selections.is_stale("link"))
    end)

    it("does not trust the default index when another is in use", function()
      local index = vim.fn.tempname()
      helpers.run({ "git", "add", "-A" }, repo)
      vim.uv.fs_copyfile(repo .. "/.git/index", index)
      vim.env.GIT_INDEX_FILE = index
      local ok, err = pcall(function()
        open({ "--cached" })
        view.panel:select_file(entry("b.txt"))
        refresh()
        refresh()
        helpers.write(repo, "b.txt", { "rewritten" })
        helpers.run({ "git", "add", "b.txt" }, repo)
        refresh()
        assert.is_true(selections.is_stale("b.txt"))
      end)
      vim.env.GIT_INDEX_FILE = nil
      vim.fn.delete(index)
      assert(ok, err)
    end)

    it("recovers once content that could not be read becomes readable", function()
      open()
      local compute, failed = fingerprint.compute, false
      fingerprint.compute = function(_, _, _, callback)
        failed = true
        return require("diffview.async").wrap(function(cb)
          cb(nil)
        end)(callback)
      end
      view.panel:select_file(entry("b.txt"))
      assert.is_true(vim.wait(5000, function()
        return failed
      end))
      vim.wait(50)
      fingerprint.compute = compute
      refresh()
      helpers.write(repo, "b.txt", { "rewritten" })
      refresh()
      assert.is_true(selections.is_stale("b.txt"))
    end)

    it("saves a fingerprint that is still pending when the view closes", function()
      open()
      view.panel:select_file(entry("b.txt"))
      assert.is_nil(view._mark_baselines["working:b.txt"].fingerprint)
      helpers.close_view(view)
      assert.is_true(vim.wait(5000, function()
        local _, _, saved = require("diffview.selection_store").load(repo .. ":")
        return saved["working:b.txt"] ~= nil
      end))
      helpers.write(repo, "b.txt", { "rewritten" })
      open()
      assert.is_true(vim.wait(5000, function()
        return selections.is_stale("b.txt")
      end))
    end)

    it("does not compare large content", function()
      local max = fingerprint.MAX_BYTES
      fingerprint.MAX_BYTES = 100
      local ok, err = pcall(function()
        open()
        for _, path in ipairs({ "b.txt", "new.txt" }) do
          view.panel:select_file(entry(path))
        end
        refresh()
        helpers.write(repo, "b.txt", helpers.body("rewritten", 20))
        helpers.write(repo, "new.txt", { "rewritten" })
        refresh()
        assert.is_false(selections.is_stale("b.txt"))
        assert.is_true(selections.is_stale("new.txt"))
      end)
      fingerprint.MAX_BYTES = max
      assert(ok, err)
    end)

    it("keeps navigation working when the current file becomes hidden", function()
      open()
      mark("b.txt")
      view.panel:toggle_hide_selected()
      local reviewed = vim.fn.readfile(repo .. "/b.txt")
      helpers.write(repo, "b.txt", { "rewritten" })
      refresh()
      for _, case in ipairs({ { "next_file", "empty.txt" }, { "prev_file", "a.txt" } }) do
        helpers.write(repo, "b.txt", { "rewritten" })
        refresh()
        view.panel:set_cur_file(entry("b.txt"))
        helpers.write(repo, "b.txt", reviewed)
        refresh()
        eq(case[2], view.panel[case[1]](view.panel).path)
      end
    end)

    it("finds a mark stale after reopening", function()
      open()
      mark("b.txt")
      helpers.close_view(view)
      helpers.write(repo, "b.txt", { "rewritten" })
      open()
      assert.is_true(vim.wait(5000, function()
        return selections.is_stale("b.txt")
      end))
    end)
  end)

  it("compares against the displayed buffer, not an unseen rewrite", function()
    open()
    eq("a.txt", view.cur_entry.path)
    assert.is_true(vim.wait(5000, function()
      return vim.fn.bufloaded(repo .. "/a.txt") == 1
    end))
    helpers.write(repo, "a.txt", { "written before the mark, never displayed" })
    mark("a.txt")
    refresh()
    assert.is_false(is_marked("a.txt"))
  end)

  it("lets a file be marked again after its mark expired", function()
    open()
    mark("b.txt")
    helpers.write(repo, "b.txt", { "rewritten" })
    refresh()
    assert.is_false(is_marked("b.txt"))
    mark("b.txt")
    refresh()
    assert.is_true(is_marked("b.txt"))
  end)

  it("notices a rewrite made while the view was closed", function()
    open()
    mark("a.txt")
    mark("b.txt")
    helpers.close_view(view)
    helpers.write(repo, "b.txt", { "rewritten" })

    open()
    assert.is_true(vim.wait(5000, function()
      return not is_marked("b.txt")
    end))
    assert.is_true(is_marked("a.txt"))
  end)

  it("adopts marks saved without a fingerprint", function()
    require("diffview.selection_store").save(repo .. ":", { "working:b.txt" })
    open()
    assert.is_true(vim.wait(5000, function()
      return view._mark_baselines["working:b.txt"] ~= nil
    end))
    assert.is_true(is_marked("b.txt"))
    helpers.write(repo, "b.txt", { "rewritten" })
    refresh()
    assert.is_false(is_marked("b.txt"))
  end)

  it("keeps a mark across a rebase that leaves the file's changes alone", function()
    helpers.commit(repo, "feature")
    local head = helpers.run({ "git", "rev-parse", "HEAD" }, repo)
    open({ head .. "~1.." .. head })
    mark("a.txt")
    mark("b.txt")

    -- Upstream prepends to both files. The rebased commit also alters `b`.
    helpers.run({ "git", "checkout", "-q", "--detach", head .. "~1" }, repo)
    local up_a = vim.list_extend(helpers.body("up", 5), helpers.body("a", 20))
    local up_b = vim.list_extend(helpers.body("up", 5), helpers.body("b", 20))
    helpers.write(repo, "a.txt", up_a)
    helpers.write(repo, "b.txt", up_b)
    helpers.commit(repo, "upstream")
    helpers.write(repo, "a.txt", vim.list_extend(up_a, { "reviewed" }))
    helpers.write(repo, "b.txt", vim.list_extend(up_b, { "not reviewed" }))
    helpers.commit(repo, "rebased")
    local rebased = helpers.run({ "git", "rev-parse", "HEAD" }, repo)

    view:set_revs(rebased .. "~1.." .. rebased)
    assert.is_true(vim.wait(10000, function()
      return entry("b.txt") and not is_marked("b.txt") and not view._refreshing_marks
    end))
    assert.is_true(is_marked("a.txt"))
  end)
end)
