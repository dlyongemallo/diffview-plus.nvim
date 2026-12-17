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
local Window = lazy.access("diffview.scene.window", "Window") ---@type Window|LazyModule
local config = lazy.require("diffview.config") ---@module "diffview.config"
local oop = lazy.require("diffview.oop") ---@module "diffview.oop"
local utils = lazy.require("diffview.utils") ---@module "diffview.utils"

local api = vim.api
local M = {}

-- Boolean diffopt flags that can be toggled.
local diffopt_bool_flags = {
  "filler",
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

---Write parts back to the global diffopt option when changed.
---@param parts string[]
local function set_diffopt_parts(parts)
  local next_val = table.concat(parts, ",")
  if vim.o.diffopt ~= next_val then
    api.nvim_set_option_value("diffopt", next_val, {})
  end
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
    if (entry.applied and not has_applied) or has_other then
      -- User manually edited this key since the previous apply; preserve it.
      return
    end
  end
  record_diffopt_change(changes, prefix, true, find_all_prefix(saved, prefix), val)
  strip_prefix(parts, prefix)
  parts[#parts + 1] = val
end

---Return whether connector ribbons are enabled for `view`, honouring any
---per-view runtime toggle before falling back to global configuration.
---@param view View
---@return boolean
local function is_ribbons_enabled_for_view(view)
  if view._connector_ribbons_enabled ~= nil then
    return view._connector_ribbons_enabled
  end
  local ribbons_conf = config.get_config().view.connector_ribbons
  return ribbons_conf ~= nil and ribbons_conf.enabled == true
end

---Return true when `view` is using connector ribbons on `layout` (or its active
---layout when omitted).
---@param view View
---@param layout? Layout
---@return boolean
local function view_uses_ribbons(view, layout)
  if not is_ribbons_enabled_for_view(view) then
    return false
  end
  local target = layout or view.cur_layout
  return target ~= nil and target.ribbon_pairs ~= nil and #target.ribbon_pairs > 0
end

---@param view View
---@param layout? Layout
local function apply_diffopt(view, layout)
  if view.tabpage and not view:is_cur_tabpage() then
    return
  end

  local conf = config.get_config().diffopt
  local has_diffopt = conf and not vim.tbl_isempty(conf)
  local use_ribbons = view_uses_ribbons(view, layout)
  if not has_diffopt and not use_ribbons then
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

  if has_diffopt then
    if conf.algorithm then
      apply_prefix_diffopt(parts, saved, changes, "algorithm:", "algorithm:" .. conf.algorithm)
    end

    if conf.context ~= nil then
      apply_prefix_diffopt(parts, saved, changes, "context:", "context:" .. conf.context)
    end

    if conf.linematch ~= nil and not use_ribbons then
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
  end

  -- Ribbons need both sides at their true visual heights so bands can bend.
  -- Strip `linematch:` alongside `filler` because Neovim's `linematch` path
  -- still draws filler rows into the viewport even when `filler` is absent,
  -- while `nvim_win_text_height()`, `screenpos()`, and Neovim's own redraw
  -- calculations report zero fillers (misaligning ribbons and corrupting
  -- partial redraws on cursor moves). `'diffopt'` is global in Neovim, so this
  -- also affects unrelated diff windows while this tabpage is active;
  -- `restore_diffopt` puts both back on tab leave, layout switch, or close.
  if use_ribbons then
    local entry = changes["filler"]
    if not entry or find_exact(parts, "filler") == entry.applied then
      local saved_vals = find_exact(saved, "filler") and { "filler" } or {}
      record_diffopt_change(changes, "filler", false, saved_vals, false)
      strip_exact(parts, "filler")
    end
    local lm_entry = changes["linematch:"]
    local lm_can_strip = true
    if lm_entry then
      local has_applied, has_other = inspect_prefix(parts, "linematch:", lm_entry.applied)
      if (lm_entry.applied and not has_applied) or has_other then
        lm_can_strip = false
      end
    end
    if lm_can_strip then
      record_diffopt_change(
        changes,
        "linematch:",
        true,
        find_all_prefix(saved, "linematch:"),
        false
      )
      strip_prefix(parts, "linematch:")
    end
    view._ribbons_stripped_filler = true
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
            if change.applied then
              if has_applied then
                -- Always strip the temporary entry written by Diffview, even when
                -- the user appended a manual alternative with the same prefix.
                strip_exact(parts, change.applied)
                if not has_other then
                  for _, v in ipairs(change.saved) do
                    parts[#parts + 1] = v
                  end
                end
              end
            elseif not has_other then
              for _, v in ipairs(change.saved) do
                parts[#parts + 1] = v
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
  view._ribbons_stripped_filler = nil
end

---Re-apply view `'diffopt'` overrides for `layout` (defaulting to
---`view.cur_layout`) while preserving the user's original `'diffopt'` snapshot.
---@param view View
---@param layout? Layout
local function sync_diffopt(view, layout)
  if
    not is_ribbons_enabled_for_view(view)
    and not view._ribbons_stripped_filler
    and not view._saved_diffopt
  then
    return
  end
  if view.tabpage and not view:is_cur_tabpage() then
    return
  end
  restore_diffopt(view)
  apply_diffopt(view, layout)
end

-- Global `'scrollopt'` value applied while a diffing view's tabpage is active.
local DIFF_SCROLLOPT = "ver,hor,jump"

---Apply Diffview's process-global `'scrollopt'` override while `view`'s
---tabpage is active, saving the user's original value once per visit and
---preserving any manual mid-session user edits.
---@param view View
local function apply_scrollopt(view)
  if not view.manages_scrollopt then
    return
  end
  if view.tabpage and not view:is_cur_tabpage() then
    return
  end

  if view._saved_scrollopt == nil then
    view._saved_scrollopt = vim.o.scrollopt
  elseif view._applied_scrollopt ~= nil and vim.o.scrollopt ~= view._applied_scrollopt then
    -- Preserve manual mid-session user edits to `'scrollopt'`.
    return
  end

  if vim.o.scrollopt ~= DIFF_SCROLLOPT then
    api.nvim_set_option_value("scrollopt", DIFF_SCROLLOPT, {})
  end
  view._applied_scrollopt = vim.o.scrollopt
end

---Restore `'scrollopt'` saved by `apply_scrollopt`, preserving any manual
---mid-session user edits.
---@param view View
local function restore_scrollopt(view)
  if view._saved_scrollopt ~= nil then
    if view._applied_scrollopt == nil or vim.o.scrollopt == view._applied_scrollopt then
      if vim.o.scrollopt ~= view._saved_scrollopt then
        api.nvim_set_option_value("scrollopt", view._saved_scrollopt, {})
      end
    end
    view._saved_scrollopt = nil
  end
  view._applied_scrollopt = nil
end

---@enum LayoutMode
local LayoutMode = oop.enum({
  HORIZONTAL = 1,
  VERTICAL = 2,
})

---@class diffview.View.CloseOpts
---@field force? boolean
---@field silent? boolean Abort without reporting why.

---@class View : diffview.Object
---@field tabpage integer
---@field emitter EventEmitter
---@field default_layout Layout (class)
---@field layouts? table<any, Layout>
---@field ready boolean
---@field closing Signal
---@field cur_layout? Layout Current layout; defined on `StandardView` subclasses.
---@field _saved_diffopt string[]? Per-view saved diffopt value before overrides.
---@field _applied_diffopt string? Per-view `diffopt` string written on first apply.
---@field _diffopt_changes table<string, diffview.DiffoptChange>? Per-key `diffopt` mutations applied by this view.
---@field _saved_scrollopt string? Per-view saved `scrollopt` value before override.
---@field _applied_scrollopt string? Per-view `scrollopt` value written on apply.
---@field _tracked_local_bufs table<integer, boolean> LOCAL buffers whose winopt baselines are owned by this view.
---@field manages_scrollopt boolean Whether this view manages global `'scrollopt'` while active.
---@field _ribbons_stripped_filler? boolean Marker set while this view has stripped `filler`/`linematch:*` for connector ribbons.
---@field _connector_ribbons_enabled? boolean Per-view runtime toggle override for connector ribbons.
---@field _global_callbacks table<any, function> # Callbacks registered on the global emitter, keyed by event.
local View = oop.create_class("View")

View.manages_scrollopt = false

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
  self._tracked_local_bufs = {}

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

  -- Apply/restore global option overrides and LOCAL buffer winopt baselines
  -- on tab enter/leave.
  self.emitter:on("tab_enter", function()
    apply_diffopt(self)
    apply_scrollopt(self)
  end)
  self.emitter:on("tab_leave", function()
    restore_diffopt(self)
    restore_scrollopt(self)
    Window.on_view_tab_leave(self)
  end)
end

function View:open()
  -- Auto-register so that integrating plugins (e.g., Neogit) don't need to
  -- reach into diffview.lib to call add_view().
  require("diffview.lib").add_view(self)

  vim.cmd("tab split")
  self.tabpage = api.nvim_get_current_tabpage()
  self:init_layout()
  apply_diffopt(self)
  apply_scrollopt(self)
  self:post_open()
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
    Window.mark_view_active_bufs_dirty(self)
    restore_diffopt(self)
    restore_scrollopt(self)

    if #api.nvim_list_tabpages() == 1 then
      vim.cmd("tabnew")
    end

    local pagenr = api.nvim_tabpage_get_number(self.tabpage)
    local ok, err = pcall(api.nvim_command, "tabclose " .. pagenr)
    if not ok and type(err) == "string" and err:match("E445") then
      vim.cmd("tabclose! " .. pagenr)
    end
  else
    restore_diffopt(self)
    restore_scrollopt(self)
  end

  -- Repair and release LOCAL buffer baselines after the tabpage's windows
  -- have closed (so Neovim's `close_buffer` snapshot has already run).
  Window.on_view_close(self)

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

---Apply this view's `'diffopt'` overrides (including stripping `filler` when
---connector ribbons are active). Safe to call repeatedly.
function View:apply_diffopt()
  apply_diffopt(self)
end

---Apply this view's `'scrollopt'` override while its tabpage is active. Safe
---to call repeatedly.
function View:apply_scrollopt()
  apply_scrollopt(self)
end

---Restore this view's saved `'scrollopt'` value.
function View:restore_scrollopt()
  restore_scrollopt(self)
end

---Re-synchronise view-level `'diffopt'` overrides (e.g., before/after swapping
---between horizontal and vertical/inline layouts when connector ribbons are
---enabled).
---@param layout? Layout
function View:sync_diffopt(layout)
  sync_diffopt(self, layout)
end

---Return whether connector ribbons are currently enabled for this view.
---@return boolean
function View:connector_ribbons_enabled()
  return is_ribbons_enabled_for_view(self)
end

---Toggle connector ribbons live on this view, updating divider slots on the
---active layout and synchronising `'diffopt'` (`filler`) immediately.
---@return boolean enabled New per-view connector ribbon state.
function View:toggle_connector_ribbons()
  local next_enabled = not self:connector_ribbons_enabled()
  self._connector_ribbons_enabled = next_enabled

  local cur_layout = self.cur_layout
  if cur_layout then
    cur_layout.ribbons_enabled = next_enabled
  end
  if self.layouts then
    for _, layout in pairs(self.layouts) do
      layout.ribbons_enabled = next_enabled
    end
  end

  if next_enabled then
    -- Strip `filler` before creating and rendering ribbons so the initial
    -- paint uses true heights without emitting a filler warning.
    self:sync_diffopt(cur_layout)
    if cur_layout and cur_layout.set_ribbons_enabled then
      cur_layout:set_ribbons_enabled(true)
    end
  else
    -- Tear down ribbons before restoring `filler` so no autocmd fires into
    -- the closing divider slots.
    if cur_layout and cur_layout.set_ribbons_enabled then
      cur_layout:set_ribbons_enabled(false)
    end
    self:sync_diffopt(cur_layout)
  end

  return next_enabled
end

---@return boolean
local function prefer_horizontal()
  -- `vim.opt.diffopt:get()` changed shape in Neovim 0.13 (array of entries
  -- to a parsed map keyed by flag name), so read `vim.o.diffopt` and split
  -- the raw string to stay version-stable across the CI matrix.
  return vim.tbl_contains(get_diffopt_parts(), "vertical")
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
---Remove `entry_or_list` from `'diffopt'` as a raw-string operation.
---`vim.opt.diffopt:remove(x)` with a single string became a no-op on Neovim
---0.13 (the list form still works), so tests that need to drop an entry
---route through this helper to stay version-stable.
---@param entry_or_list string|string[]
local function remove_diffopt_entries(entry_or_list)
  local targets = {}
  if type(entry_or_list) == "table" then
    for _, v in ipairs(entry_or_list) do
      targets[v] = true
    end
  else
    targets[entry_or_list] = true
  end
  local parts = get_diffopt_parts()
  local kept = {}
  for _, v in ipairs(parts) do
    if not targets[v] then
      kept[#kept + 1] = v
    end
  end
  set_diffopt_parts(kept)
end

M._test = {
  apply_diffopt = apply_diffopt,
  apply_scrollopt = apply_scrollopt,
  get_diffopt_list = get_diffopt_parts,
  remove_diffopt_entries = remove_diffopt_entries,
  restore_diffopt = restore_diffopt,
  restore_scrollopt = restore_scrollopt,
  sync_diffopt = sync_diffopt,
}

return M
