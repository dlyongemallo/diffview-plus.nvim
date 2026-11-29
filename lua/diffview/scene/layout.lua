local async = require("diffview.async")
local lazy = require("diffview.lazy")
local oop = require("diffview.oop")

local FileOpen = require("diffview.scene.file_open").FileOpen

local EventEmitter = lazy.access("diffview.events", "EventEmitter") ---@type EventEmitter|LazyModule
local Window = lazy.access("diffview.scene.window", "Window") ---@type Window|LazyModule
local utils = lazy.require("diffview.utils") ---@module "diffview.utils"

local api = vim.api
local await = async.await

local M = {}

---@class Layout : diffview.Object
---@field windows Window[]
---@field emitter EventEmitter
---@field pivot_producer fun(): integer?
---@field name string
---@field state table
---@field symbols string[] # Set on subclasses: ordered window-slot keys (e.g. {"a","b"}).
---@field _file_open FileOpen?
---@field _prepared_files Layout.PreparedFiles?
---@field _presentation_ok boolean?
local Layout = oop.create_class("Layout")

function Layout:init(opt)
  opt = opt or {}
  self.windows = opt.windows or {}
  self.emitter = opt.emitter or EventEmitter()
  self.state = {}
end

---@diagnostic disable: unused-local, missing-return

---@abstract
---@param self Layout
---@param pivot? integer The window ID of the window around which the layout will be created.
Layout.create = async.void(function(self, pivot)
  oop.abstract_stub()
end)

---@abstract
---@param rev Rev
---@param status string Git status symbol.
---@param sym string
---@return boolean
function Layout.should_null(rev, status, sym)
  oop.abstract_stub()
end

---Set a file on the window for the given symbol and tag it.
---@param sym string
---@param file vcs.File
function Layout:set_file_for(sym, file)
  self[sym]:set_file(file)
  file.symbol = sym
end

---Bind an entry without loading buffers or changing windows.
---@param entry { layout: Layout }
function Layout:bind_entry(entry)
  local layout = entry.layout
  assert(layout:instanceof(self.class))
  for _, sym in ipairs(self.symbols) do
    self:set_file_for(sym, layout[sym].file)
  end
end

---@param self Layout
---@param entry FileEntry
Layout.use_entry = async.void(function(self, entry)
  self:bind_entry(entry)
  if self:is_valid() then
    await(self:open_files())
  end
end)

---@abstract
---@return Window
function Layout:get_main_win()
  oop.abstract_stub()
end

---@diagnostic enable: unused-local, missing-return

function Layout:destroy()
  self:cancel_open()
  local function destroy()
    local first_error
    for _, win in ipairs(self.windows) do
      local ok, err = pcall(win.destroy, win)
      if not ok then
        first_error = first_error or err
        if win:is_valid() then
          pcall(api.nvim_win_close, win.id, true)
        end
        if not win:is_valid() then
          win:set_id(nil)
        end
      end
    end
    if first_error then
      error(first_error, 0)
    end
  end
  if self._file_open then
    self._file_open:defer(self, destroy, 2)
  else
    destroy()
  end
end

---Clear any render state the layout has layered on its buffers (e.g.
---`diff1_inline`'s extmarks). Called before the layout is replaced via
---`FileEntry:convert_layout`, since the buffers are reused by the new
---layout and would otherwise retain stale visuals. Default: no-op.
function Layout:teardown_render() end

---Clone file bindings without borrowing window IDs.
function Layout:clone()
  local clone = self.class({ emitter = self.emitter }) --[[@as Layout ]]

  for i, win in ipairs(self.windows) do
    clone.windows[i]:set_file(win.file)
  end

  return clone
end

function Layout:create_pre()
  self.state.save_equalalways = vim.o.equalalways
  vim.opt.equalalways = true
end

---@param self Layout
Layout.create_post = async.void(function(self)
  self._presentation_ok = self:present_files(self._file_open, self._prepared_files, false)
end)

---Common window-creation helper used by concrete layout subclasses.
---@param self Layout
---@param pivot integer? Window ID to build the layout around.
---@param win_specs { [1]: string, [2]: string }[] Ordered list of { symbol, vim_cmd } pairs describing the windows to create.
---@param win_order string[] Symbols in the desired final self.windows order.
Layout.create_wins = async.void(function(self, pivot, win_specs, win_order)
  local owns_context = self._prepared_files == nil
  local context = self._file_open
  if owns_context then
    local tabpage = api.nvim_get_current_tabpage()
    context = FileOpen(function()
      return api.nvim_get_current_tabpage() == tabpage
    end)
    context:attach(self)
  end
  context = assert(context)
  local ok, err = pcall(function()
    if owns_context then
      self._prepared_files = await(self:prepare_files(context))
      await(async.scheduler())
    end
    if not self._prepared_files or not context:is_valid() then
      return
    end
    context:run(function()
      local created, create_err = utils.no_win_event_call(function()
        self:create_pre()
        pivot = pivot or self:find_pivot()
        assert(api.nvim_win_is_valid(pivot), "Layout creation requires a valid window pivot!")
        for _, win in ipairs(self.windows) do
          if win.id ~= pivot then
            win:close(true)
          end
        end
        for _, spec in ipairs(win_specs) do
          local sym, cmd = spec[1], spec[2]
          api.nvim_win_call(pivot, function()
            vim.cmd(cmd)
            local curwin = api.nvim_get_current_win()
            if self[sym] then
              self[sym]:set_id(curwin)
            else
              self[sym] = Window({ id = curwin })
            end
            if self[sym].file then
              vim.wo[curwin].winbar = vim.go.winbar
              vim.wo[curwin].winhl = vim.go.winhl
            end
          end)
        end
        api.nvim_win_close(pivot, true)
        self.windows = vim.tbl_map(function(s)
          return self[s]
        end, win_order)
      end)
      if not created then
        if pivot and api.nvim_win_is_valid(pivot) then
          utils.no_win_event_call(function()
            api.nvim_win_close(pivot, true)
          end)
        end
        error(create_err, 0)
      end
      local post = self:create_post()
      assert(post:is_done(), "Prepared layout presentation must not yield!")
      await(post)
      return context:is_valid()
    end)
    if owns_context and context:is_valid() and self._presentation_ok then
      self.emitter:emit("files_opened")
    end
  end)
  if self.state.save_equalalways ~= nil then
    vim.opt.equalalways = self.state.save_equalalways
  end
  if owns_context then
    self._prepared_files = nil
    context:finish()
  end
  if not ok then
    error(err, 0)
  end
end)

---Check if any of the windows in the lauout are focused.
---@return boolean
function Layout:is_focused()
  for _, win in ipairs(self.windows) do
    if win:is_focused() then
      return true
    end
  end

  return false
end

---@param ... Window
function Layout:use_windows(...)
  local wins = { ... }

  for i = 1, select("#", ...) do
    local win = wins[i]
    win.parent = self

    if utils.vec_indexof(self.windows, win) == -1 then
      table.insert(self.windows, win)
    end
  end
end

---Find or create a window that can be used as a pivot during layout
---creation.
---@return integer winid
function Layout:find_pivot()
  local last_win = api.nvim_get_current_win()

  for _, win in ipairs(self.windows) do
    if win:is_valid() then
      local ret

      api.nvim_win_call(win.id, function()
        vim.cmd("aboveleft vsp")
        ret = api.nvim_get_current_win()
      end)

      return ret
    end
  end

  if vim.is_callable(self.pivot_producer) then
    local ret = self.pivot_producer()

    if ret then
      return ret
    end
  end

  vim.cmd("1windo belowright vsp")

  local pivot = api.nvim_get_current_win()

  if api.nvim_win_is_valid(last_win) then
    api.nvim_set_current_win(last_win)
  end

  return pivot
end

---@return vcs.File[]
function Layout:files()
  return utils.tbl_fmap(self.windows, function(v)
    return v.file
  end)
end

---Symbols whose attached `vcs.File` is borrowed (owned elsewhere) and
---therefore must not be destroyed by `FileEntry:destroy`. Pinned variants
---set this to `{ "b" }` so the view-owned working-tree File survives entry
---teardown. Default: own everything.
---@type string[]
Layout.shared_symbols = {}

---Return the files this layout owns and is responsible for tearing down
---in `FileEntry:destroy`. Files whose symbol is listed in `shared_symbols`
---are excluded: those are owned by someone outside the entry (e.g. the
---view's pin_local cache).
---
---The default implementation walks the window-attached files for symbols
---in `self.symbols`. Subclasses with files outside the window set (e.g.
---`Diff1Inline.a_file`) MUST override `owned_files` to include them, or
---the entry teardown path will orphan those files.
---@return vcs.File[]
function Layout:owned_files()
  local skip = {}
  for _, sym in ipairs(self.shared_symbols) do
    skip[sym] = true
  end

  local out = {}
  for _, sym in ipairs(self.symbols) do
    local win = self[sym]
    if not skip[sym] and win and win.file then
      out[#out + 1] = win.file
    end
  end
  return out
end

---Look up the file the layout assigns to `sym`. Default behaviour reads
---`self[sym].file`; subclasses with files outside the window set can
---override to expose them (used by `FileEntry:convert_layout`).
---@param sym string
---@return vcs.File?
function Layout:get_file_for(sym)
  local win = self[sym]
  return win and win.file or nil
end

---Check if the buffers for all the files in the layout are loaded.
---@return boolean
function Layout:is_files_loaded()
  for _, f in ipairs(self:files()) do
    if not f:is_valid() then
      return false
    end
  end

  return true
end

---@class Layout.PreparedFiles
---@field buffers table<vcs.File, integer|false>
---@field incomplete boolean
---@field old_lines? string[]

function Layout:cancel_open()
  if self._file_open then
    self._file_open:cancel()
  end
end

---@return Layout.PreparedFiles
function Layout:snapshot_files()
  local prepared = { buffers = {}, incomplete = #self:files() < #self.windows }
  for _, win in ipairs(self.windows) do
    if win.file then
      prepared.buffers[win.file] = win.file:is_valid() and win.file.bufnr or false
    end
  end
  return prepared
end

---Load a snapshot without changing live windows or rendering.
---@param self Layout
---@param context FileOpen
---@param callback fun(prepared: Layout.PreparedFiles?)
Layout.prepare_files = async.wrap(function(self, context, callback)
  if not context:attach(self) then
    callback(nil)
    return
  end
  for _, sym in ipairs(self.symbols or {}) do
    if self[sym].file then
      self[sym].file.symbol = sym
    end
  end
  while context:is_valid() do
    local prepared = { buffers = {}, incomplete = #self:files() < #self.windows }
    if prepared.incomplete then
      callback(prepared)
      return
    end
    for _, win in ipairs(self.windows) do
      if not context:is_valid() then
        callback(nil)
        return
      end
      local file = win.file
      local loaded = file:is_valid()
      if not loaded then
        loaded = await(win:load_file())
      end
      if not context:is_valid() or win.file ~= file or (not loaded and not file.active) then
        callback(nil)
        return
      end
      prepared.buffers[file] = loaded and file.bufnr or false
    end
    if self:prepared_files_valid(prepared) then
      callback(prepared)
      return
    end
    await(async.schedule_now())
  end
  callback(nil)
end)

---@param prepared Layout.PreparedFiles
---@return boolean
function Layout:prepared_files_valid(prepared)
  if prepared.incomplete then
    return #self:files() < #self.windows
  end
  for _, win in ipairs(self.windows) do
    local file = win.file
    local bufnr = file and prepared.buffers[file]
    if bufnr == nil or (bufnr == false and file:is_valid()) then
      return false
    end
    if bufnr and (file.bufnr ~= bufnr or not file:is_valid()) then
      return false
    end
  end
  return true
end

function Layout:after_publish() end

---@param _prepared Layout.PreparedFiles
function Layout:prepare_render(_prepared) end

function Layout:finish_render() end

---Present a prepared snapshot inside a `FileOpen:run` phase.
---@param context FileOpen
---@param prepared Layout.PreparedFiles
---@param notify? boolean # Emit `files_opened` after presentation.
---@return boolean
function Layout:present_files(context, prepared, notify)
  if not context:attach(self) or not self:is_valid() then
    return false
  end
  if not self:prepared_files_valid(prepared) then
    context.retry_prepare = true
    return false
  end
  vim.cmd("diffoff!")
  if not context:is_valid() then
    return false
  end
  if prepared.incomplete then
    for _, win in ipairs(self.windows) do
      if not context:attach(win) or not win:open_fallback(context) then
        return false
      end
    end
    if notify ~= false and not context.silent then
      self.emitter:emit("files_opened")
    end
    return context:is_valid()
  end
  self:prepare_render(prepared)
  for _, win in ipairs(self.windows) do
    if not context:is_valid() then
      return false
    end
    if not win:install_file(context, prepared.buffers[win.file] or nil) then
      return false
    end
  end
  if not context:is_valid() then
    return false
  end
  self:sync_scroll()
  if not context:is_valid() then
    return false
  end
  self:finish_render()
  if notify ~= false and not context.silent then
    self.emitter:emit("files_opened")
  end
  return context:is_valid()
end

---@param self Layout
---@param callback fun(opened: boolean)
Layout.open_files = async.wrap(function(self, callback)
  local tabpage = api.nvim_get_current_tabpage()
  local context = FileOpen(function()
    return api.nvim_get_current_tabpage() == tabpage
  end)
  context:attach(self)
  local ok, opened = pcall(function()
    local prepared = await(self:prepare_files(context))
    await(async.scheduler())
    if not prepared or not context:is_valid() then
      return false
    end
    return context:run(function()
      return self:present_files(context, prepared)
    end)
  end)
  context:finish()
  if not ok then
    error(opened, 0)
  end
  callback(opened == true)
end)

function Layout:open_null()
  self:cancel_open()
  local function open()
    for _, win in ipairs(self.windows) do
      win:open_null()
    end
  end
  if self._file_open then
    self._file_open:defer(self, open, 1)
  else
    open()
  end
end

---Recover a broken layout.
---@param pivot? integer
function Layout:recover(pivot)
  pivot = pivot or self:find_pivot()
  ---@cast pivot -?

  for _, win in ipairs(self.windows) do
    if win.id ~= pivot then
      pcall(api.nvim_win_close, win.id, true)
    end
  end

  self.windows = {}
  self:create(pivot)
end

---@alias Layout.State { [Window]: boolean, valid: boolean }

---Check the validity of all composing layout windows.
---@return Layout.State
function Layout:validate()
  if not next(self.windows) then
    return { valid = false }
  end

  local state = { valid = true }

  for _, win in ipairs(self.windows) do
    state[win] = win:is_valid()
    if not state[win] then
      state.valid = false
    end
  end

  return state
end

---Check the validity if the layout.
---@return boolean
function Layout:is_valid()
  return self:validate().valid
end

---@return boolean
function Layout:is_nulled()
  if not self:is_valid() then
    return false
  end

  for _, win in ipairs(self.windows) do
    if not win:is_nulled() then
      return false
    end
  end

  return true
end

---Recover windows closed outside the view.
function Layout:ensure()
  local state = self:validate()

  if not state.valid then
    self:recover()
  end
end

---Save window local options.
function Layout:save_winopts()
  for _, win in ipairs(self.windows) do
    win:_save_winopts()
  end
end

---Restore saved window local options.
function Layout:restore_winopts()
  for _, win in ipairs(self.windows) do
    win:_restore_winopts()
  end
end

function Layout:detach_files()
  for _, win in ipairs(self.windows) do
    win:detach_file()
  end
end

---Variant of `detach_files` invoked by views during entry-to-entry swaps,
---where pinned variants want to keep specific windows bound across the
---swap. For symbols listed in `shared_symbols`, only detach when the next
---entry's same-symbol file is a different instance (multi-file pinning
---crossing rows), and never detach without a `next_entry` to compare
---against -- mirrors the pre-fix behaviour for legacy callers that
---haven't migrated to the new signature. All other symbols are detached
---unconditionally, matching the default tab-leave/view-close teardown.
---@param next_entry? FileEntry
function Layout:detach_files_for_swap(next_entry)
  local shared = {}
  for _, sym in ipairs(self.shared_symbols) do
    shared[sym] = true
  end

  for _, sym in ipairs(self.symbols) do
    local win = self[sym]
    if win then
      if shared[sym] then
        if next_entry then
          local next_layout = next_entry.layout
          local next_win = next_layout and next_layout[sym]
          local next_file = next_win and next_win.file
          if win.file ~= next_file then
            win:detach_file()
          end
        end
      else
        win:detach_file()
      end
    end
  end
end

---Sync the scrollbind.
function Layout:sync_scroll()
  local curwin = api.nvim_get_current_win()
  local target, max = nil, 0

  for _, win in ipairs(self.windows) do
    local lcount = api.nvim_buf_line_count(api.nvim_win_get_buf(win.id))
    if lcount > max then
      target, max = win, lcount
    end
  end

  local main_win = self:get_main_win()
  local cursor = api.nvim_win_get_cursor(main_win.id)

  for _, win in ipairs(self.windows) do
    api.nvim_win_call(win.id, function()
      if win == target then
        -- Scroll to trigger the scrollbind and sync the windows. This works more
        -- consistently than calling `:syncbind`.
        vim.cmd("norm! " .. api.nvim_replace_termcodes("<c-e><c-y>", true, true, true))
      end

      if win.id ~= curwin then
        api.nvim_exec_autocmds("WinLeave", { modeline = false })
      end
    end)
  end

  -- Cursor will sometimes move +- the value of 'scrolloff'
  if target ~= nil then
    api.nvim_win_set_cursor(target.id, cursor)
  end
end

M.Layout = Layout
return M
