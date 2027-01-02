local helpers = require("diffview.tests.helpers")
local StandardView = require("diffview.scene.views.standard.standard_view").StandardView
local line_map = require("diffview.line_map")

local api = vim.api
local eq = helpers.eq
local body = helpers.body

local function window_pool()
  local wins = {}

  return {
    ---@param lines string[]
    ---@return integer winid, integer bufnr
    open = function(lines)
      vim.cmd("new")
      local win, buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
      vim.bo[buf].buftype = "nofile"
      api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      wins[#wins + 1] = win
      return win, buf
    end,
    close_all = function()
      for _, win in ipairs(wins) do
        pcall(api.nvim_win_close, win, true)
      end
      wins = {}
    end,
  }
end

---A view whose layout is shaped like `Diff2`: two windows, `b` is the main one.
---@param a_win integer
---@param b_win integer
local function make_view(a_win, b_win)
  return setmetatable({
    cursor_map = {},
    cur_layout = {
      symbols = { "a", "b" },
      a = { id = a_win },
      b = { id = b_win },
      get_main_win = function(self)
        return self.b
      end,
    },
  }, { __index = StandardView })
end

describe("diffview.line_map map", function()
  it("leaves a line preceding every hunk untouched", function()
    eq(3, line_map.map({ { 10, 0, 11, 5 } }, 3))
  end)

  it("shifts a line following an insertion by the inserted count", function()
    eq(35, line_map.map({ { 0, 0, 1, 30 } }, 5))
  end)

  it("shifts a line following a deletion back by the deleted count", function()
    eq(5, line_map.map({ { 1, 30, 0, 0 } }, 35))
  end)

  it("maps a line inside a changed hunk to the hunk start on the new side", function()
    eq(12, line_map.map({ { 10, 4, 12, 6 } }, 11))
  end)

  it("maps a line inside a deleted hunk to the last surviving line before it", function()
    eq(4, line_map.map({ { 5, 3, 4, 0 } }, 6))
  end)

  it("accumulates deltas across several preceding hunks", function()
    eq(14, line_map.map({ { 0, 0, 1, 3 }, { 5, 4, 9, 2 } }, 13))
  end)

  it("reports a line inside a changed hunk as touched", function()
    local _, touched = line_map.map({ { 10, 4, 12, 6 } }, 11)
    assert.is_true(touched)
  end)

  it("reports a line merely shifted by a hunk as untouched", function()
    local _, touched = line_map.map({ { 0, 0, 1, 30 } }, 5)
    assert.is_false(touched)
  end)

  it("reports a line inside a deleted hunk as touched", function()
    local _, touched = line_map.map({ { 5, 3, 4, 0 } }, 6)
    assert.is_true(touched)
  end)

  it("reports a line preceding every hunk as untouched", function()
    local _, touched = line_map.map({ { 10, 0, 11, 5 } }, 3)
    assert.is_false(touched)
  end)

  it("returns the line unchanged for an empty diff", function()
    eq(7, line_map.map({}, 7))
  end)

  it("never returns a line below 1", function()
    eq(1, line_map.map({ { 1, 3, 0, 0 } }, 2))
  end)
end)

describe("diffview.line_map map_range", function()
  ---@param expected { [1]: integer, [2]: integer, [3]: boolean }
  local function check(expected, hunks, first, last)
    eq(expected, { line_map.map_range(hunks, first, last) })
  end

  it("shifts a range by the changes before it, and only those", function()
    check({ 5, 7, false }, { { 0, 0, 1, 3 }, { 4, 0, 8, 2 } }, 2, 4)
    check({ 2, 4, false }, { { 1, 3, 0, 0 } }, 5, 7)
    check({ 7, 7, false }, {}, 7, 7)
  end)

  it("takes in lines inserted within the range, but not next to it", function()
    check({ 2, 6, true }, { { 3, 0, 4, 2 } }, 2, 4)
    check({ 4, 6, false }, { { 1, 0, 2, 2 } }, 2, 4)
    check({ 2, 4, false }, { { 4, 0, 5, 2 } }, 2, 4)
  end)

  it("takes in the rewritten text of a hunk over either end", function()
    check({ 10, 15, true }, { { 10, 4, 10, 6 } }, 11, 12)
    check({ 2, 6, true }, { { 2, 2, 2, 3 } }, 3, 5)
    check({ 2, 5, true }, { { 3, 3, 3, 3 } }, 2, 4)
  end)

  it("leaves out deleted ends", function()
    check({ 3, 4, true }, { { 3, 2, 2, 0 } }, 3, 6)
    check({ 2, 3, true }, { { 4, 2, 3, 0 } }, 2, 5)
  end)

  it("ends before it starts when nothing is left", function()
    check({ 5, 4, true }, { { 5, 3, 4, 0 } }, 5, 7)
    check({ 1, 0, true }, { { 1, 3, 0, 0 } }, 1, 2)
  end)

  it("agrees with where each line of a random edit went", function()
    math.randomseed(1)
    for _ = 1, 300 do
      -- The lines are unique, so where each one went is known.
      local from, to, where = {}, {}, {}
      for i = 1, 12 do
        from[i] = "line " .. i
        local dice = math.random(8)
        if dice == 1 then
          to[#to + 1] = "added before " .. i
        end
        if dice ~= 2 then
          to[#to + 1] = from[i]
          where[i] = #to
        end
      end
      local hunks = vim.diff(
        table.concat(from, "\n") .. "\n",
        table.concat(to, "\n") .. "\n",
        { result_type = "indices" }
      )
      local first = math.random(12)
      local last = math.random(first, 12)
      local intact = where[first] ~= nil
      for i = first + 1, last do
        intact = intact and where[i] == where[i - 1] + 1
      end

      local new_first, new_last, changed =
        line_map.map_range(hunks --[[@as integer[][] ]], first, last)
      eq(not intact, changed)
      eq(where[first] or new_first, new_first)
      eq(where[last] or new_last, new_last)
      assert.is_true(1 <= new_first and new_first <= new_last + 1 and new_last <= #to)
    end
  end)
end)

describe("diffview.line_map between", function()
  it("reports a blank line as touched when the next revision is empty", function()
    for _, from in ipairs({ { "" }, { "a", "" }, { "", "a" }, { "a", "", "b" } }) do
      for i = 1, #from do
        eq({ 1, true }, { line_map.between(from, {}, i) })
      end
    end
  end)

  it("maps from an empty revision to the first line", function()
    eq({ 1, true }, { line_map.between({}, { "a", "b" }, 1) })
    eq({ 1, false }, { line_map.between({}, {}, 1) })
  end)

  it("reports a line the next revision rewrote as touched", function()
    local from = body("body", 20)
    local to = body("body", 20)
    to[5] = "body 5 rewritten"

    local lnum, touched = line_map.between(from, to, 5)

    eq(5, lnum)
    assert.is_true(touched)
  end)

  it("reports a line the next revision only shifted as untouched", function()
    local from = body("body", 20)
    local to = vim.list_extend(body("head", 30), body("body", 20))

    local lnum, touched = line_map.between(from, to, 5)

    eq(35, lnum)
    assert.is_false(touched)
  end)

  it("reports a line the next revision deleted as touched", function()
    local from = body("body", 20)
    local to = vim.list_slice(body("body", 20), 1, 10)

    local lnum, touched = line_map.between(from, to, 15)

    eq(10, lnum)
    assert.is_true(touched)
  end)

  it("reports every line of an unchanged revision as untouched", function()
    local lnum, touched = line_map.between(body("body", 20), body("body", 20), 12)

    eq(12, lnum)
    assert.is_false(touched)
  end)
end)

describe("diffview.standard_view _translate_winview", function()
  local pool = window_pool()

  after_each(pool.close_all)

  it("moves the cursor onto the same text after a prepend is dropped", function()
    local _, old = pool.open(vim.list_extend(body("head", 30), body("body", 20)))
    local _, new = pool.open(body("body", 20))

    local out = StandardView._translate_winview({ lnum = 35, topline = 30 }, old, new)

    eq(5, out.lnum)
    eq("body 5", api.nvim_buf_get_lines(new, out.lnum - 1, out.lnum, false)[1])
  end)

  it("shifts the viewport with the cursor", function()
    local _, old = pool.open(body("body", 20))
    local _, new = pool.open(vim.list_extend(body("head", 30), body("body", 20)))

    local out = StandardView._translate_winview({ lnum = 5, topline = 3 }, old, new)

    eq(35, out.lnum)
    eq(33, out.topline)
  end)

  it("leaves the dict untouched when the buffers are identical", function()
    local _, old = pool.open(body("body", 20))
    local _, new = pool.open(body("body", 20))
    local winview = { lnum = 7, topline = 4 }

    eq(winview, StandardView._translate_winview(winview, old, new))
  end)

  it("maps a line inside a deleted tail onto the last surviving line", function()
    local _, old = pool.open(body("body", 20))
    local _, new = pool.open(body("body", 5))

    eq(5, StandardView._translate_winview({ lnum = 18 }, old, new).lnum)
  end)

  it("leaves an untranslatable line past the new EOF for `winrestview` to clamp", function()
    local new_win, new = pool.open(body("body", 5))

    local out = StandardView._translate_winview({ lnum = 18 }, nil, new)

    api.nvim_win_call(new_win, function()
      vim.fn.winrestview(out)
    end)
    eq(5, api.nvim_win_get_cursor(new_win)[1])
  end)

  it("falls back to the raw dict when the source buffer is gone", function()
    local win, old = pool.open(body("body", 20))
    local _, new = pool.open(body("body", 5))
    api.nvim_win_close(win, true)
    api.nvim_buf_delete(old, { force = true })

    eq({ lnum = 18 }, StandardView._translate_winview({ lnum = 18 }, old, new))
  end)

  it("falls back to the raw dict when no source buffer was recorded", function()
    local _, new = pool.open(body("body", 5))

    eq({ lnum = 18 }, StandardView._translate_winview({ lnum = 18 }, nil, new))
  end)

  it("shifts a line sitting directly below an insertion", function()
    local _, old = pool.open(body("body", 10))
    local lines = body("body", 3)
    table.insert(lines, "inserted")
    vim.list_extend(lines, vim.list_slice(body("body", 10), 4, 10))
    local _, new = pool.open(lines)

    local out = StandardView._translate_winview({ lnum = 4 }, old, new)

    eq(5, out.lnum)
    eq("body 4", api.nvim_buf_get_lines(new, out.lnum - 1, out.lnum, false)[1])
  end)

  it("nets out a deletion and an insertion above the cursor", function()
    local _, old =
      pool.open(vim.list_extend(vim.list_extend(body("del", 2), body("keep", 5)), body("tail", 5)))
    local _, new =
      pool.open(vim.list_extend(vim.list_extend(body("keep", 5), body("new", 3)), body("tail", 5)))

    local out = StandardView._translate_winview({ lnum = 10 }, old, new)

    eq(11, out.lnum)
    eq("tail 3", api.nvim_buf_get_lines(new, out.lnum - 1, out.lnum, false)[1])
  end)

  it("maps a line inside a rewritten block to the block's first new line", function()
    local _, old =
      pool.open(vim.list_extend(vim.list_extend(body("keep", 3), body("old", 2)), body("keep", 3)))
    local _, new = pool.open(
      vim.list_extend(vim.list_extend(body("keep", 3), body("fresh", 3)), body("keep", 3))
    )

    local out = StandardView._translate_winview({ lnum = 5 }, old, new)

    eq(4, out.lnum)
    eq("fresh 1", api.nvim_buf_get_lines(new, out.lnum - 1, out.lnum, false)[1])
  end)
end)

describe("diffview.standard_view _rename_alias", function()
  it("aliases the arriving path when the leaving entry names it as its old path", function()
    local from = { path = "moved.txt", oldpath = "keep.txt", status = "R" }
    eq("keep.txt", StandardView._rename_alias(from, { path = "keep.txt", status = "M" }))
  end)

  it("aliases the arriving path when the arriving entry names the leaving one", function()
    local to = { path = "moved.txt", oldpath = "keep.txt", status = "R" }
    eq("moved.txt", StandardView._rename_alias({ path = "keep.txt", status = "M" }, to))
  end)

  it("still aliases when neither entry carries a status, as in line-trace mode", function()
    local to = { path = "moved.txt", oldpath = "keep.txt" }
    eq("moved.txt", StandardView._rename_alias({ path = "keep.txt" }, to))
  end)

  it("does not alias a copy, whose `oldpath` names a different file", function()
    -- `src.txt` survives the copy, so `copy.txt` opens on its own first
    -- change rather than inheriting the source's cursor.
    local to = { path = "copy.txt", oldpath = "src.txt", status = "C" }
    eq(nil, StandardView._rename_alias({ path = "src.txt", status = "M" }, to))
    eq(nil, StandardView._rename_alias(to, { path = "src.txt", status = "M" }))
  end)

  it("does not alias when there is no arriving entry", function()
    eq(nil, StandardView._rename_alias({ path = "moved.txt", oldpath = "keep.txt" }, nil))
  end)
end)

describe("diffview.standard_view carry snapshot/restore", function()
  local pool = window_pool()

  after_each(pool.close_all)

  it("stores the main window's view state and the buffer it came from", function()
    local a_win = pool.open(body("old", 20))
    local b_win, b_buf = pool.open(body("body", 50))
    local view = make_view(a_win, b_win)

    api.nvim_set_current_win(b_win)
    api.nvim_win_set_cursor(b_win, { 35, 0 })
    view:snapshot_main_view("file.txt")

    local saved = view.cursor_map["file.txt"]
    eq(35, saved.winview.lnum)
    eq(b_buf, saved.bufnr)
  end)

  it("translates the main window on restore", function()
    local a_win = pool.open(vim.list_extend(body("head", 30), body("body", 20)))
    local b_win = pool.open(vim.list_extend(body("head", 30), body("body", 20)))
    local view = make_view(a_win, b_win)

    api.nvim_win_set_cursor(b_win, { 35, 0 })
    view:snapshot_main_view("file.txt")

    -- The next commit shows the same path in a fresh buffer, without the
    -- 30-line prepend. That swap is what the carry has to translate across.
    local buf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(buf, 0, -1, false, body("body", 20))
    api.nvim_win_set_buf(b_win, buf)

    assert.is_true(view:restore_main_view("file.txt"))
    eq(5, api.nvim_win_get_cursor(b_win)[1])
  end)

  it("clears the entry so a re-visit falls through", function()
    local a_win = pool.open(body("body", 20))
    local b_win = pool.open(body("body", 20))
    local view = make_view(a_win, b_win)

    api.nvim_set_current_win(b_win)
    view:snapshot_main_view("file.txt")

    assert.is_true(view:restore_main_view("file.txt"))
    eq(nil, view.cursor_map["file.txt"])
    eq(false, view:restore_main_view("file.txt"))
  end)

  it("restores a state that carries no buffer, as a session sidecar does", function()
    local a_win = pool.open(body("body", 20))
    local b_win = pool.open(body("body", 20))
    local view = make_view(a_win, b_win)
    view.cursor_map["file.txt"] = { winview = { lnum = 12 } }

    assert.is_true(view:restore_main_view("file.txt"))
    eq(12, api.nvim_win_get_cursor(b_win)[1])
  end)

  it("refuses an entry that carries no view state", function()
    local a_win = pool.open(body("body", 20))
    local b_win = pool.open(body("body", 20))
    local view = make_view(a_win, b_win)
    view.cursor_map["file.txt"] = { lnum = 12 }

    eq(false, view:restore_main_view("file.txt"))
  end)

  it("skips the translation when the recorded handle now names another buffer", function()
    local a_win = pool.open(body("body", 20))
    local b_win, b_buf = pool.open(body("body", 20))
    local view = make_view(a_win, b_win)

    view.cursor_map["file.txt"] = {
      winview = { lnum = 12 },
      bufnr = b_buf,
      bufname = "/gone/from/this/session.txt",
    }

    assert.is_true(view:restore_main_view("file.txt"))
    eq(12, api.nvim_win_get_cursor(b_win)[1])
  end)

  ---Fold lines 5..15 of `win` and put the cursor inside the closed fold.
  local function cursor_on_closed_fold(win)
    api.nvim_win_call(win, function()
      vim.wo.foldmethod = "manual"
      vim.cmd("5,15fold")
    end)
    api.nvim_win_set_cursor(win, { 10, 0 })
  end

  local function fold_at_cursor(win)
    return api.nvim_win_call(win, function()
      return vim.fn.foldclosed(".")
    end)
  end

  -- #371: staging moves to another file, and coming back to a file restores
  -- its cursor. Neither is a step through one file's history.
  it("leaves folds closed when restoring a file switched back to", function()
    local a_win = pool.open(body("body", 20))
    local b_win = pool.open(body("body", 20))
    local view = make_view(a_win, b_win)

    cursor_on_closed_fold(b_win)
    view:snapshot_main_view("file.txt")

    assert.is_true(view:restore_main_view("file.txt"))
    eq(5, fold_at_cursor(b_win))
  end)

  it("opens the fold hiding a cursor carried to another revision", function()
    local a_win = pool.open(body("body", 20))
    local b_win = pool.open(body("body", 20))
    local view = make_view(a_win, b_win)

    cursor_on_closed_fold(b_win)
    view:snapshot_main_view("file.txt", nil, true)

    assert.is_true(view:restore_main_view("file.txt"))
    eq(-1, fold_at_cursor(b_win))
  end)

  it("reveals the carried cursor only once across rename aliases", function()
    local a_win = pool.open(body("body", 20))
    local b_win = pool.open(body("body", 20))
    local view = make_view(a_win, b_win)

    cursor_on_closed_fold(b_win)
    view:snapshot_main_view("new.txt", "old.txt", true)

    assert.is_true(view:restore_main_view("old.txt"))
    eq(-1, fold_at_cursor(b_win))

    api.nvim_win_call(b_win, function()
      vim.cmd("normal! zc")
    end)
    api.nvim_win_set_cursor(b_win, { 1, 0 })

    assert.is_true(view:restore_main_view("new.txt"))
    eq(10, api.nvim_win_get_cursor(b_win)[1])
    eq(5, fold_at_cursor(b_win))
  end)

  it("preserves the alias cursor without reveal when the primary key is consumed", function()
    local a_win = pool.open(body("body", 20))
    local b_win = pool.open(body("body", 20))
    local view = make_view(a_win, b_win)

    view:snapshot_main_view("new.txt", "old.txt", true)
    local state = view.cursor_map["old.txt"]
    assert.is_true(view:restore_main_view("new.txt"))
    eq(nil, view.cursor_map["new.txt"])
    eq(state, view.cursor_map["old.txt"])
    eq(nil, state.reveal)
  end)

  it("preserves the primary cursor without reveal when the alias is consumed", function()
    local a_win = pool.open(body("body", 20))
    local b_win = pool.open(body("body", 20))
    local view = make_view(a_win, b_win)

    view:snapshot_main_view("new.txt", "old.txt", true)
    local state = view.cursor_map["new.txt"]
    assert.is_true(view:restore_main_view("old.txt"))
    eq(nil, view.cursor_map["old.txt"])
    eq(state, view.cursor_map["new.txt"])
    eq(nil, state.reveal)
  end)

  it("preserves an old alias without reveal when the same path is re-snapshotted", function()
    local a_win = pool.open(body("body", 20))
    local b_win = pool.open(body("body", 20))
    local view = make_view(a_win, b_win)

    cursor_on_closed_fold(b_win)
    view:snapshot_main_view("new.txt", "old.txt", true)
    api.nvim_win_set_cursor(b_win, { 12, 0 })
    view:snapshot_main_view("new.txt", nil, false)

    assert.is_true(view:restore_main_view("old.txt"))
    eq(10, api.nvim_win_get_cursor(b_win)[1])
    eq(5, fold_at_cursor(b_win))
    assert.is_true(view:restore_main_view("new.txt"))
    eq(12, api.nvim_win_get_cursor(b_win)[1])
  end)

  it("expires reveal on an overwritten alias while preserving its other cursor", function()
    local a_win = pool.open(body("body", 20))
    local b_win = pool.open(body("body", 20))
    local view = make_view(a_win, b_win)

    cursor_on_closed_fold(b_win)
    view:snapshot_main_view("middle.txt", "old.txt", true)
    api.nvim_win_set_cursor(b_win, { 12, 0 })
    view:snapshot_main_view("new.txt", "middle.txt", true)

    assert.is_true(view:restore_main_view("old.txt"))
    eq(10, api.nvim_win_get_cursor(b_win)[1])
    eq(5, fold_at_cursor(b_win))
    assert.is_true(view:restore_main_view("middle.txt"))
    eq(12, api.nvim_win_get_cursor(b_win)[1])
    eq(-1, fold_at_cursor(b_win))
  end)
end)

describe("diffview.standard_view _is_revision_step", function()
  local function entry(path, hash)
    return { path = path, commit = { hash = hash } }
  end

  it("is a step when the arriving entry shows the same path", function()
    assert.is_true(StandardView._is_revision_step(entry("a.txt", "a"), entry("a.txt", "b"), nil))
  end)

  it("is a step when a rename links the two paths", function()
    assert.is_true(
      StandardView._is_revision_step(entry("old.txt", "a"), entry("new.txt", "b"), "new.txt")
    )
  end)

  it("is not a step between two different files", function()
    assert.is_false(StandardView._is_revision_step(entry("a.txt", "a"), entry("b.txt", "b"), nil))
  end)

  it("is not a step when the entry is rebuilt for the same commit", function()
    assert.is_false(StandardView._is_revision_step(entry("a.txt", "a"), entry("a.txt", "a"), nil))
  end)

  it("is not a step when the working-tree entry is rebuilt", function()
    assert.is_false(StandardView._is_revision_step(entry("a.txt"), entry("a.txt"), nil))
  end)

  it("is a step between the working tree and a commit of the same file", function()
    assert.is_true(StandardView._is_revision_step(entry("a.txt"), entry("a.txt", "a"), nil))
  end)

  it("is not a step when re-opening the entry being left", function()
    local e = entry("a.txt", "a")
    assert.is_false(StandardView._is_revision_step(e, e, nil))
  end)

  it("is not a step without an arriving entry", function()
    assert.is_false(StandardView._is_revision_step(entry("a.txt", "a"), nil, nil))
  end)
end)
