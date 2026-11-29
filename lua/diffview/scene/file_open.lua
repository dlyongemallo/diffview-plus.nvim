local oop = require("diffview.oop")

---@class FileOpen : diffview.Object
---@field canceled boolean
---@field guard? fun(): boolean
---@field finished boolean
---@field owners table<table, boolean>
---@field priorities table<any, integer>
---@field null_requested? boolean
---@field close_requested? boolean
---@field committed? boolean
---@field retry_prepare? boolean
---@field silent? boolean # Suppress completion hooks while restoring a cancelled presentation.
---@field depth integer
---@field deferred table<any, function>
---@field deferred_order any[]
local FileOpen = oop.create_class("FileOpen")

---@type table<FileOpen, boolean>
FileOpen.running = {}

---@param guard? fun(): boolean
function FileOpen:init(guard)
  self.canceled = false
  self.guard = guard or function()
    return true
  end
  self.finished = false
  self.owners = {}
  self.priorities = {}
  self.depth = 0
  self.deferred = {}
  self.deferred_order = {}
end

---@return boolean
function FileOpen:is_valid()
  if self.finished then
    return false
  end
  if not self.canceled and self.guard and not self.guard() then
    self:cancel()
  end
  return not self.canceled
end

function FileOpen:cancel()
  self.canceled = true
end

---Replace an owner's operation only while this request is still valid.
---@param owner table
---@return boolean
function FileOpen:attach(owner)
  if not self:is_valid() then
    return false
  end
  if owner._file_open and owner._file_open ~= self then
    owner._file_open:cancel()
  end
  owner._file_open = self
  self.owners[owner] = true
  return true
end

---Release every participant, including entry layouts that outlive the view.
function FileOpen:finish()
  for owner in pairs(self.owners) do
    if owner._file_open == self then
      owner._file_open = nil
    end
  end
  self.owners = {}
  self.guard = nil
  self.finished = true
end

---Coalesce teardown requested by callbacks until the editor API call returns.
---@param key any
---@param callback function
---@param priority? integer # Terminal teardown takes precedence over nulling.
function FileOpen:defer(key, callback, priority)
  if self.depth == 0 then
    callback()
    return
  end
  priority = priority or 0
  if (self.priorities[key] or -1) > priority then
    return
  end
  self.priorities[key] = priority
  if not self.deferred[key] then
    self.deferred_order[#self.deferred_order + 1] = key
  end
  self.deferred[key] = callback
end

---Run a presentation phase, including deferred teardown on failure.
---@param callback fun(): boolean?
---@return boolean?
function FileOpen:run(callback)
  self.depth = self.depth + 1
  FileOpen.running[self] = true
  local ok, result = pcall(callback)
  self.depth = self.depth - 1
  if self.depth == 0 then
    FileOpen.running[self] = nil
    local callbacks, order = self.deferred, self.deferred_order
    self.deferred, self.deferred_order, self.priorities = {}, {}, {}
    for _, key in ipairs(order) do
      local cleanup_ok, err = pcall(callbacks[key])
      if not cleanup_ok and ok then
        ok, result = false, err
      end
    end
  end
  if not ok then
    error(result, 0)
  end
  if result == true then
    return self:is_valid()
  end
  return result
end

---Wait until all nested presentation phases have unwound.
---@param contexts FileOpen[]
---@param key any
---@param callback function
---@param priority? integer
local function defer_all(contexts, key, callback, priority)
  local function complete()
    for _, context in ipairs(contexts) do
      if context.depth > 0 then
        context:defer(key, complete, priority)
        return
      end
    end
    callback()
  end
  complete()
end

return { FileOpen = FileOpen, defer_all = defer_all }
