-- Public API for decorating and ordering the file panel of a DiffView.

local lazy = require("diffview.lazy")

local file_panel = lazy.require("diffview.scene.views.diff.file_panel") ---@module "diffview.scene.views.diff.file_panel"
local lib = lazy.require("diffview.lib") ---@module "diffview.lib"

local M = {}

---Return the file panel of the given view, or nil if the view is not a DiffView.
---@param view View?
---@return FilePanel?
local function get_panel(view)
  view = view or lib.get_current_view()
  ---@cast view DiffView?
  local panel = view and view.panel
  -- Only DiffView has a file panel with selections.
  return panel and panel.selected_files and panel or nil
end

---Rerender the file panel, e.g., after what an annotation provider returns has
---changed.
---@param view View? View to refresh (defaults to current view).
function M.refresh(view)
  local panel = get_panel(view)
  if panel and panel:buf_loaded() then
    panel:render()
    panel:redraw()
  end
end

---Register a function that supplies text to show after each file's stats, in
---every DiffView. It runs for every file on every render, so it must be cheap.
---@param provider diffview.FileAnnotationProvider
---@return fun() unregister
function M.register_annotation_provider(provider)
  assert(type(provider) == "function", "'provider' must be a function!")
  local providers = file_panel.annotation_providers
  -- Wrapped so that registering a function twice yields two registrations.
  local registration = { fn = provider }
  providers[#providers + 1] = registration

  return function()
    for i, other in ipairs(providers) do
      if other == registration then
        table.remove(providers, i)
        return
      end
    end
  end
end

---Show and navigate the files in the given order, within each section. Files
---that are not listed come last, in their usual order. This switches the panel
---to the "list" listing style. Pass nil to go back to the usual order.
---@param paths string[]? Paths in order (relative to VCS root).
---@param opts? { view?: View }
function M.set_order(paths, opts)
  assert(paths == nil or type(paths) == "table", "'paths' must be a list or nil!")
  local panel = get_panel(opts and opts.view)
  if panel then
    panel:set_file_order(paths)
  end
end

return M
