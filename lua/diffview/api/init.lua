-- Public API surface for diffview+.
--
-- Usage:
--   local api = require("diffview.api")
--   api.selections.get()
--   api.set_revs("abc123..def456")
--   api.goto_location("src/a.lua", { side = "b", line = 42 })

local lazy = require("diffview.lazy")

local lib = lazy.require("diffview.lib") ---@module "diffview.lib"

local M = {}

M.selections = lazy.require("diffview.api.selections") ---@module "diffview.api.selections"
M.file_panel = lazy.require("diffview.api.file_panel") ---@module "diffview.api.file_panel"
M.line_map = lazy.require("diffview.line_map") ---@module "diffview.line_map"

---Replace the revision range of an open DiffView in-place.
---
---The file list is refreshed to reflect the new range.  File selections
---are preserved for paths that still appear in the updated diff.
---
---@param new_rev_arg string New revision argument (e.g. "abc123..def456").
---@param opts? { cached?: boolean, imply_local?: boolean, merge_base?: boolean, view?: View }
function M.set_revs(new_rev_arg, opts)
  opts = opts or {}
  local view = opts.view or lib.get_current_view()
  if not view then
    return
  end
  ---@cast view DiffView
  if not view.set_revs then
    return
  end
  view:set_revs(new_rev_arg, opts)
end

---Open a file in a DiffView and put the cursor on a line of one of its sides.
---
---@param path string File path relative to the VCS root (repo-relative).
---@param opts? DiffView.GotoLocationOpts|{ view?: View }
---@param callback? fun(location?: DiffView.Location, err?: string)
function M.goto_location(path, opts, callback)
  opts = opts or {}
  callback = callback or function() end
  local view = opts.view or lib.get_current_view()
  ---@cast view DiffView?
  if not (view and view.goto_location) then
    callback(nil, "No diff view is open.")
    return
  end
  view:goto_location(path, opts, callback)
end

return M
