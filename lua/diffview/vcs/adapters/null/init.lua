local async = require("diffview.async")
local lazy = require("diffview.lazy")
local oop = require("diffview.oop")

local NullRev = lazy.access("diffview.vcs.adapters.null.rev", "NullRev") ---@type NullRev|LazyModule
local VCSAdapter = lazy.access("diffview.vcs.adapter", "VCSAdapter") ---@type VCSAdapter|LazyModule
local arg_parser = lazy.require("diffview.arg_parser") ---@module "diffview.arg_parser"
local config = lazy.require("diffview.config") ---@module "diffview.config"
local utils = lazy.require("diffview.utils") ---@module "diffview.utils"

local pl = lazy.access(utils, "path") --[[@as PathLib ]]
local uv = vim.uv

local M = {}

---Canonicalise `path` via `vim.uv.fs_realpath`, walking up to the nearest
---existing ancestor when the leaf does not yet exist on disk (e.g., an added
---or deleted side in a 2-pane `FileDirDiffView`). Normalises separators to `/`
---and strips any non-root trailing separator.
---@param path string
---@return string?
local function canonicalize_path(path)
  if type(path) ~= "string" or path == "" then
    return nil
  end
  local abs = pl:absolute(path)
  local real = uv.fs_realpath(abs)
  if real then
    return pl:remove_trailing(pl:convert(real, "/"))
  end

  local tail = {}
  local cur = pl:remove_trailing(abs)
  while cur and cur ~= "" do
    local base = pl:basename(cur)
    local parent = pl:parent(cur)
    if not parent or parent == cur or base == "" then
      break
    end
    table.insert(tail, 1, base)
    local parent_real = uv.fs_realpath(parent)
    if parent_real then
      local root = pl:remove_trailing(pl:convert(parent_real, "/"))
      local suffix = table.concat(tail, "/")
      if root == "/" then
        return "/" .. suffix
      end
      return root .. "/" .. suffix
    end
    cur = pl:remove_trailing(parent)
  end

  return pl:remove_trailing(pl:convert(abs, "/"))
end

---Return whether canonicalised `path` is inside (or equal to) canonicalised
---`dir`, using a separator boundary so `/tmp-project` does not match `/tmp`.
---@param path string
---@param dir string
---@return boolean
local function is_under_dir(path, dir)
  if vim.fn.has("win32") == 1 then
    path = path:lower()
    dir = dir:lower()
  end
  if path == dir then
    return true
  end
  local prefix = dir:sub(-1) == "/" and dir or (dir .. "/")
  return path:sub(1, #prefix) == prefix
end

---@class NullAdapter : VCSAdapter
---@field Rev NullRev
---@field scratch_guard? DiffviewScratchGuard
local NullAdapter = oop.create_class("NullAdapter", VCSAdapter.__get())

NullAdapter.Rev = NullRev --[[@as NullRev ]]

---@class NullAdapter.create.Opt
---@field toplevel string
---@field scratch_guard? DiffviewScratchGuard

---@param opt NullAdapter.create.Opt
---@return NullAdapter
function NullAdapter.create(opt)
  return NullAdapter(opt)
end

---@param opt NullAdapter.create.Opt
function NullAdapter:init(opt)
  self:super()
  self.scratch_guard = opt.scratch_guard
  self.ctx = {
    toplevel = opt.toplevel,
    dir = opt.toplevel,
    path_args = {},
  }
  self.comp = {
    file_history = arg_parser.FlagValueMap(),
    open = arg_parser.FlagValueMap(),
  }
end

---Return whether `path` lies inside an OS temporary directory (`vim.uv.os_tmpdir()`,
---plus `/tmp` on POSIX). Both the temp roots and `path` are canonicalised via
---`vim.uv.fs_realpath` so symlinks such as macOS `/var/folders` ->
---`/private/var/folders` and `/tmp` -> `/private/tmp` match reliably.
---@param path string
---@return boolean
function NullAdapter.is_scratch_path(path)
  local canon_path = canonicalize_path(path)
  if not canon_path then
    return false
  end

  local raw_roots = {}
  local os_tmp = uv.os_tmpdir()
  if os_tmp and os_tmp ~= "" then
    raw_roots[#raw_roots + 1] = os_tmp
  end
  if vim.fn.has("win32") == 0 then
    raw_roots[#raw_roots + 1] = "/tmp"
  end

  local seen = {}
  for _, raw_root in ipairs(raw_roots) do
    local canon_root = canonicalize_path(raw_root)
    if canon_root and not seen[canon_root] and not pl:is_root(canon_root) then
      seen[canon_root] = true
      if is_under_dir(canon_path, canon_root) then
        return true
      end
    end
  end

  return false
end

---Return whether a LOCAL buffer at `path` should have LSP detached and
---`vim.b.autoformat` disabled.
---@param path string
---@return boolean
function NullAdapter:should_guard_local_buffer(path)
  local mode = self.scratch_guard
  if mode == nil then
    mode = config.get_config().view.scratch_guard
  end
  if mode == true then
    return true
  elseif mode == false then
    return false
  end
  return NullAdapter.is_scratch_path(path)
end

-- Bootstrap is always successful for the null adapter.
function NullAdapter.run_bootstrap()
  NullAdapter.bootstrap = {
    done = true,
    ok = true,
  }
end

---@param path string
---@param rev Rev
---@return boolean
function NullAdapter:is_binary(path, rev)
  return false
end

function NullAdapter:init_completion() end

---@param arg_lead string
---@param opt? RevCompletionSpec
---@return string[]
function NullAdapter:rev_candidates(arg_lead, opt)
  return {}
end

---@return Rev?
function NullAdapter:head_rev()
  return nil
end

---@param path string
---@param rev_arg string?
---@return string?
function NullAdapter:file_blob_hash(path, rev_arg)
  return nil
end

---@param path string
---@param rev_arg string
---@return boolean
function NullAdapter:file_exists_at_rev(path, rev_arg)
  return false
end

---@return string[]
function NullAdapter:get_command()
  if vim.fn.has("win32") == 1 then
    return { "cmd.exe", "/C", "exit", "0" }
  end
  return { "true" }
end

---@param path string
---@param rev Rev
---@return string[]
function NullAdapter:get_show_args(path, rev)
  return {}
end

---@param args table
---@param paths? string[]
---@return string[]
---@diagnostic disable-next-line: unused-local
function NullAdapter:get_log_args(args, paths)
  return {}
end

---@return vcs.MergeContext?
function NullAdapter:get_merge_context()
  return nil
end

---@param range? { [1]: integer, [2]: integer }
---@param paths string[]
---@param argo ArgObject
---@return nil
function NullAdapter:file_history_options(range, paths, argo)
  return nil
end

---@param out_stream any
---@param opt any
NullAdapter.file_history_worker = async.void(function(self, out_stream, opt) end)

---@param left Rev
---@param right Rev
---@return string[]
function NullAdapter:rev_to_args(left, right)
  return {}
end

---@param left Rev
---@param right Rev
---@return string|nil
function NullAdapter:rev_to_pretty_string(left, right)
  return nil
end

---@param argo ArgObject
---@return nil
function NullAdapter:diffview_options(argo)
  return nil
end

---@param opt? VCSAdapter.show_untracked.Opt
---@return boolean
function NullAdapter:show_untracked(opt)
  return false
end

---@param path string
---@param kind string
---@param commit string
function NullAdapter:restore_file(path, kind, commit) end

---@param paths string[]
---@return boolean
function NullAdapter:add_files(paths)
  return false
end

---@param paths string[]?
---@return boolean
function NullAdapter:reset_files(paths)
  return false
end

---@param file vcs.File
---@return boolean
function NullAdapter:stage_index_file(file)
  return false
end

---@param left Rev
---@param right Rev
---@param args string[]
---@param kind vcs.FileKind
---@param opt table
---@param callback fun(err?: string[], files?: FileEntry[], conflicts?: FileEntry[])
NullAdapter.tracked_files = async.wrap(function(self, left, right, args, kind, opt, callback)
  callback(nil, {}, {})
end, 7)

---@param left Rev
---@param right Rev
---@param opt table
---@param callback? fun(err?: string[], files?: FileEntry[])
NullAdapter.untracked_files = async.wrap(function(self, left, right, opt, callback)
  if callback then
    callback(nil, {})
  end
end, 5)

---@param path_args string[]
---@param cpath? string
---@return string[], string[]
function NullAdapter.get_repo_paths(path_args, cpath)
  return {}, {}
end

---@param top_indicators string[]
---@return string?, string
function NullAdapter.find_toplevel(top_indicators)
  return nil, ""
end

---@param left Rev
---@param right Rev
---@return boolean
function NullAdapter:force_entry_refresh_on_noop(left, right)
  return false
end

M.NullAdapter = NullAdapter
return M
