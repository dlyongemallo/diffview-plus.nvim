local lib = require("diffview.lib")
local session = require("diffview.session")

describe("deferred session callbacks", function()
  local first, second, open, calls

  local function write(path, arg)
    local views = { { kind = "diffview_open", args = { arg } } }
    vim.fn.writefile({ vim.json.encode({ version = 1, views = views }) }, path .. ".diffview.json")
  end

  before_each(function()
    first, second = vim.fn.tempname(), vim.fn.tempname()
    write(first, "first")
    write(second, "second")
    vim.v.this_session = first
    session.setup()
    open, calls = lib.diffview_open, {}
    lib.diffview_open = function(args)
      return {
        open = function()
          table.insert(calls, args[1])
        end,
      }
    end
  end)

  after_each(function()
    lib.diffview_open = open
    vim.v.this_session = ""
  end)

  -- Wait for the two scheduled callbacks in order without sleeping.
  local function drain()
    local done
    vim.schedule(function()
      vim.schedule(function()
        done = true
      end)
    end)
    assert.is_true(vim.wait(3000, function()
      return done
    end))
  end

  it("does not clean up another session when the path changes before the first tick", function()
    vim.cmd("doautocmd SessionLoadPost")
    vim.v.this_session = second
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(buf, "diffview:///new/session")
    drain()
    assert.is_true(vim.api.nvim_buf_is_valid(buf))
    vim.api.nvim_buf_delete(buf, { force = true })
    assert.are.same({}, calls)
  end)

  it("does not replay another session after cleanup", function()
    vim.cmd("doautocmd SessionLoadPost")
    vim.schedule(function()
      vim.v.this_session = second
    end)
    drain()
    assert.are.same({}, calls)
  end)

  it("uses one snapshot when a writer replaces the companion between ticks", function()
    vim.cmd("doautocmd SessionLoadPost")
    vim.schedule(function()
      write(first, "replacement")
    end)
    drain()
    assert.are.same({ "first" }, calls)
  end)

  it("coalesces repeated load events for the same path", function()
    vim.cmd("doautocmd SessionLoadPost")
    vim.cmd("doautocmd SessionLoadPost")
    drain()
    assert.are.same({ "first" }, calls)
  end)

  it("cancels replay when saving the same session after cleanup", function()
    vim.cmd("doautocmd SessionLoadPost")
    vim.schedule(session.save)
    drain()
    assert.are.same({}, calls)
  end)

  it("discards an unopened view when discovery processes a new load", function()
    local create = lib.diffview_open
    lib.diffview_open = function(args)
      local view = create(args)
      if args[1] == "first" then
        lib.add_view(view)
        vim.v.this_session = second
        vim.cmd("doautocmd SessionLoadPost")
        drain()
      end
      return view
    end
    vim.cmd("doautocmd SessionLoadPost")
    assert.is_true(vim.wait(3000, function()
      return #calls > 0
    end))
    assert.are.same({ "second" }, calls)
    assert.equals(0, #lib.views)
  end)

  it("disposes replay-opened views when the session changes mid-loop", function()
    -- Reproduce the scenario where a view's own `open()` pumps the event
    -- loop (via autocmds) and a nested session load fires after the tab
    -- is already live. Without supersession-time disposal the stale tab
    -- blocks the replacement load at the honour-existing-view check.
    local triggered = false
    lib.diffview_open = function(args)
      local view = {
        open = function(self)
          self.tabpage = vim.api.nvim_get_current_tabpage()
          table.insert(calls, args[1])
          if not triggered and args[1] == "first" then
            triggered = true
            vim.v.this_session = second
            vim.cmd("doautocmd SessionLoadPost")
            drain()
          end
        end,
        close = function(self)
          self.tabpage = nil
        end,
      }
      lib.add_view(view)
      return view
    end
    vim.cmd("doautocmd SessionLoadPost")
    assert.is_true(vim.wait(3000, function()
      return vim.tbl_contains(calls, "second")
    end))
    -- Without the fix, the stale "first" tab blocks replay B and `calls`
    -- stays as { "first" }.
    assert.are.same({ "first", "second" }, calls)
    -- Clean up residual views so sibling specs start empty.
    while #lib.views > 0 do
      lib.dispose_view(lib.views[1])
    end
  end)
end)

describe("adapter ownership check", function()
  local vcs = require("diffview.vcs")
  local orig_get

  before_each(function()
    orig_get = vcs.get_adapter
  end)

  after_each(function()
    vcs.get_adapter = orig_get
  end)

  it("suppresses discovery errors for a superseded load", function()
    vcs.get_adapter = function()
      return "Not a repo"
    end
    local notified = {}
    local orig_notify = vim.notify
    vim.notify = function(msg)
      notified[#notified + 1] = msg
    end
    require("diffview.lib").diffview_open({}, nil, function()
      return false
    end)
    vim.notify = orig_notify
    assert.are.same({}, notified)
  end)

  it("still reports discovery errors for the current load", function()
    vcs.get_adapter = function()
      return "Not a repo"
    end
    local notified = {}
    local orig_notify = vim.notify
    vim.notify = function(msg)
      notified[#notified + 1] = msg
    end
    require("diffview.lib").diffview_open({}, nil, function()
      return true
    end)
    vim.notify = orig_notify
    assert.is_true(#notified > 0)
  end)
end)
