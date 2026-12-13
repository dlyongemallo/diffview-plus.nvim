local helpers = require("diffview.tests.helpers")
local lib = require("diffview.lib")
local JobStatus = require("diffview.vcs.utils").JobStatus
local AsyncListStream = require("diffview.stream").AsyncListStream

local api = vim.api

describe("closing file history during initial population", function()
  local repo, view

  before_each(function()
    repo = helpers.make_repo()
    view = lib.file_history(nil, { "-C=" .. repo })
  end)

  after_each(function()
    helpers.close_view(view)
    helpers.cleanup_repo(repo)
  end)

  it("skips queued initial work after immediate close", function()
    local calls = 0
    local safeguard = view.file_safeguard
    view.file_safeguard = function(self)
      calls = calls + 1
      return safeguard(self)
    end
    view:open()
    helpers.close_view(view)
    local drained = false
    vim.schedule(function()
      drained = true
    end)
    assert.is_true(vim.wait(2000, function()
      return drained
    end))
    assert.equals(0, calls)
    assert.is_false(api.nvim_tabpage_is_valid(view.tabpage))
  end)

  it("cancels a silent stream without waiting for the first log record", function()
    local cancelled, released, status
    local stream = AsyncListStream({
      on_close = function(shutdown)
        cancelled = shutdown and shutdown:check()
      end,
    })
    view.adapter.file_history = function()
      return stream
    end
    local update = view.panel.update_entries
    view.panel.update_entries = function(panel, callback)
      return update(panel, function(entries, result)
        status = result
        callback(entries, result)
      end)
    end
    view:open()
    assert.is_true(vim.wait(5000, function()
      return view.ready and view.panel.updating
    end))
    -- Watchdog for the regression: a blocking close pumps the event loop
    -- but never gets another record unless the producer is released.
    local timer = vim.defer_fn(function()
      released = true
      stream:push({ JobStatus.SUCCESS })
      stream:close()
    end, 1000)
    helpers.close_view(view)
    if not timer:is_closing() then
      timer:close()
    end
    assert.is_falsy(released)
    assert.is_true(cancelled)
    assert.equals(JobStatus.KILLED, status)
    assert.is_true(stream:is_closed())
  end)

  it("ignores a late successful completion after another history opens", function()
    local finish
    local update = view.panel.update_entries
    view.panel.update_entries = function(panel, callback)
      return update(panel, function(entries, status)
        finish = function()
          callback(entries, status)
        end
      end)
    end
    -- cur_file() is set before git show completes. Keep the fixture
    -- alive until both views have actually finished opening their file.
    local function opened()
      return view.cur_entry and view.cur_entry.opened
    end
    view:open()
    assert.is_true(vim.wait(5000, function()
      return finish ~= nil and opened()
    end))
    helpers.close_view(view)
    view = lib.file_history(nil, { "-C=" .. repo })
    view:open()
    assert.is_true(vim.wait(5000, function()
      return view.ready and not view.panel.updating and opened()
    end))
    local file = view:cur_file()
    finish()
    assert.equals(view, lib.get_current_view())
    assert.equals(file, view:cur_file())
  end)
end)
