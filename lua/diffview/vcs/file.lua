local async = require("diffview.async")
local lazy = require("diffview.lazy")
local oop = require("diffview.oop")

local GitRev = lazy.access("diffview.vcs.adapters.git.rev", "GitRev") ---@type GitRev|LazyModule
local RevType = lazy.access("diffview.vcs.rev", "RevType") ---@type RevType|LazyModule
local Signal = lazy.access("diffview.control", "Signal") ---@type Signal|LazyModule
local config = lazy.require("diffview.config") ---@module "diffview.config"
local lib = lazy.require("diffview.lib") ---@module "diffview.lib"
local utils = lazy.require("diffview.utils") ---@module "diffview.utils"

local await = async.await
local fmt = string.format
local pl = lazy.access(utils, "path") --[[@as PathLib ]]

local api = vim.api
local HAS_NVIM_0_12 = vim.fn.has("nvim-0.12") == 1
local M = {}

---@alias git.FileDataProducer fun(kind: vcs.FileKind, path: string, pos: "left"|"right"): string[]

---@class vcs.File : diffview.Object
---@field adapter GitAdapter
---@field path string
---@field absolute_path string
---@field parent_path string
---@field basename string
---@field extension string
---@field kind vcs.FileKind
---@field nulled boolean
---@field rev Rev
---@field blob_hash string?
---@field commit Commit?
---@field symbol string?
---@field get_data git.FileDataProducer?
---@field lfs_smudge boolean # When true, `produce_data` smudges LFS pointers so the buffer shows the real content. Default false.
---@field _lfs_tracked_cached? boolean # Memoised result of the first `_lfs_tracked` call; nil means not yet probed. Read by `FileEntry:convert_layout` to pre-seed the cache on sibling instances.
---@field _lfs_force_route? boolean # Set when `toggle_lfs_smudge`'s `side_is_pointer` fallback accepted a file not tracked by the current `.gitattributes` (historical attribute mismatch, rename to an untracked extension). Forces `create_buffer` to take the LFS routing path despite `_lfs_tracked()` returning false, so both sides diff consistently.
---@field package _lfs_smudge_from_pointer? boolean # Set by `create_buffer` when the LOCAL working tree holds a raw pointer and the user asked to smudge; `create_buffer` reads it to pick the `[lfs-local-smudged]` buffer context.
---@field bufnr? integer
---@field binary boolean
---@field shown_empty? boolean # The null buffer stands in for a working-tree file that was empty, which `is_binary` reports as binary.
---@field _stage_verified boolean # True when an upfront VCS conflict probe already verified whether this stage exists.
---@field active boolean
---@field loaded boolean # True once the buffer's content is fully populated. Required by `is_valid()` to distinguish a fully-loaded buffer from a mid-load placeholder.
---@field ready boolean
---@field winbar string?
---@field winopts WindowOptions
---@field _orig_ts_context_disable? boolean # Saved `ts_context_disable` before diffview overrode it.
---@field _orig_context_enabled? boolean # Saved `context_enabled` before diffview overrode it.
---@field _context_state_saved? boolean # Whether the two saved values above are populated.
---@field _guarded_local_bufnr? integer # LOCAL buffer currently holding a scratch guard on behalf of this File.
---@field package _loading? Signal # Owned by the in-flight `create_buffer` call; concurrent callers await it before reading `bufnr`.
---@field package _loading_error? string # Error from the most recent failed `create_buffer`, exposed to concurrent waiters once the signal fires.
local File = oop.create_class("vcs.File")

---@type table<integer, vcs.File.AttachState>
File.attached = {}

---@type table<string, table<string, integer>>
File.index_bufmap = {}

---@class vcs.File.LocalGuardState
---@field owners table<vcs.File, boolean>
---@field autocmd_id? integer
---@field orig_autoformat any
---@field had_autoformat boolean

---Tracks active LSP and `autoformat` guards on guarded LOCAL buffers, keyed by
---`bufnr`. Guards remain active across entry switches within a view and are
---released (deleting the `LspAttach` autocmd and restoring `vim.b.autoformat`)
---when the last owning `File` is destroyed.
---@type table<integer, vcs.File.LocalGuardState>
File._local_guards = {}

---Tracks LOCAL buffers that were newly created by diffview (not pre-existing).
---@type table<integer, boolean>
File.created_bufs = {}

---Sentinel error value for cancelled buffer creation.
File.CANCELLED = "diffview:cancelled"

---Scan a bounded prefix of `lines` for a NUL byte, the classic marker git
---itself uses to classify a blob as binary. Scanning a few KiB is enough:
---true binary payloads carry NUL bytes densely, and the cap keeps the
---check cheap on large smudged LFS objects.
---@static
---@param lines string[]?
---@return boolean
function File._lines_look_binary(lines)
  if type(lines) ~= "table" then
    return false
  end
  local budget = 8192
  for _, line in ipairs(lines) do
    if type(line) == "string" then
      if line:find("\0", 1, true) then
        return true
      end
      budget = budget - #line
      if budget <= 0 then
        return false
      end
    end
  end
  return false
end

---@static
File.bufopts = {
  buftype = "nowrite",
  modifiable = false,
  swapfile = false,
  bufhidden = "hide",
  undolevels = -1,
}

---File constructor
---@param opt table
function File:init(opt)
  self.adapter = opt.adapter
  self.path = opt.path
  self.absolute_path = pl:absolute(opt.path, opt.adapter.ctx.toplevel)
  self.parent_path = pl:parent(opt.path) or ""
  self.basename = pl:basename(opt.path)
  self.extension = pl:extension(opt.path) or ""
  self.kind = opt.kind
  self.binary = utils.sate(opt.binary)
  self.nulled = not not opt.nulled
  self._stage_verified = not not opt.stage_verified
  self.rev = opt.rev
  self.commit = opt.commit
  self.symbol = opt.symbol
  self.get_data = opt.get_data
  self.lfs_smudge = not not opt.lfs_smudge
  -- Pre-seed from a sibling (e.g. `convert_layout`) so the first
  -- `_lfs_tracked` call skips the `git check-attr` shell-out.
  if opt.lfs_tracked ~= nil then
    self._lfs_tracked_cached = opt.lfs_tracked
  end
  if opt.lfs_force_route then
    self._lfs_force_route = true
  end
  self.active = true
  self.loaded = false
  self.ready = false

  self.winopts = opt.winopts
    or {
      diff = true,
      scrollbind = true,
      cursorbind = true,
      foldmethod = "diff",
      foldcolumn = "1",
      -- Resolved from `view.foldlevel` at window open (see `Window:open_file`).
      foldlevel = 0,
      foldenable = true,
      -- Use prepend method so diffview's highlights take precedence but don't
      -- clobber user's additional winhl customizations (#515).
      winhl = {
        "DiffAdd:DiffviewDiffAdd",
        "DiffDelete:DiffviewDiffDelete",
        "DiffChange:DiffviewDiffChange",
        "DiffText:DiffviewDiffText",
        opt = { method = "prepend" },
      },
    }

  -- Set winbar info
  if self.rev then
    local winbar, label

    if self.rev.type == RevType.LOCAL then
      winbar = " WORKING TREE - ${path}"
    elseif self.rev.type == RevType.COMMIT then
      winbar = " ${object_path}"
    elseif self.rev.type == RevType.STAGE then
      if self.kind == "conflicting" then
        label = ({
          [1] = "(Common ancestor) ",
          [2] = "(Current changes) ",
          [3] = "(Incoming changes) ",
        })[self.rev.stage] or ""
      end

      winbar = " INDEX ${label}- ${object_path}"
    end

    if winbar then
      self.winbar = utils.str_template(winbar, {
        path = self.path,
        object_path = self.rev:object_name(10) .. ":" .. self.path,
        label = label or "",
      })
    end
  end
end

local LSP_GUARD_AUGROUP_NAME = "diffview_lsp_guard"
local LOCAL_GUARD_WIPE_AUGROUP_NAME = "diffview_lsp_guard_wipe"

-- Deferred: registering the wipe autocmds at module load would call
-- `nvim_create_augroup` on first `require`, which raises `E5560` when the
-- require happens in a fast event context (e.g., from a job's exit callback).
local local_guard_wipe_registered = false
local function ensure_local_guard_wipe_registered()
  if local_guard_wipe_registered then
    return
  end
  local_guard_wipe_registered = true
  local wipe_group = api.nvim_create_augroup(LOCAL_GUARD_WIPE_AUGROUP_NAME, { clear = true })
  api.nvim_create_autocmd("BufDelete", {
    group = wipe_group,
    callback = function(ev)
      -- `:bdelete` unloads the buffer and clears `b:` variables (including
      -- `autoformat`) while keeping the buffer handle valid. Invalidate owning
      -- `File`s so returning to the entry goes through `_create_local_buffer`
      -- and re-applies `vim.b.autoformat = false` before `bufload`.
      local state = File._local_guards[ev.buf]
      if state then
        for owner in pairs(state.owners) do
          owner.loaded = false
        end
      end
    end,
  })
  api.nvim_create_autocmd("BufWipeout", {
    group = wipe_group,
    callback = function(ev)
      local state = File._local_guards[ev.buf]
      if state then
        for owner in pairs(state.owners) do
          owner.loaded = false
          if owner._guarded_local_bufnr == ev.buf then
            owner._guarded_local_bufnr = nil
          end
        end
        File._local_guards[ev.buf] = nil
      end
    end,
  })
end

---Detach any LSP clients currently attached to `bufnr`. Wrapped in a closure
---so `pcall` also covers Neovim's lazy-load of `vim.lsp`.
---@param bufnr integer
local function detach_existing_lsp_clients(bufnr)
  pcall(function()
    local get_clients = vim.lsp.get_clients
    if type(get_clients) == "function" then
      for _, client in ipairs(get_clients({ bufnr = bufnr })) do
        vim.lsp.buf_detach_client(bufnr, client.id)
      end
    end
  end)
end

---Release `file`'s ownership of any LOCAL scratch guard. When the last owner
---releases a buffer, deletes the `LspAttach` autocmd and restores the buffer's
---original `vim.b.autoformat` value.
---@param file vcs.File
local function release_local_guard(file)
  local bufnr = file._guarded_local_bufnr
  if not bufnr then
    return
  end
  file._guarded_local_bufnr = nil

  local state = File._local_guards[bufnr]
  if not state then
    return
  end
  state.owners[file] = nil
  if next(state.owners) ~= nil then
    return
  end

  File._local_guards[bufnr] = nil
  if state.autocmd_id then
    pcall(api.nvim_del_autocmd, state.autocmd_id)
  end
  if api.nvim_buf_is_valid(bufnr) then
    if state.had_autoformat then
      vim.b[bufnr].autoformat = state.orig_autoformat
    else
      vim.b[bufnr].autoformat = nil
    end
  end
end

---Acquire a ref-counted LSP-detach and `autoformat = false` guard on LOCAL
---`bufnr` on behalf of `file`. Preserves the original `vim.b[bufnr].autoformat`
---value so `release_local_guard` restores it when the last owning view closes.
---@param file vcs.File
---@param bufnr integer
---@param detach_existing? boolean Also detach any LSP clients already attached to `bufnr`.
local function acquire_local_guard(file, bufnr, detach_existing)
  if file._guarded_local_bufnr and file._guarded_local_bufnr ~= bufnr then
    release_local_guard(file)
  end

  ensure_local_guard_wipe_registered()

  local state = File._local_guards[bufnr]
  if not state then
    local orig = vim.b[bufnr].autoformat
    state = {
      owners = {},
      orig_autoformat = orig,
      had_autoformat = orig ~= nil,
    }
    File._local_guards[bufnr] = state
  end
  state.owners[file] = true
  file._guarded_local_bufnr = bufnr

  local group = api.nvim_create_augroup(LSP_GUARD_AUGROUP_NAME, { clear = false })
  local existing = api.nvim_get_autocmds({ group = group, event = "LspAttach", buffer = bufnr })
  if #existing == 0 then
    state.autocmd_id = api.nvim_create_autocmd("LspAttach", {
      group = group,
      buffer = bufnr,
      callback = function(ev)
        local client_id = ev.data and ev.data.client_id
        if not client_id then
          return
        end
        vim.schedule(function()
          -- Re-check that the buffer is still valid and still guarded: the
          -- owning view may have closed before this scheduled callback ran.
          if File._local_guards[ev.buf] and api.nvim_buf_is_valid(ev.buf) then
            -- Wrap the indexed call so pcall also covers the lazy-load of
            -- `vim.lsp` itself: without the wrapper, resolving the function
            -- (`vim.lsp.buf_detach_client`) happens before pcall begins,
            -- and any error from Neovim's lazy module loader escapes it.
            pcall(function()
              vim.lsp.buf_detach_client(ev.buf, client_id)
            end)
          end
        end)
      end,
    })
  end

  if detach_existing then
    detach_existing_lsp_clients(bufnr)
  end

  -- Disable auto-formatting. The `autoformat` variable is a common convention
  -- (LazyVim, conform.nvim, etc.).
  vim.b[bufnr].autoformat = false
end

---Prevent LSP clients from attaching to a `diffview://` virtual buffer and
---disable auto-formatting for its lifetime.
---@param bufnr integer
local function install_virtual_buf_guard(bufnr)
  local group = api.nvim_create_augroup(LSP_GUARD_AUGROUP_NAME, { clear = false })
  local existing = api.nvim_get_autocmds({ group = group, event = "LspAttach", buffer = bufnr })
  if #existing == 0 then
    api.nvim_create_autocmd("LspAttach", {
      group = group,
      buffer = bufnr,
      callback = function(ev)
        local client_id = ev.data and ev.data.client_id
        if not client_id then
          return
        end
        vim.schedule(function()
          if api.nvim_buf_is_valid(ev.buf) then
            -- Wrap the indexed call so pcall also covers the lazy-load of
            -- `vim.lsp` itself: without the wrapper, resolving the function
            -- (`vim.lsp.buf_detach_client`) happens before pcall begins,
            -- and any error from Neovim's lazy module loader escapes it.
            pcall(function()
              vim.lsp.buf_detach_client(ev.buf, client_id)
            end)
          end
        end)
      end,
    })
  end

  vim.b[bufnr].autoformat = false
end

---@param force? boolean Also delete buffers for LOCAL files.
function File:destroy(force)
  self.active = false
  self:detach_buffer()
  release_local_guard(self)

  if force or self.rev.type ~= RevType.LOCAL and not lib.is_buf_in_use(self.bufnr, { self }) then
    File.safe_delete_buf(self.bufnr)
  end
end

function File:post_buf_created()
  local view = require("diffview.lib").get_current_view()

  if view then
    view.emitter:on("diff_buf_win_enter", function(_, bufnr, winid, ctx)
      if bufnr == self.bufnr then
        api.nvim_win_call(winid, function()
          DiffviewGlobal.emitter:emit("diff_buf_read", self.bufnr, ctx)
        end)

        return true
      end
    end)
  end
end

function File:_create_local_buffer()
  self.bufnr = utils.find_file_buffer(self.absolute_path)
  local should_guard = self.adapter
    and self.adapter.should_guard_local_buffer
    and self.adapter:should_guard_local_buffer(self.absolute_path)

  if not self.bufnr then
    local pre_bufnr
    local pre_fresh = false
    if should_guard then
      -- Allocate the buffer handle before `:edit` so the `LspAttach` detach
      -- autocmd and `vim.b.autoformat = false` are already in place when
      -- `BufReadPost` and `FileType` fire.
      local pre_bufs = {}
      for _, b in ipairs(api.nvim_list_bufs()) do
        pre_bufs[b] = true
      end
      pre_bufnr = vim.fn.bufadd(self.absolute_path)
      pre_fresh = not pre_bufs[pre_bufnr]
      acquire_local_guard(self, pre_bufnr, not pre_fresh and api.nvim_buf_is_loaded(pre_bufnr))
    end

    local winid = utils.temp_win()
    assert(winid ~= 0, "Failed to create temporary window!")

    local ok, err = pcall(api.nvim_win_call, winid, function()
      vim.cmd("edit " .. vim.fn.fnameescape(self.absolute_path))
      self.bufnr = api.nvim_get_current_buf()
      vim.bo[self.bufnr].bufhidden = "hide"
    end)

    api.nvim_win_close(winid, true)

    if not ok then
      release_local_guard(self)
      if
        pre_fresh
        and pre_bufnr
        and api.nvim_buf_is_valid(pre_bufnr)
        and not api.nvim_buf_is_loaded(pre_bufnr)
      then
        pcall(api.nvim_buf_delete, pre_bufnr, { force = true })
      end
      error(err)
    end

    if should_guard then
      if pre_bufnr and self.bufnr ~= pre_bufnr then
        release_local_guard(self)
        if
          pre_fresh
          and api.nvim_buf_is_valid(pre_bufnr)
          and not api.nvim_buf_is_loaded(pre_bufnr)
        then
          pcall(api.nvim_buf_delete, pre_bufnr, { force = true })
        end
        acquire_local_guard(self, self.bufnr, true)
      else
        -- Re-assert `autoformat = false` in case a `FileType` or `BufReadPost`
        -- handler overrode it during `:edit`.
        vim.b[self.bufnr].autoformat = false
      end
    end

    -- Track this buffer as created by diffview so it can be cleaned up on close.
    File.created_bufs[self.bufnr] = true
  else
    -- Plugins that scan the project (LSP, file managers, grapple/harpoon-style
    -- pickers, fzf-lua warm caches, ...) sometimes register a buffer by name
    -- without ever loading its contents. `find_file_buffer` matches on name,
    -- so we'd happily reuse the empty placeholder -- `inline_diff.render`
    -- would then diff an empty new-side against the old-side content, the
    -- hunk cache wouldn't get populated, and `jump_to_first_change` would
    -- land on line 1 (or, in `diff1_inline`, error past the empty buffer's
    -- end). Force a load if the buffer is unloaded so its contents come from
    -- disk before we hand the bufnr to the diff renderer.
    if not api.nvim_buf_is_loaded(self.bufnr) then
      if should_guard then
        acquire_local_guard(self, self.bufnr, false)
      end
      local ok, err = pcall(vim.fn.bufload, self.bufnr)
      if not ok then
        release_local_guard(self)
        error(err)
      end
      if should_guard then
        acquire_local_guard(self, self.bufnr, true)
      end
    elseif should_guard then
      acquire_local_guard(self, self.bufnr, true)
    end
    -- NOTE: LSP servers might load buffers in the background and unlist
    -- them. Explicitly set the buffer as listed when loading it here.
    vim.bo[self.bufnr].buflisted = true
    self.adapter:on_local_buffer_reused(self.bufnr)
  end

  self:post_buf_created()
end

---Read a working-tree file, preferring a loaded buffer so unsaved edits match
---what `_create_local_buffer` would show.
---@param abs_path string
---@return string[]? err
---@return string[]? lines
local function read_local_lines(abs_path)
  local bufnr = utils.find_file_buffer(abs_path)
  if bufnr and api.nvim_buf_is_loaded(bufnr) then
    return nil, api.nvim_buf_get_lines(bufnr, 0, -1, false)
  end
  -- Read through a scratch buffer, not `readfile`, so NUL bytes, line endings
  -- and encodings are decoded exactly as `:edit` would. `:read` appends below
  -- the scratch buffer's initial empty line, which is skipped. The buffer is
  -- named first so `'cpoptions'` flag `f` can't give it `abs_path`'s name, and
  -- made modifiable in case the global default isn't (`nvim -M`).
  local scratch = api.nvim_create_buf(false, true)
  local ok, err = pcall(api.nvim_buf_call, scratch, function()
    vim.cmd("noautocmd setlocal modifiable undolevels=-1")
    vim.cmd("noautocmd silent keepalt file diffview://read-scratch/" .. vim.uv.hrtime())
    vim.cmd("noautocmd silent keepalt read ++edit " .. vim.fn.fnameescape(abs_path))
  end)
  local lines = ok and api.nvim_buf_get_lines(scratch, 1, -1, false) or nil
  api.nvim_buf_delete(scratch, { force = true })
  if not ok then
    return { tostring(err) }
  end
  return nil, lines
end

---@private
---@param self vcs.File
---@param callback (fun(err?: string[], data?: string[]))
File.produce_data = async.wrap(function(self, callback)
  if self.get_data and vim.is_callable(self.get_data) then
    local pos = self.symbol == "a" and "left" or "right"
    local data = self.get_data(self.kind, self.path, pos)
    callback(nil, data)
    return
  end

  -- `create_buffer` routes LOCAL here for three LFS-tracked cases:
  -- pointer-view (`lfs_smudge=false`), smudge-from-raw-pointer-on-disk,
  -- and oversized-smudged-on-disk fallback (shown as pointer). The last
  -- two require inspecting the working-tree bytes; the first can reuse the
  -- same probe to shortcut `git lfs pointer` when disk already holds the
  -- pointer. Callers that read data without a buffer (e.g., the inline
  -- layout's old side) also reach here for the cases `create_buffer`
  -- opens as a plain file, so those return the working-tree contents.
  if self.rev.type == RevType.LOCAL then
    local git_lfs = require("diffview.vcs.adapters.git.lfs")
    ---@diagnostic disable-next-line: invisible -- LuaLS doesn't treat `async.wrap` bodies as `vcs.File` methods.
    local is_lfs = await(self:_lfs_tracked()) or self._lfs_force_route
    await(async.scheduler())
    if not is_lfs then
      callback(read_local_lines(self.absolute_path))
      return
    end
    -- Stat first so a huge, newline-free file can't be pulled into a
    -- single Lua line by `readfile` before any guard runs. The 11-line
    -- sample below bounds *line count* only; it is byte-safe only when
    -- the file is already known to fit under `MAX_SMUDGE_BYTES`.
    local stat = pl:stat(self.absolute_path)
    local probe_too_big = stat
      and git_lfs.MAX_SMUDGE_BYTES > 0
      and stat.size > git_lfs.MAX_SMUDGE_BYTES
    local sample_ok, sample
    if not probe_too_big then
      -- Reading up to 11 lines turns the line limit into a canary: a
      -- pointer tops out at 10 lines by the spec (`is_pointer` enforces
      -- that), so an 11-line sample proves the file is longer than any
      -- pointer and must be real content.
      sample_ok, sample = pcall(vim.fn.readfile, self.absolute_path, "", 11)
    end
    if self.lfs_smudge and sample_ok and git_lfs.is_pointer(sample) then
      -- Smudge the on-disk pointer, subject to the same size cap as the
      -- COMMIT path.
      local sz = git_lfs.parse_size(sample)
      if git_lfs.MAX_SMUDGE_BYTES > 0 and sz and sz > git_lfs.MAX_SMUDGE_BYTES then
        DiffviewGlobal.logger:warn(
          fmt(
            "[vcs.File:produce_data] LFS object for %s is %d bytes (> %d limit); showing pointer bytes. Raise `require('diffview.vcs.adapters.git.lfs').MAX_SMUDGE_BYTES` to override.",
            self.path,
            sz,
            git_lfs.MAX_SMUDGE_BYTES
          )
        )
        callback(nil, sample)
        return
      end
      local serr, smudged = await(git_lfs.smudge(self.adapter, self.path, sample))
      if smudged then
        callback(nil, smudged)
        return
      end
      DiffviewGlobal.logger:warn(
        fmt(
          "[vcs.File:produce_data] LFS smudge failed for %s; showing pointer bytes. Is `git-lfs` installed? Details: %s",
          self.path,
          serr and table.concat(serr, "\n") or "no output"
        )
      )
      callback(nil, sample)
      return
    end
    if self.lfs_smudge and sample_ok then
      -- Smudged content on disk within the cap, which `create_buffer`
      -- opens as a plain file.
      callback(read_local_lines(self.absolute_path))
      return
    end
    -- Pointer-view (either `lfs_smudge=false` or oversized-smudged
    -- fallback). If disk already holds the pointer, use its bytes
    -- directly; otherwise synthesize via `git lfs pointer --file=`,
    -- which streams through the file without buffering it.
    if sample_ok and git_lfs.is_pointer(sample) then
      callback(nil, sample)
      return
    end
    local perr, pointer = await(git_lfs.working_tree_pointer(self.adapter, self.absolute_path))
    if perr or not pointer then
      callback(perr or { "working-tree pointer unavailable" })
      return
    end
    callback(nil, pointer)
    return
  end

  local err, data = await(self.adapter:show(self.path, self.rev))

  if err then
    callback(err)
    return
  end

  -- Opt-in pointer-to-content expansion: `git show` returns the ~130-byte
  -- pointer by default, and the real content can be arbitrarily large.
  if self.lfs_smudge then
    local git_lfs = require("diffview.vcs.adapters.git.lfs")
    if git_lfs.is_pointer(data) then
      local sz = git_lfs.parse_size(data)
      if git_lfs.MAX_SMUDGE_BYTES > 0 and sz and sz > git_lfs.MAX_SMUDGE_BYTES then
        DiffviewGlobal.logger:warn(
          fmt(
            "[vcs.File:produce_data] LFS object for %s is %d bytes (> %d limit); showing pointer bytes. Raise `require('diffview.vcs.adapters.git.lfs').MAX_SMUDGE_BYTES` to override.",
            self.path,
            sz,
            git_lfs.MAX_SMUDGE_BYTES
          )
        )
      else
        local serr, smudged = await(git_lfs.smudge(self.adapter, self.path, data))
        if smudged then
          data = smudged
        else
          DiffviewGlobal.logger:warn(
            fmt(
              "[vcs.File:produce_data] LFS smudge failed for %s; showing pointer bytes. Is `git-lfs` installed? Details: %s",
              self.path,
              serr and table.concat(serr, "\n") or "no output"
            )
          )
        end
      end
    end
  end

  callback(nil, data)
end)

---Cached, lazy check: is this file configured as LFS-tracked (per the
---index's `.gitattributes`) AND is `git-lfs` on `PATH`? Reporting tracked
---without `git-lfs` would steer `create_buffer` into a pointer-mode path
---whose `git lfs pointer` call would fail, leaving every LFS-tracked
---LOCAL buffer unloadable. Non-git adapters never report tracked.
---@private
---@param self vcs.File
---@param callback fun(tracked: boolean)
File._lfs_tracked = async.wrap(function(self, callback)
  if self._lfs_tracked_cached ~= nil then
    callback(self._lfs_tracked_cached)
    return
  end
  -- One `pcall` covers all failure modes: the git module failing to load,
  -- an adapter that is not a class instance (e.g., `NULL_FILE`'s stub
  -- table), and the `instanceof` call itself.
  local ok, is_git = pcall(function()
    local GitAdapter = require("diffview.vcs.adapters.git").GitAdapter
    return self.adapter:instanceof(GitAdapter)
  end)
  if not (ok and is_git) or vim.fn.executable("git-lfs") ~= 1 then
    self._lfs_tracked_cached = false
    callback(false)
    return
  end
  local git_lfs = require("diffview.vcs.adapters.git.lfs")
  local tracked = await(git_lfs.cached_is_tracked(self.adapter, self.path))
  self._lfs_tracked_cached = tracked
  callback(tracked)
end)

---@param self vcs.File
---@param callback function
File.create_buffer = async.wrap(function(self, callback)
  ---@diagnostic disable: invisible
  await(async.scheduler())

  if self == File.NULL_FILE then
    callback(File._get_null_buffer())
    return
  end

  if self:is_valid() then
    callback(self.bufnr)
    return
  end

  -- An in-flight `create_buffer` on this same File has set `bufnr` but
  -- hasn't finished populating its content. Wait for it instead of
  -- returning a half-built buffer.
  if self._loading then
    await(self._loading)
    if self:is_valid() then
      callback(self.bufnr)
      return
    end
    -- The in-flight call exited without marking the file loaded. Re-raise
    -- the same error it observed so all waiters share its outcome
    -- (cancellation, `produce_data` failure, etc.).
    error(self._loading_error or ("Concurrent buffer load failed for: " .. tostring(self.path)))
  end

  -- First caller: install the signal that concurrent callers will await.
  -- It must be sent on every exit path (success, error, cancellation) so
  -- waiters never hang.
  local loading = Signal()
  self._loading = loading

  -- Clear stale state from any prior successful load. A buffer wiped
  -- outside `dispose_buffer` (e.g. user `:bdelete`) leaves `loaded=true`
  -- with an invalid `bufnr`; without this reset, a concurrent caller
  -- would short-circuit on `is_valid()` as soon as we allocate the fresh
  -- bufnr below but before its content is populated.
  self.loaded = false
  if self.bufnr and not api.nvim_buf_is_valid(self.bufnr) then
    self.bufnr = nil
  end

  -- Tracks a `diffview://` buffer freshly allocated by this call. On any
  -- post-creation error we wipe it so a retry (or a sibling File instance)
  -- doesn't pick up the half-built placeholder via `find_named_buffer`.
  local created_fresh_bufnr

  local ok, err = pcall(function()
    -- Bail out if the file was deactivated during the scheduler yield
    -- (e.g. user navigated away). This covers all code paths below:
    -- binary check, local buffer creation, stage blob lookup, and
    -- produce_data.
    if not self.active then
      error(File.CANCELLED)
    end

    -- Decide the LFS routing for LOCAL first: pointer-view and
    -- raw-pointer-on-disk cases need to route through `diffview://`
    -- regardless of the working-tree bytes, so they must bypass the
    -- generic binary short-circuit below. Without this, a checked-out
    -- binary LFS object trips `is_binary` and nulls the LOCAL side,
    -- leaving an asymmetric diff against the textual pointer on the
    -- COMMIT side (and a cached `binary=true` the toggle can't clear).
    local lfs_use_diffview_buf = false
    if self.rev.type == RevType.LOCAL and not self.nulled then
      local git_lfs = require("diffview.vcs.adapters.git.lfs")
      local is_lfs = await(self:_lfs_tracked())
      -- `_lfs_tracked` resumes in libuv's fast event context; hop onto
      -- nvim's scheduler before any API-touching work below.
      await(async.scheduler())
      -- Re-check `active` after the two awaits: the file may have been
      -- deactivated while `git check-attr` was in flight (navigation,
      -- view teardown), and the subsequent binary check and buffer
      -- allocation would otherwise be wasted and leave a half-built
      -- diffview buffer for `find_named_buffer` to pick up.
      if not self.active then
        error(File.CANCELLED)
      end
      -- Reset per-call. `convert_layout` may hand a File back for a
      -- second `create_buffer` run with the on-disk state changed
      -- (e.g., smudged-vs-pointer); recompute from scratch each time.
      self._lfs_smudge_from_pointer = nil
      -- Also honour `_lfs_force_route`: `toggle_lfs_smudge` sets it when
      -- the index's `.gitattributes` doesn't flag this path as LFS but a
      -- side's blob is nevertheless a pointer (tracking removed since
      -- the historical commit, rename to an untracked extension). Without
      -- this gate, LOCAL would fall through to `_create_local_buffer` and
      -- render raw working-tree bytes while the other side renders smudged
      -- content, producing an asymmetric diff and bypassing the size cap.
      if is_lfs or self._lfs_force_route then
        if not self.lfs_smudge then
          -- Pointer-view: route through `diffview://` so both sides diff
          -- as pointers.
          lfs_use_diffview_buf = true
        else
          -- `lfs_smudge=true`: inspect the working-tree bytes. There
          -- are three cases:
          --   (a) smudged content on disk, over `MAX_SMUDGE_BYTES`:
          --       fall back to pointer view with a warning rather than
          --       loading a multi-GB file into a regular buffer that
          --       `vim.diff` would then stall nvim on.
          --   (b) raw pointer on disk (`GIT_LFS_SKIP_SMUDGE=1` or a
          --       late `git lfs install`): smudge it ourselves via the
          --       `diffview://` path so LOCAL matches the COMMIT side.
          --   (c) smudged content on disk, within the cap: let
          --       `_create_local_buffer` open the file directly. The
          --       generic binary check below still applies here, so a
          --       binary payload under `diff_binaries=false` nulls out
          --       as usual.
          -- Stat first so `readfile` can't swallow a huge newline-free
          -- payload before the size guard runs; `readfile`'s line limit
          -- bounds line count, not bytes.
          local stat = pl:stat(self.absolute_path)
          if stat and git_lfs.MAX_SMUDGE_BYTES > 0 and stat.size > git_lfs.MAX_SMUDGE_BYTES then
            DiffviewGlobal.logger:warn(
              fmt(
                "[vcs.File:create_buffer] LOCAL working-tree size for %s is %d bytes (> %d limit); showing pointer view. Raise `require('diffview.vcs.adapters.git.lfs').MAX_SMUDGE_BYTES` to override.",
                self.path,
                stat.size,
                git_lfs.MAX_SMUDGE_BYTES
              )
            )
            lfs_use_diffview_buf = true
          else
            local sample_ok, sample = pcall(vim.fn.readfile, self.absolute_path, "", 11)
            if sample_ok and git_lfs.is_pointer(sample) then
              lfs_use_diffview_buf = true
              self._lfs_smudge_from_pointer = true
            end
          end
        end
      end
    end

    -- Don't probe a nulled side: the result is unused (it routes to the NULL
    -- buffer below), and for a deleted file the gone `LOCAL` path makes
    -- `is_binary` false-positive, which would hide the deletion in inline.
    -- Also skip when the LOCAL side will route through `diffview://` for
    -- LFS: the virtual buffer holds the pointer text, so the working-tree
    -- bytes' binariness is irrelevant.
    if
      self.binary == nil
      and not self.nulled
      and not lfs_use_diffview_buf
      and not config.get_config().diff_binaries
    then
      self.binary = self.adapter:is_binary(self.path, self.rev)
    end

    self.shown_empty = nil
    if self.nulled or self.binary then
      if not self.nulled and self.rev.type == RevType.LOCAL then
        local stat = vim.uv.fs_lstat(self.absolute_path)
        self.shown_empty = stat ~= nil and stat.type == "file" and stat.size == 0
      end
      self.bufnr = File._get_null_buffer()
      self:post_buf_created()
      return
    end

    if self.rev.type == RevType.LOCAL and not lfs_use_diffview_buf then
      self:_create_local_buffer()
      return
    end
    -- Non-LOCAL, or LOCAL LFS via `diffview://`: fall through to the
    -- `diffview://` buffer creation below.

    -- Unmerged entries may not have all stage blobs (e.g., delete/modify
    -- conflicts). Missing stage blobs should render as null buffers. Skip
    -- when an upfront VCS probe already verified the stage so a transient
    -- `rev-parse` failure cannot falsely flip an existing stage to `nulled`.
    if
      not self._stage_verified
      and self.rev.type == RevType.STAGE
      and self.rev.stage > 0
      and self.adapter.file_blob_hash
    then
      if not self.adapter:file_blob_hash(self.path, ":" .. self.rev.stage) then
        self.nulled = true
        self.bufnr = File._get_null_buffer()
        self:post_buf_created()
        return
      end
    end

    local context
    if self.rev.type == RevType.COMMIT then
      context = self.rev:abbrev(11)
    elseif self.rev.type == RevType.STAGE then
      context = fmt(":%d:", self.rev.stage)
    elseif self.rev.type == RevType.CUSTOM then
      context = "[custom]"
    elseif self.rev.type == RevType.LOCAL then
      -- Only reached for the LOCAL+LFS routes above. The two display
      -- modes get distinct contexts so a stale buffer from the other
      -- mode isn't accidentally reused via `find_named_buffer`.
      context = self._lfs_smudge_from_pointer and "[lfs-local-smudged]" or "[lfs-local]"
    end
    -- Append an `[lfs-smudged]` suffix for non-LOCAL smudged buffers so
    -- a parallel view (e.g., same commit+path in a second tab) with the
    -- opposite smudge state doesn't collide via `find_named_buffer` and
    -- return a buffer populated in the other mode. LOCAL already handled
    -- its own split above.
    if self.lfs_smudge and self.rev.type ~= RevType.LOCAL then
      context = context .. " [lfs-smudged]"
    end

    local fullname = pl:join("diffview://", self.adapter.ctx.dir, context, self.path)

    self.bufnr = utils.find_named_buffer(fullname)

    if self.bufnr then
      -- Only reuse a found buffer if a prior successful load marked it
      -- ready. An unmarked buffer may belong to a different File instance
      -- whose load is still in flight; since we don't yet coordinate
      -- across File instances, refuse to return a half-built buffer.
      if vim.b[self.bufnr].diffview_loaded then
        return
      end
      self.bufnr = nil
      error("Found unloaded `diffview://` buffer: " .. fullname)
    end

    -- Create buffer and set name *before* calling `produce_data()` to ensure
    -- that multiple file instances won't ever try to create the same file.
    self.bufnr = api.nvim_create_buf(false, false)
    created_fresh_bufnr = self.bufnr
    api.nvim_buf_set_name(self.bufnr, fullname)

    -- If the file was deactivated (e.g. the user navigated away) before we
    -- start the expensive produce_data call, bail out. The outer handler
    -- wipes `created_fresh_bufnr`.
    if not self.active then
      error(File.CANCELLED)
    end

    local data_err, lines = await(self:produce_data())
    -- Ensure the cleanup below and the caller don't run in the job's fast
    -- callback.
    await(async.scheduler())
    if data_err then
      error(table.concat(data_err, "\n"))
    end

    -- If the file was deactivated while produce_data was running, bail
    -- out. The outer handler wipes `created_fresh_bufnr`.
    if not self.active then
      error(File.CANCELLED)
    end

    -- Revalidate buffer in case the file was destroyed before `produce_data()`
    -- returned.
    if not api.nvim_buf_is_valid(self.bufnr) then
      error("The buffer has been invalidated!")
    end

    -- Post-smudge binary check: the pre-await `is_binary` call inspected
    -- the pointer blob (text) for non-LOCAL LFS-smudged sides and the
    -- pointer-on-disk LOCAL case, so a binary smudged payload reaches
    -- here undetected. For COMMIT/STAGE the pointer probe already set
    -- `self.binary = false`, so gate on `not self.binary` (false or nil)
    -- rather than nil only. Scan a bounded prefix of the content for
    -- NUL and route to the shared null buffer when `diff_binaries=false`,
    -- so a binary LFS object does not display as mojibake against the
    -- other side.
    if
      not self.binary
      and (self.lfs_smudge or self._lfs_smudge_from_pointer)
      and not config.get_config().diff_binaries
      and File._lines_look_binary(lines)
    then
      self.binary = true
      pcall(api.nvim_buf_delete, self.bufnr, { force = true })
      if self.bufnr == created_fresh_bufnr then
        created_fresh_bufnr = nil
      end
      self.bufnr = File._get_null_buffer()
      self:post_buf_created()
      return
    end
    local bufopts = vim.deepcopy(File.bufopts)

    -- LFS-smudged stage-0 buffers stay read-only: `stage_index_file`
    -- hashes the temp file via `git hash-object -w`, which bypasses the
    -- LFS clean filter. Writing a smudged buffer would stage the full
    -- payload as a regular blob instead of a pointer. Until that write
    -- path is supported, suppress the modifiable/acwrite setup.
    if self.rev.type == RevType.STAGE and self.rev.stage == 0 and not self.lfs_smudge then
      self.blob_hash = self.adapter:file_blob_hash(self.path)
      bufopts.modifiable = true
      bufopts.buftype = "acwrite"
      bufopts.undolevels = nil
      utils.tbl_set(File.index_bufmap, { self.adapter.ctx.toplevel, self.path }, self.bufnr)

      api.nvim_create_autocmd("BufWriteCmd", {
        buffer = self.bufnr,
        nested = true,
        callback = function()
          self.adapter:stage_index_file(self)
        end,
      })
    end

    for option, value in pairs(bufopts) do
      vim.bo[self.bufnr][option] = value
    end

    local last_modifiable = vim.bo[self.bufnr].modifiable
    local last_modified = vim.bo[self.bufnr].modified
    vim.bo[self.bufnr].modifiable = true
    api.nvim_buf_set_lines(self.bufnr, 0, -1, false, lines)

    -- Prevent LSP clients from attaching to `diffview://` buffers and disable
    -- auto-formatting. LSP servers may not support the custom URI scheme, and
    -- the buffer content may be from a different revision making LSP features
    -- incorrect or harmful.
    install_virtual_buf_guard(self.bufnr)

    -- Disable treesitter highlighting on large non-LOCAL buffers. Treesitter
    -- may still perform an initial parse during filetype detection, but
    -- stopping it prevents the ongoing re-parses during cursor movement and
    -- scrolling that cause the actual performance problems in diff views.
    local threshold = config.get_config().large_file_threshold
    local disable_ts = threshold > 0 and #lines > threshold

    if disable_ts then
      vim.b[self.bufnr].diffview_disable_ts = true
    end

    api.nvim_buf_call(self.bufnr, function()
      vim.cmd("filetype detect")
    end)

    if disable_ts then
      pcall(vim.treesitter.stop, self.bufnr)
    end

    -- Match the index buffer's fileformat to the working tree file so that
    -- saving the buffer does not inadvertently convert line endings.
    if self.rev.type == RevType.STAGE and self.rev.stage == 0 then
      local abs_path = self.absolute_path or pl:absolute(self.path, self.adapter.ctx.toplevel)
      if vim.fn.filereadable(abs_path) == 1 then
        local first_line = vim.fn.readfile(abs_path, "B", 1)
        if first_line[1] and first_line[1]:find("\r$") then
          vim.bo[self.bufnr].fileformat = "dos"
        else
          vim.bo[self.bufnr].fileformat = "unix"
        end
      end
    end

    -- Disable context plugins that interfere with scrollbind alignment.
    -- Note: nvim-treesitter-context does NOT check this variable by default;
    -- users must configure `on_attach` callback to check it. context.vim does.
    vim.b[self.bufnr].ts_context_disable = true
    vim.b[self.bufnr].context_enabled = false

    vim.bo[self.bufnr].modifiable = last_modifiable
    vim.bo[self.bufnr].modified = last_modified
    -- Mark this `diffview://` buffer as fully populated. Other File
    -- instances that resolve to the same `fullname` via
    -- `find_named_buffer` use this flag to know the buffer's content is
    -- ready and safe to reuse.
    vim.b[self.bufnr].diffview_loaded = true
    self:post_buf_created()
  end)

  if not ok then
    release_local_guard(self)
  end
  if not ok and created_fresh_bufnr then
    -- Wipe the half-built `diffview://` buffer so a retry (or a sibling
    -- File instance) doesn't pick it up via `find_named_buffer`.
    pcall(api.nvim_buf_delete, created_fresh_bufnr, { force = true })
    if self.bufnr == created_fresh_bufnr then
      self.bufnr = nil
    end
  end

  -- Mark loaded only on success; stash the error and signal either way so
  -- waiters unblock and see the same outcome.
  if ok then
    self.loaded = true
  end
  self._loading_error = err
  self._loading = nil
  loading:send()

  if not ok then
    error(err)
  end

  callback(self.bufnr)
  ---@diagnostic enable: invisible
end)

function File:is_valid()
  -- `loaded` is set only after `produce_data` populates the buffer, so a
  -- mid-load placeholder (bufnr created, content pending) does not read
  -- as valid.
  return self.bufnr ~= nil and api.nvim_buf_is_valid(self.bufnr) and self.loaded
end

---@param t1 table
---@param t2 table
---@return vcs.File.AttachState
local function prepare_attach_opt(t1, t2)
  local res = vim.tbl_extend("keep", t1, {
    keymaps = {},
    disable_diagnostics = false,
    disable_codelens = false,
  })

  for k, v in pairs(t2) do
    local t = type(res[k])

    if t == "boolean" then
      res[k] = res[k] or v
    elseif t == "table" and type(v) == "table" then
      res[k] = vim.tbl_extend("force", res[k], v)
    else
      res[k] = v
    end
  end

  return res
end

---@class vcs.File.AttachState
---@field keymaps? table
---@field saved_keymaps table<string, table> Original buffer keymaps saved before overwriting.
---@field disable_diagnostics boolean
---@field disable_codelens? boolean
---@field codelens_restore? "global"|"buffer" How to restore LSP code lenses on detach: `"global"` honours the current global setting, `"buffer"` restores a buffer-local override.
---@field owners? table<vcs.File, boolean>

local CODELENS_AUGROUP_NAME = "diffview_codelens_guard"
---@type integer?
local codelens_autocmd_id = nil

---Disable LSP code lenses on `bufnr` if they are currently enabled, recording
---whether enablement was inherited globally or set per buffer so
---`detach_buffer` restores them without overriding a later global disable.
---@param bufnr integer
---@param state vcs.File.AttachState
local function disable_codelens_if_enabled(bufnr, state)
  -- Wrap the indexed access so `pcall` also covers lazy-loading `vim.lsp`.
  pcall(function()
    local codelens = vim.lsp.codelens
    if
      codelens
      and type(codelens.is_enabled) == "function"
      and type(codelens.enable) == "function"
      and codelens.is_enabled({ bufnr = bufnr })
    then
      local restore = codelens.is_enabled() and "global" or "buffer"
      codelens.enable(false, { bufnr = bufnr })
      if not state.codelens_restore then
        state.codelens_restore = restore
      end
    end
  end)
end

---Return whether any currently attached buffer suppresses LSP code lenses.
---@return boolean
local function has_codelens_disabled_buf()
  for bufnr, st in pairs(File.attached) do
    if st.disable_codelens and api.nvim_buf_is_valid(bufnr) then
      return true
    end
  end
  return false
end

---Keep a single shared `LspAttach` guard active while at least one attached
---buffer suppresses code lenses, and delete it once none remain.
local function sync_codelens_autocmd()
  if not HAS_NVIM_0_12 then
    return
  end

  if has_codelens_disabled_buf() then
    if not codelens_autocmd_id then
      local group = api.nvim_create_augroup(CODELENS_AUGROUP_NAME, { clear = true })
      codelens_autocmd_id = api.nvim_create_autocmd("LspAttach", {
        group = group,
        callback = function()
          local function suppress_attached()
            for bufnr, st in pairs(File.attached) do
              if st.disable_codelens and api.nvim_buf_is_valid(bufnr) then
                disable_codelens_if_enabled(bufnr, st)
              end
            end
          end
          -- First turn catches synchronous `LspAttach` and `on_attach`
          -- handlers; second turn catches handlers that defer enablement via
          -- `vim.schedule` / `vim.schedule_wrap` (including a client's
          -- `on_attach`, which Neovim invokes after `LspAttach`). Watching all
          -- `LspAttach` events also catches handlers on unrelated buffers that
          -- enable code lenses globally.
          vim.schedule(function()
            suppress_attached()
            vim.schedule(suppress_attached)
          end)
        end,
      })
    end
  elseif codelens_autocmd_id then
    pcall(api.nvim_del_autocmd, codelens_autocmd_id)
    codelens_autocmd_id = nil
  end
end

---Save any existing buffer-local keymap for the given mode and lhs before
---diffview overwrites it, so we can restore it on detach.
---@param bufnr integer
---@param saved table<string, table>
---@param mode_map_cache table<string, table>
---@param mode string
---@param lhs string
local function save_existing_keymap(bufnr, saved, mode_map_cache, mode, lhs)
  local key = mode .. " " .. lhs
  if saved[key] then
    return
  end

  local mode_cache = mode_map_cache[mode]
  if not mode_cache then
    mode_cache = {}
    for _, km in ipairs(api.nvim_buf_get_keymap(bufnr, mode)) do
      if km.lhs and mode_cache[km.lhs] == nil then
        mode_cache[km.lhs] = km
      end
    end
    mode_map_cache[mode] = mode_cache
  end

  local km = mode_cache[lhs]
  if not km then
    return
  end

  saved[key] = {
    mode = mode,
    lhs = lhs,
    rhs = km.rhs or "",
    callback = km.callback,
    opts = {
      buffer = bufnr,
      desc = km.desc,
      silent = km.silent == 1 or km.silent == true,
      noremap = km.noremap == 1 or km.noremap == true,
      nowait = km.nowait == 1 or km.nowait == true,
      expr = km.expr == 1 or km.expr == true,
    },
  }
end

---@param force? boolean
---@param opt? vcs.File.AttachState
function File:attach_buffer(force, opt)
  if self.bufnr then
    local new_opt = false
    local cur_state = File.attached[self.bufnr]
    local state = prepare_attach_opt(cur_state or {}, opt or {})

    if opt and cur_state then
      new_opt = not vim.deep_equal(cur_state, opt)
    end

    if force or new_opt or not cur_state then
      local conf = config.get_config()

      -- Keymaps
      state.keymaps = config.extend_keymaps(conf.keymaps.view, state.keymaps)
      state.saved_keymaps = state.saved_keymaps or {}
      local default_map_opt = { silent = true, nowait = true, buffer = self.bufnr }
      local existing_maps_by_mode = {}

      for _, mapping in ipairs(state.keymaps) do
        local modes = type(mapping[1]) == "table" and mapping[1] or { mapping[1] }
        for _, mode in ipairs(modes) do
          save_existing_keymap(
            self.bufnr,
            state.saved_keymaps,
            existing_maps_by_mode,
            mode,
            mapping[2]
          )
        end
        local map_opt =
          vim.tbl_extend("force", default_map_opt, mapping[4] or {}, { buffer = self.bufnr })
        vim.keymap.set(mapping[1], mapping[2], mapping[3], map_opt)
      end

      -- Diagnostics
      if state.disable_diagnostics then
        vim.diagnostic.enable(false, { bufnr = self.bufnr })
      end

      -- Code lenses (Neovim 0.12+): virtual lines above definitions misalign
      -- side-by-side diff panes. Disable only if currently enabled so we do
      -- not turn them on for users who never enabled them.
      if HAS_NVIM_0_12 and state.disable_codelens and api.nvim_buf_is_valid(self.bufnr) then
        disable_codelens_if_enabled(self.bufnr, state)
      end

      -- Inlay hints: Always disable for non-LOCAL buffers to prevent
      -- "Invalid 'col': out of range" errors. Inlay hint positions are
      -- computed for the current file version, which may differ from the
      -- revision shown in the diff buffer.
      if self.rev and self.rev.type ~= RevType.LOCAL then
        -- Wrap the indexed call so pcall also covers the lazy-load of
        -- `vim.lsp`; see the matching note at `buf_detach_client` above.
        pcall(function()
          vim.lsp.inlay_hint.enable(false, { bufnr = self.bufnr })
        end)
      end

      File.attached[self.bufnr] = state
      sync_codelens_autocmd()

      -- Keymaps are registered asynchronously (after buffer creation and
      -- content loading). Fire BufReadPost once so plugins like which-key.nvim
      -- re-scan buffer-local keymaps and make them discoverable immediately.
      -- Guard: emit only on first attach to avoid re-running all BufReadPost
      -- handlers on repeated open_file() calls for the same buffer.
      -- Skip for buffers where treesitter was intentionally disabled
      -- (large_file_threshold): BufReadPost would trigger a full treesitter
      -- re-parse, defeating the large-file optimisation.
      -- Suppress FileType during the synthetic emission: nvim's
      -- `filetypedetect` augroup re-runs filetype detection on BufReadPost,
      -- which re-fires FileType. A user FileType handler can then clobber
      -- diffview's window-local options (e.g. replacing `foldmethod = "diff"`
      -- with `foldmethod = "expr"`). See #113.
      local should_emit_buf_read = not vim.b[self.bufnr].diffview_buf_read_emitted
        and not vim.b[self.bufnr].diffview_disable_ts
      if should_emit_buf_read then
        vim.b[self.bufnr].diffview_buf_read_emitted = true
        local saved_ei = vim.o.eventignore
        ---@diagnostic disable-next-line: undefined-field -- `vim.opt.X` is magic; LuaLS doesn't see it as `vim.Option`.
        vim.opt.eventignore:append("FileType")
        pcall(api.nvim_buf_call, self.bufnr, function()
          api.nvim_exec_autocmds("BufReadPost", { buffer = self.bufnr, modeline = false })
        end)
        vim.o.eventignore = saved_ei
      end
    end

    -- Record each attaching `File` as an owner so `detach_buffer` ignores
    -- stale `File` instances (e.g., an inactive view tearing down a shared
    -- LOCAL buffer) and only releases shared state (including the null buffer)
    -- once the last owner detaches. Tracked outside the setup block so a
    -- caller reusing matching opt (or none) still registers. `File.NULL_FILE`
    -- itself is excluded because it attaches on demand and is never detached.
    if self ~= File.NULL_FILE then
      local st = File.attached[self.bufnr]
      if st then
        st.owners = st.owners or {}
        st.owners[self] = true
      end
    end
  end
end

function File:detach_buffer()
  if self.bufnr then
    local state = File.attached[self.bufnr]

    if state then
      if state.owners then
        if not state.owners[self] then
          return
        end
        state.owners[self] = nil
        if next(state.owners) then
          return
        end
      end

      -- Keymaps: remove diffview's mappings.
      for lhs, mapping in pairs(state.keymaps) do
        if type(lhs) == "number" then
          local modes = type(mapping[1]) == "table" and mapping[1] or { mapping[1] }
          for _, mode in ipairs(modes) do
            pcall(api.nvim_buf_del_keymap, self.bufnr, mode, mapping[2])
          end
        else
          pcall(api.nvim_buf_del_keymap, self.bufnr, "n", lhs)
        end
      end

      -- Restore original buffer keymaps that were saved before attach.
      if state.saved_keymaps then
        for _, km in pairs(state.saved_keymaps) do
          local rhs = km.callback or km.rhs
          if rhs and api.nvim_buf_is_valid(self.bufnr) then
            pcall(vim.keymap.set, km.mode, km.lhs, rhs, km.opts)
          end
        end
      end

      -- Diagnostics
      if state.disable_diagnostics and api.nvim_buf_is_valid(self.bufnr) then
        vim.diagnostic.enable(true, { bufnr = self.bufnr })
      end

      -- Code lenses (Neovim 0.12+): restore code lenses only if diffview
      -- disabled them.
      if HAS_NVIM_0_12 and state.codelens_restore and api.nvim_buf_is_valid(self.bufnr) then
        pcall(function()
          local codelens = vim.lsp.codelens
          if codelens and type(codelens.enable) == "function" then
            if state.codelens_restore == "global" then
              if type(codelens.is_enabled) == "function" then
                codelens.enable(codelens.is_enabled(), { bufnr = self.bufnr })
              end
            else
              codelens.enable(true, { bufnr = self.bufnr })
            end
          end
        end)
      end

      -- Re-enable inlay hints for non-LOCAL buffers (if they were disabled).
      if self.rev and self.rev.type ~= RevType.LOCAL then
        pcall(function()
          vim.lsp.inlay_hint.enable(true, { bufnr = self.bufnr })
        end)
      end

      File.attached[self.bufnr] = nil
      sync_codelens_autocmd()
    end
  end
end

function File:dispose_buffer()
  if self.bufnr and api.nvim_buf_is_loaded(self.bufnr) then
    self:detach_buffer()
    release_local_guard(self)

    if not lib.is_buf_in_use(self.bufnr, { self }) then
      File.safe_delete_buf(self.bufnr)
    end
  else
    -- Buffer was unloaded out from under us (e.g., via `:bdelete`) before
    -- dispose. Still release the LOCAL guard so the `LspAttach` autocmd
    -- and `autoformat = false` don't persist on the stale handle.
    release_local_guard(self)
  end

  self.bufnr = nil
  -- Reset so a later `create_buffer` re-loads from scratch.
  self.loaded = false
end

function File.safe_delete_buf(bufnr)
  if not bufnr or bufnr == File.NULL_FILE.bufnr or not api.nvim_buf_is_loaded(bufnr) then
    return
  end

  for _, winid in ipairs(utils.win_find_buf(bufnr, 0)) do
    File.load_null_buffer(winid)
  end

  pcall(api.nvim_buf_delete, bufnr, { force = true })
end

-- Vim built-in diff keys that need to be swallowed while the null placeholder
-- is visible. Diff2 layouts use `do`/`dp`; Diff3/Diff4 layers `[1-3]do` on top
-- via the layout keymaps. Guarding them all keeps typeahead like `2do` from
-- resolving to native `:diffget` on an empty buffer between `init_layout` and
-- the first real `set_file` (see #262).
local NULL_GUARD_KEYS = { "do", "dp", "1do", "2do", "3do" }

---@param bufnr integer
local function install_null_buffer_guards(bufnr)
  for _, lhs in ipairs(NULL_GUARD_KEYS) do
    vim.keymap.set({ "n", "x" }, lhs, "<Nop>", {
      buffer = bufnr,
      nowait = true,
      silent = true,
      desc = "diffview: swallow typeahead on the null placeholder",
    })
  end
end

---@static Get the bufid of the null buffer. Create it if it's not loaded.
---@return integer
function File._get_null_buffer()
  if not api.nvim_buf_is_loaded(File.NULL_FILE.bufnr or -1) then
    local bufname = "diffview://null"
    -- Adopt an existing `diffview://null` buffer if one is still around
    -- (e.g., from a previous diffview session). Wiping it would call
    -- `nvim_win_close` on every window showing it, which throws E444 when
    -- that buffer happens to occupy the only window in the current tabpage.
    local bn = utils.find_named_buffer(bufname) or api.nvim_create_buf(false, false)
    -- An adopted buffer may be unloaded; force-load it so the outer guard
    -- above sees it as loaded on later calls.
    if not api.nvim_buf_is_loaded(bn) then
      vim.fn.bufload(bn)
    end
    -- Reset content in case the adopted buffer carries stale lines from a
    -- previous session; the null buffer must always be empty.
    vim.bo[bn].modifiable = true
    api.nvim_buf_set_lines(bn, 0, -1, false, {})
    for option, value in pairs(File.bufopts) do
      vim.bo[bn][option] = value
    end
    -- `nvim_buf_set_lines` flips `modified`; clear it so a hidden adopted
    -- null buffer never trips `:quit`/`bdelete` with unsaved-changes errors.
    vim.bo[bn].modified = false

    if vim.fn.bufname(bn) ~= bufname then
      api.nvim_buf_set_name(bn, bufname)
    end

    File.NULL_FILE.bufnr = bn
  end

  -- Re-install on every call so an adopted buffer whose earlier session was
  -- torn down (and whose buffer-local maps went with it) still ends up
  -- guarded. `vim.keymap.set` is idempotent for the same `{ mode, lhs, opts }`.
  install_null_buffer_guards(File.NULL_FILE.bufnr)

  return File.NULL_FILE.bufnr
end

---@static
function File.load_null_buffer(winid)
  local bn = File._get_null_buffer()
  local ok, err = utils.set_win_buf(winid, bn)
  if not ok then
    error(err)
  end
  File.NULL_FILE:attach_buffer()
end

---@type vcs.File
File.NULL_FILE = File({
  -- NOTE: consider changing this adapter to be an actual adapter instance
  adapter = {
    ctx = {
      toplevel = "diffview://",
    },
  },
  path = "null",
  kind = "working",
  status = "X",
  binary = false,
  nulled = true,
  rev = GitRev.new_null_tree(),
  -- Explicitly disable diff-related window options for the null buffer.
  -- This prevents scrollbind/cursorbind from persisting after closing diffview.
  winopts = {
    diff = false,
    scrollbind = false,
    cursorbind = false,
    foldmethod = "manual",
    foldcolumn = "0",
    foldlevel = 99,
    foldenable = false,
    winhl = {},
  },
})
-- The NULL buffer skips `create_buffer`'s loading path (it's created
-- on-demand by `_get_null_buffer`), so mark it loaded so `is_valid()`
-- accepts it.
File.NULL_FILE.loaded = true

M.File = File
return M
