local lazy = require("diffview.lazy")

local Diff1 = lazy.access("diffview.scene.layouts.diff_1", "Diff1") ---@type Diff1|LazyModule
local Diff2Hor = lazy.access("diffview.scene.layouts.diff_2_hor", "Diff2Hor") ---@type Diff2Hor|LazyModule
local Diff2Ver = lazy.access("diffview.scene.layouts.diff_2_ver", "Diff2Ver") ---@type Diff2Ver|LazyModule
local Diff3Hor = lazy.access("diffview.scene.layouts.diff_3_hor", "Diff3Hor") ---@type Diff3Hor|LazyModule
local Diff3Ver = lazy.access("diffview.scene.layouts.diff_3_ver", "Diff3Ver") ---@type Diff3Ver|LazyModule
local Diff4Mixed = lazy.access("diffview.scene.layouts.diff_4_mixed", "Diff4Mixed") ---@type Diff4Mixed|LazyModule
local EventEmitter = lazy.access("diffview.events", "EventEmitter") ---@type EventEmitter|LazyModule
local File = lazy.access("diffview.vcs.file", "File") ---@type vcs.File|LazyModule
local Signal = lazy.access("diffview.control", "Signal") ---@type Signal|LazyModule
local config = lazy.require("diffview.config") ---@module "diffview.config"
local oop = lazy.require("diffview.oop") ---@module "diffview.oop"
local utils = lazy.require("diffview.utils") ---@module "diffview.utils"

local api = vim.api
local M = {}

-- Boolean diffopt flags that can be toggled.
local diffopt_bool_flags = {
  "indent-heuristic",
  "iwhite",
  "iwhiteall",
  "iwhiteeol",
  "iblank",
  "icase",
}

---Apply configured diffopt overrides, saving the original value on the view.
---Split the current global diffopt into its comma-separated flags.
---@return string[]
local function get_diffopt_parts()
  return vim.split(vim.o.diffopt, ",", { trimempty = true })
end

---Write parts back to the global diffopt option.
---@param parts string[]
local function set_diffopt_parts(parts)
  vim.o.diffopt = table.concat(parts, ",")
end

---@param parts string[]
---@param prefix string # Remove entries beginning with this prefix (e.g., "algorithm:").
local function strip_prefix(parts, prefix)
  for i = #parts, 1, -1 do
    if parts[i]:sub(1, #prefix) == prefix then
      table.remove(parts, i)
    end
  end
end

---@param parts string[]
---@param value string # Remove entries that exactly match this value (e.g., "iwhite").
local function strip_exact(parts, value)
  for i = #parts, 1, -1 do
    if parts[i] == value then
      table.remove(parts, i)
    end
  end
end

---@param parts string[]
---@param prefix string
---@return string[]
local function find_all_prefix(parts, prefix)
  local found = {}
  for _, v in ipairs(parts) do
    if v:sub(1, #prefix) == prefix then
      found[#found + 1] = v
    end
  end
  return found
end

---@param parts string[]
---@param value string
---@return string|false
local function find_exact(parts, value)
  for _, v in ipairs(parts) do
    if v == value then
      return v
    end
  end
  return false
end

---@param parts string[]
---@param prefix string
---@param applied string|false
---@return boolean has_applied, boolean has_other
local function inspect_prefix(parts, prefix, applied)
  local has_applied = false
  local has_other = false
  for _, v in ipairs(parts) do
    if v:sub(1, #prefix) == prefix then
      if v == applied then
        has_applied = true
      else
        has_other = true
      end
    end
  end
  return has_applied, has_other
end

---@class diffview.DiffoptChange
---@field is_prefix boolean
---@field saved string[]
---@field applied string|false

---Record a per-key `'diffopt'` mutation, preserving the pre-override `saved`
---entries across repeated `apply_diffopt` calls on the same view.
---@param changes table<string, diffview.DiffoptChange>
---@param key string
---@param is_prefix boolean
---@param saved_vals string[]
---@param applied_val string|false
local function record_diffopt_change(changes, key, is_prefix, saved_vals, applied_val)
  local entry = changes[key]
  if not entry then
    changes[key] = { is_prefix = is_prefix, saved = saved_vals, applied = applied_val }
  else
    entry.applied = applied_val
  end
end

---@param parts string[]
---@param saved string[]
---@param changes table<string, diffview.DiffoptChange>
---@param prefix string
---@param val string
local function apply_prefix_diffopt(parts, saved, changes, prefix, val)
  local entry = changes[prefix]
  if entry then
    local has_applied, has_other = inspect_prefix(parts, prefix, entry.applied)
    if not has_applied or has_other then
      -- User manually edited this key since the previous apply; preserve it.
      return
    end
  end
  record_diffopt_change(changes, prefix, true, find_all_prefix(saved, prefix), val)
  strip_prefix(parts, prefix)
  parts[#parts + 1] = val
end

---@param view View
local function apply_diffopt(view)
  local conf = config.get_config().diffopt
  if not conf or vim.tbl_isempty(conf) then
    return
  end

  local saved = view._saved_diffopt
  local is_first_apply = not saved
  if not saved then
    saved = get_diffopt_parts()
    view._saved_diffopt = saved
  end

  local changes = view._diffopt_changes
  if not changes then
    changes = {}
    view._diffopt_changes = changes
  end
  local parts = get_diffopt_parts()

  if conf.algorithm then
    apply_prefix_diffopt(parts, saved, changes, "algorithm:", "algorithm:" .. conf.algorithm)
  end

  if conf.context ~= nil then
    apply_prefix_diffopt(parts, saved, changes, "context:", "context:" .. conf.context)
  end

  if conf.linematch ~= nil then
    apply_prefix_diffopt(parts, saved, changes, "linematch:", "linematch:" .. conf.linematch)
  end

  for _, flag in ipairs(diffopt_bool_flags) do
    -- Convert config key (underscore-separated) to diffopt flag (hyphenated).
    local key = flag:gsub("-", "_")
    if conf[key] ~= nil then
      local entry = changes[flag]
      if not entry or find_exact(parts, flag) == entry.applied then
        local saved_vals = find_exact(saved, flag) and { flag } or {}
        local applied_val = conf[key] and flag or false
        record_diffopt_change(changes, flag, false, saved_vals, applied_val)
        strip_exact(parts, flag)
        if conf[key] then
          parts[#parts + 1] = flag
        end
      end
    end
  end

  -- Only capture on first apply so edits before a re-apply still bypass the fast path.
  if is_first_apply then
    view._applied_diffopt = table.concat(parts, ",")
  end
  set_diffopt_parts(parts)
end

---Restore `'diffopt'` changes made by this view while preserving any manual
---mid-session user edits to `'diffopt'`.
---@param view View
local function restore_diffopt(view)
  if view._saved_diffopt then
    if view._applied_diffopt and vim.o.diffopt == view._applied_diffopt then
      -- No external `'diffopt'` edits occurred; restore the exact snapshot.
      set_diffopt_parts(view._saved_diffopt)
    elseif view._diffopt_changes then
      -- Undo only the keys this view actually altered, skipping any key the
      -- user explicitly changed away from what `apply_diffopt` wrote.
      local parts = get_diffopt_parts()
      for key, change in pairs(view._diffopt_changes) do
        local unchanged = (not change.applied and #change.saved == 0)
          or (change.applied and #change.saved == 1 and change.saved[1] == change.applied)
        if not unchanged then
          if change.is_prefix then
            local has_applied, has_other = inspect_prefix(parts, key, change.applied)
            if has_applied and change.applied then
              -- Always strip the temporary entry written by Diffview, even when
              -- the user appended a manual alternative with the same prefix.
              strip_exact(parts, change.applied)
              if not has_other then
                for _, v in ipairs(change.saved) do
                  parts[#parts + 1] = v
                end
              end
            end
          else
            local cur = find_exact(parts, key)
            if cur == change.applied then
              strip_exact(parts, key)
              for _, v in ipairs(change.saved) do
                parts[#parts + 1] = v
              end
            end
          end
        end
      end
      set_diffopt_parts(parts)
    end
    view._saved_diffopt = nil
  end
  view._applied_diffopt = nil
  view._diffopt_changes = nil
end

---@enum LayoutMode
local LayoutMode = oop.enum({
  HORIZONTAL = 1,
  VERTICAL = 2,
})

---@class diffview.View.CloseOpts
---@field force? boolean

---@class View : diffview.Object
---@field tabpage integer
---@field emitter EventEmitter
---@field default_layout Layout (class)
---@field ready boolean
---@field closing Signal
---@field _saved_diffopt string[]? Per-view saved diffopt value before overrides.
---@field _applied_diffopt string? Per-view `diffopt` string written on first apply.
---@field _diffopt_changes table<string, diffview.DiffoptChange>? Per-key `diffopt` mutations applied by this view.
---@field _global_callbacks table<any, function> # Callbacks registered on the global emitter, keyed by event.
local View = oop.create_class("View")

---@diagnostic disable unused-local

---@abstract
function View:init_layout()
  oop.abstract_stub()
end

---@abstract
function View:post_open()
  oop.abstract_stub()
end

---@diagnostic enable unused-local

---View constructor
function View:init(opt)
  opt = opt or {}
  self.emitter = opt.emitter or EventEmitter()
  self.default_layout = opt.default_layout or View.get_default_layout()
  self.ready = utils.sate(opt.ready, false)
  self.closing = utils.sate(opt.closing, Signal())
  self._global_callbacks = {}

  local function wrap_event(event)
    local cb = function(_, view, ...)
      local cur_view = require("diffview.lib").get_current_view()

      if (view and view == self) or (not view and cur_view == self) then
        self.emitter:emit(event, view, ...)
      end
    end

    self._global_callbacks[event] = cb
    DiffviewGlobal.emitter:on(event, cb)
  end

  wrap_event("view_closed")

  -- Apply/restore diffopt overrides on tab enter/leave.
  self.emitter:on("tab_enter", function()
    apply_diffopt(self)
  end)
  self.emitter:on("tab_leave", function()
    restore_diffopt(self)
  end)
end

function View:open()
  -- Auto-register so that integrating plugins (e.g., Neogit) don't need to
  -- reach into diffview.lib to call add_view().
  require("diffview.lib").add_view(self)

  vim.cmd("tab split")
  self.tabpage = api.nvim_get_current_tabpage()
  self:init_layout()
  self:post_open()
  apply_diffopt(self)
  DiffviewGlobal.emitter:emit("view_opened", self)
  DiffviewGlobal.emitter:emit("view_enter", self)
  -- No wait guard here: `init_layout` synchronously drops `File.NULL_FILE`
  -- into every diffview window, and `_get_null_buffer` installs buffer-local
  -- `<Nop>` mappings for `do`/`dp`/`[1-3]do`. Typeahead landing on the
  -- placeholder before the real diff buffer is swapped in can no longer fall
  -- through to native `:diffget` (see #262).
end

---@param opts? diffview.View.CloseOpts # Forwarded to subclass overrides; ignored at the base level.
---@return boolean? closed # `false` if a subclass aborted the close.
---@diagnostic disable-next-line: unused-local
function View:close(opts)
  self.closing:send()

  if self.tabpage and api.nvim_tabpage_is_valid(self.tabpage) then
    DiffviewGlobal.emitter:emit("view_leave", self)
    restore_diffopt(self)

    if #api.nvim_list_tabpages() == 1 then
      vim.cmd("tabnew")
    end

    local pagenr = api.nvim_tabpage_get_number(self.tabpage)
    local ok, err = pcall(api.nvim_command, "tabclose " .. pagenr)
    if not ok and type(err) == "string" and err:match("E445") then
      vim.cmd("tabclose! " .. pagenr)
    end
  end

  DiffviewGlobal.emitter:emit("view_closed", self)

  -- Unsubscribe all global listeners to prevent leaked references.
  for event, cb in pairs(self._global_callbacks) do
    DiffviewGlobal.emitter:off(cb, event)
  end

  self._global_callbacks = {}
  self.emitter:clear()
end

function View:is_cur_tabpage()
  return self.tabpage == api.nvim_get_current_tabpage()
end

---@return boolean
local function prefer_horizontal()
  local diffopt = vim.opt.diffopt --[[@as vim.Option]]
  return vim.tbl_contains(diffopt:get() --[[@as string[] ]], "vertical")
end

---@return Diff1
function View.get_default_diff1()
  return Diff1.__get()
end

---@return Diff2
function View.get_default_diff2()
  if prefer_horizontal() then
    return Diff2Hor.__get()
  else
    return Diff2Ver.__get()
  end
end

---@return Diff3
function View.get_default_diff3()
  if prefer_horizontal() then
    return Diff3Hor.__get()
  else
    return Diff3Ver.__get()
  end
end

---@return Diff4
function View.get_default_diff4()
  return Diff4Mixed.__get()
end

---@return LayoutName|-1
function View.get_default_layout_name()
  return config.get_config().view.default.layout
end

---@return Layout # (class) The default layout class.
function View.get_default_layout()
  local name = View.get_default_layout_name()

  if name == -1 then
    return View.get_default_diff2()
  end

  return config.name_to_layout(name --[[@as string ]])
end

---@return Layout
function View.get_default_merge_layout()
  local name = config.get_config().view.merge_tool.layout

  if name == -1 then
    return View.get_default_diff3()
  end

  return config.name_to_layout(name --[[@as string ]])
end

---@return Diff2
function View.get_temp_layout()
  local layout_class = View.get_default_layout()
  return layout_class({
    a = File.NULL_FILE,
    b = File.NULL_FILE,
  })
end

M.LayoutMode = LayoutMode
M.View = View
M._test = {
  apply_diffopt = apply_diffopt,
  restore_diffopt = restore_diffopt,
}

return M
