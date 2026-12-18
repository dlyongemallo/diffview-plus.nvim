local lib = require("diffview.lib")
local session = require("diffview.session")

describe("session sidecar publication", function()
  local path, rename, original_views

  before_each(function()
    vim.v.this_session = vim.fn.tempname()
    path = vim.v.this_session .. ".diffview.json"
    rename, original_views = vim.uv.fs_rename, lib.views
    local view = { tabpage = vim.api.nvim_get_current_tabpage() }
    session.record_view(view, "diffview_open", { "outer" })
    lib.views = { view }
  end)

  after_each(function()
    lib.views, vim.uv.fs_rename = original_views, rename
    vim.v.this_session = ""
  end)

  local function revision()
    return vim.json.decode(vim.fn.readfile(path)[1]).views[1].args[1]
  end

  it("keeps the pending payload private while a second writer publishes", function()
    -- Pause A just before its rename. Let B complete its entire write,
    -- then allow A to publish last.
    local inner
    vim.uv.fs_rename = function(tmp, dest)
      vim.uv.fs_rename = rename
      session.record_view(lib.views[1], "diffview_open", { "inner" })
      session.save()
      inner = revision()
      return rename(tmp, dest)
    end
    session.save()
    assert.equals("inner", inner)
    assert.equals("outer", revision())
  end)

  it("preserves the last complete snapshot and removes a failed writer's temp", function()
    session.save()
    local pending
    vim.uv.fs_rename = function(tmp)
      pending = tmp
      return nil, "rename failed"
    end
    session.record_view(lib.views[1], "diffview_open", { "next" })
    session.save()
    assert.equals("outer", revision())
    assert.is_nil(vim.uv.fs_stat(pending))
  end)
end)
