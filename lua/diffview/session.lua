-- Session restoration.
--
-- `:mksession` saves buffer names but not contents, so `diffview://...`
-- buffers come back empty and inert. On `SessionLoadPost` this module
-- wipes those stale buffers, then replays the `:DiffviewOpen` /
-- `:DiffviewFileHistory` invocations recorded in a `<session>.diffview.json`
-- sidecar (written on `SessionWritePost` / `VimLeave`), restoring per-file
-- cursor and viewport via `winrestview`.
--
-- Gated by `restore_session` (default true). When false, the cleanup pass
-- still runs but save and restore are skipped.

local api = vim.api

local M = {}

-- Bump on any breaking change to the sidecar entry shape; older versions
-- are rejected on read.
local SIDECAR_VERSION = 1

-- A second load or save can supersede scheduled work even at the same path.
local generation = 0

---Returns `true` if `bufnr` belongs to this plugin's UI.
---@param bufnr integer
---@return boolean
local function is_diffview_buf(bufnr)
  if not api.nvim_buf_is_valid(bufnr) then
    return false
  end
  if api.nvim_buf_get_name(bufnr):match("^diffview://") then
    return true
  end
  local ft = vim.bo[bufnr].filetype
  return ft == "DiffviewFiles" or ft == "DiffviewFileHistory"
end

---Returns `true` if `bufnr` is the internal `diffview://null` singleton
---owned by `vcs/file.lua`.
---@param bufnr integer
---@return boolean
local function is_null_buf(bufnr)
  return api.nvim_buf_is_valid(bufnr) and api.nvim_buf_get_name(bufnr) == "diffview://null"
end

---Returns the set of tabpages hosting a live Diffview view, marked
---`t:diffview_view_initialized` by `StandardView`/`NullDiffView`.
---@return table<integer, true>
local function live_tab_set()
  local set = {}
  for _, tab in ipairs(api.nvim_list_tabpages()) do
    if vim.t[tab].diffview_view_initialized then
      set[tab] = true
    end
  end
  return set
end

---Returns `true` if `bufnr` is a stale, session-restored diffview buffer
---safe to wipe. A live view sets `b:diffview_loaded` on file buffers
---(see `vcs/file.lua`), but panel/commit-log buffers don't carry that
---flag, so we also exclude any buffer displayed in a live-view tab. This
---preserves a Diffview opened during `SessionLoadPost` (e.g. from a user
---autocmd) along with its panel buffers. The `diffview://null` singleton
---owned by `vcs/file.lua` is also excluded: wiping it dangles the cached
---`File.NULL_FILE.bufnr` handle until the next `_get_null_buffer` call.
---@param bufnr integer
---@param live_tabs table<integer, true>
---@return boolean
local function is_stale_diffview_buf(bufnr, live_tabs)
  if not is_diffview_buf(bufnr) or vim.b[bufnr].diffview_loaded then
    return false
  end
  if is_null_buf(bufnr) or vim.bo[bufnr].modified then
    return false
  end
  for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
    if live_tabs[api.nvim_win_get_tabpage(win)] then
      return false
    end
  end
  return true
end

---Session files recreate splits in window order and omit floats.
---@param tab integer
local function splits(tab)
  return vim.tbl_filter(function(win)
    return api.nvim_win_get_config(win).relative == ""
  end, api.nvim_tabpage_list_wins(tab))
end

---Match all saved buffer names in order before trusting any positions.
---Only called on tabs already identified by stale Diffview UI.
---@param tab integer
---@param saved table[]
local function close_saved_windows(tab, saved)
  local wins = splits(tab)
  if #wins ~= #saved then
    return
  end
  for i, win in ipairs(wins) do
    local name = api.nvim_buf_get_name(api.nvim_win_get_buf(win))
    if type(saved[i]) ~= "table" or saved[i].name ~= name then
      return
    end
  end
  for i, win in ipairs(wins) do
    if saved[i].owned == true and api.nvim_win_is_valid(win) then
      local buf = api.nvim_win_get_buf(win)
      if
        (vim.bo[buf].buftype == "" or is_null_buf(buf))
        and api.nvim_buf_get_name(buf) == saved[i].name
        and not vim.bo[buf].modified
      then
        pcall(api.nvim_win_close, win, false)
      end
    end
  end
end

---Only unlist hidden, unmodified buffers. A user can open an independent
---split or tab even for a file originally created by Diffview. Keep the
---buffer valid for third-party plugins with outstanding callbacks.
---@param paths string[]
local function unlist_stale_locals(paths)
  for _, path in ipairs(paths) do
    local buf = vim.fn.bufnr(path)
    if
      buf > 0
      and api.nvim_buf_get_name(buf) == path
      and not vim.bo[buf].modified
      and #vim.fn.win_findbuf(buf) == 0
    then
      vim.bo[buf].buflisted = false
    end
  end
end

---Wipe leftover diffview buffers and close tabs that held only review windows.
---@param stale_local_paths? string[]
---@param entries? diffview.session.ViewEntry[]
local function cleanup(stale_local_paths, entries)
  local live_tabs = live_tab_set()
  local saved = {}
  for _, entry in ipairs(entries or {}) do
    if type(entry.windows) == "table" and type(entry.tabpage_order) == "number" then
      saved[entry.tabpage_order] = entry.windows
    end
  end

  -- Seed `tab_has_other` only from stale `diffview://` buffers. A stale
  -- LOCAL can also appear in a user-owned tab opened during the same
  -- session, and seeding from those would auto-close that user tab.
  local tab_has_other = {}
  for _, bufnr in ipairs(api.nvim_list_bufs()) do
    if is_stale_diffview_buf(bufnr, live_tabs) then
      for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
        local tab = api.nvim_win_get_tabpage(win)
        if tab_has_other[tab] == nil then
          tab_has_other[tab] = false
        end
      end
    end
  end
  for tab in pairs(tab_has_other) do
    local windows = saved[api.nvim_tabpage_get_number(tab)]
    if windows then
      close_saved_windows(tab, windows)
    end
    for _, win in ipairs(api.nvim_tabpage_list_wins(tab)) do
      local b = api.nvim_win_get_buf(win)
      -- Legacy v1 sidecars only identified LOCALs by created_paths.
      local legacy_local = not next(saved)
        and not vim.bo[b].modified
        and vim.tbl_contains(stale_local_paths or {}, api.nvim_buf_get_name(b))
      if not is_stale_diffview_buf(b, live_tabs) and not is_null_buf(b) and not legacy_local then
        tab_has_other[tab] = true
        break
      end
    end
  end

  -- Wipe stale UI before closing any remaining placeholder tabs.
  for _, bufnr in ipairs(api.nvim_list_bufs()) do
    if is_stale_diffview_buf(bufnr, live_tabs) then
      pcall(api.nvim_buf_delete, bufnr, { force = true })
    end
  end

  -- Never close the last tabpage: Neovim would exit.
  for tab, has_other in pairs(tab_has_other) do
    if not has_other and api.nvim_tabpage_is_valid(tab) and #api.nvim_list_tabpages() > 1 then
      local pagenr = api.nvim_tabpage_get_number(tab)
      local ok, err = pcall(api.nvim_command, "tabclose " .. pagenr)
      if not ok and type(err) == "string" and err:match("E445") then
        vim.cmd("tabclose! " .. pagenr)
      end
    end
  end
  unlist_stale_locals(stale_local_paths or {})
end

M.cleanup = cleanup

---Returns the sidecar path for the currently-loaded session, or nil if no
---named session is associated with this Neovim instance.
---@return string?
local function sidecar_path()
  local sess = vim.v.this_session
  if sess == nil or sess == "" then
    return nil
  end
  return sess .. ".diffview.json"
end

---Returns the effective `restore_session` config value (defaults to true
---if `diffview.config` fails to load).
---@return boolean
local function enabled()
  local ok, config = pcall(require, "diffview.config")
  if not ok then
    return true
  end
  return config.get_config().restore_session ~= false
end

---Returns the 1-based tabnr of `tabpage`, or a large sentinel if invalid
---(so it sorts last).
---@param tabpage integer
---@return integer
local function tabpage_order(tabpage)
  if tabpage and api.nvim_tabpage_is_valid(tabpage) then
    return api.nvim_tabpage_get_number(tabpage)
  end
  return math.huge
end

---@class diffview.session.ViewEntry
---@field kind "diffview_open"|"file_history"
---@field args string[] Original command-line args as passed to `lib.*`.
---@field literal_cpath? string Worktree root from Git, already expanded.
---@field range? integer[] `{line1, line2}` for `:DiffviewFileHistory` ranges.
---@field tabpage_order integer Sort key so restored views come back in their original tab order.
---@field windows? { name: string, owned?: boolean }[] Saved splits in window order.
---@field selected_file? string Repo-relative path of the active file (`DiffviewOpen` only).
---@field cursor_map? table<string, table> Repo-relative path → the cursor and viewport of every file visited at save time. The loose type is deliberate: this is whatever the sidecar holds. `sanitize_cursor_map` turns it into `StandardView.CarryState`s on read.
---@field toplevel? string Repo root, for debugging.

---Absolute paths of LOCAL buffers the prior diffview session created
---(via `File.created_bufs`), so restore can unlist them without touching
---user-owned buffers.
---@return string[]
local function capture_created_paths()
  local ok, vcs_file = pcall(require, "diffview.vcs.file")
  if not ok then
    return {}
  end
  local paths = {}
  for bufnr in pairs(vcs_file.File.created_bufs or {}) do
    if api.nvim_buf_is_valid(bufnr) then
      local name = api.nvim_buf_get_name(bufnr)
      if name ~= "" then
        paths[#paths + 1] = name
      end
    end
  end
  return paths
end

---Build a serializable entry for `view`, or nil if the view wasn't created
---through one of the recorded entry points or is no longer valid.
---@param view any
---@return diffview.session.ViewEntry?
local function capture_view(view)
  local rec = view._session_record
  if not rec then
    return nil
  end
  if not (view.tabpage and api.nvim_tabpage_is_valid(view.tabpage)) then
    return nil
  end

  local entry = {
    kind = rec.kind,
    args = rec.args,
    range = rec.range,
    literal_cpath = rec.literal_cpath,
    tabpage_order = tabpage_order(view.tabpage),
  }

  -- A LOCAL buffer may predate the review or also appear in a user
  -- split. Record which actual layout windows display their own file.
  if view.cur_layout and view.cur_layout.windows then
    local layout = {}
    for _, win in ipairs(view.cur_layout.windows) do
      if win.id and win.file then
        layout[win.id] = win.file
      end
    end
    entry.windows = vim.tbl_map(function(win)
      local buf = api.nvim_win_get_buf(win)
      local name = api.nvim_buf_get_name(buf)
      local file = layout[win]
      -- A missing comparison side uses the shared null buffer. Its
      -- window can be closed without wiping the singleton.
      local owned = file and file.bufnr == buf and (file.absolute_path == name or is_null_buf(buf))
      return { name = name, owned = owned or nil }
    end, splits(view.tabpage))
  end

  if view.adapter and view.adapter.ctx then
    entry.toplevel = view.adapter.ctx.toplevel
  end

  -- `selected_file` is `DiffView`-only and feeds the constructor on
  -- restore. `FileHistoryPanel:cur_file()` is a method, and its active
  -- file is meaningful only inside an entry, so we don't record one.
  local cur_file_path
  if rec.kind == "diffview_open" and view.panel and view.panel.cur_file then
    cur_file_path = view.panel.cur_file.path
    entry.selected_file = cur_file_path
  elseif rec.kind == "file_history" and view.panel and view.panel.cur_file then
    local ok, file = pcall(view.panel.cur_file, view.panel)
    if ok and file and file.path then
      cur_file_path = file.path
    end
  end

  -- `file_open_pre` snapshots files the user navigated *away* from;
  -- refresh the still-active one before serializing.
  if cur_file_path and view.snapshot_main_view then
    view:snapshot_main_view(cur_file_path)
  end

  if view.cursor_map and next(view.cursor_map) ~= nil then
    -- Only the viewport goes to disk, and in the bare `winsaveview` shape
    -- v1 has always written, so a sidecar from here still restores in an
    -- older checkout that hands the entry straight to `winrestview`. A
    -- buffer handle and the name it carried describe this nvim run, and
    -- `sanitize_cursor_map` would drop them anyway.
    local cursor_map = {}
    for path, state in pairs(view.cursor_map) do
      if type(state.winview) == "table" then
        cursor_map[path] = state.winview
      end
    end
    if next(cursor_map) ~= nil then
      entry.cursor_map = cursor_map
    end
  end

  return entry
end

---An editor without Diffview can replace the session without touching
---its companion. Compare contents even on filesystems with coarse mtimes.
---@return string?
local function session_digest()
  local file = io.open(vim.v.this_session, "rb")
  if not file then
    return nil
  end
  local data = file:read("*a")
  file:close()
  return data and vim.fn.sha256(data) or nil
end

---Walk the live view list, build sidecar entries, and write them to disk.
---When no eligible views exist, deletes any stale sidecar instead.
function M.save()
  if not enabled() then
    return
  end
  local path = sidecar_path()
  if not path then
    return
  end

  generation = generation + 1

  local ok, lib = pcall(require, "diffview.lib")
  if not ok then
    return
  end

  local entries = {}
  for _, view in ipairs(lib.views or {}) do
    local entry = capture_view(view)
    if entry then
      entries[#entries + 1] = entry
    end
  end

  if #entries == 0 then
    -- Nothing to restore: remove any stale sidecar from a previous save.
    os.remove(path)
    return
  end

  table.sort(entries, function(a, b)
    return a.tabpage_order < b.tabpage_order
  end)

  -- Atomic write via temp file + rename (mirrors `selection_store.lua`)
  -- so a crash mid-write can't strand a half-encoded sidecar.
  local payload = vim.json.encode({
    version = SIDECAR_VERSION,
    session_sha256 = session_digest(),
    views = entries,
    created_paths = capture_created_paths(),
  })
  -- Each writer needs its own file in the destination directory. A
  -- shared .tmp lets another editor replace or rename our pending data.
  local fd, tmp = vim.uv.fs_mkstemp(path .. ".XXXXXX")
  if not fd then
    DiffviewGlobal.logger:warn(("[session] cannot create sidecar temp: %s"):format(tmp))
    return
  end
  local data = payload .. "\n"
  local written = vim.uv.fs_write(fd, data, 0)
  local closed = vim.uv.fs_close(fd)
  if written ~= #data or not closed then
    DiffviewGlobal.logger:warn(("[session] failed to write sidecar at %q"):format(tmp))
    pcall(vim.fn.delete, tmp)
    return
  end
  local rename_ok, rename_err = vim.uv.fs_rename(tmp, path)
  if not rename_ok then
    DiffviewGlobal.logger:warn(
      ("[session] failed to rename sidecar %q -> %q: %s"):format(tmp, path, tostring(rename_err))
    )
    pcall(vim.fn.delete, tmp)
  end
end

---Read the sidecar (if any) and return the parsed entries plus the list
---of LOCAL paths the prior session's diffview created, or nil when the
---sidecar is absent / corrupt / wrong version.
---@return diffview.session.ViewEntry[]?, string[]?
local function read_sidecar()
  local path = sidecar_path()
  if not path then
    return nil
  end
  local f = io.open(path, "r")
  if not f then
    return nil
  end
  local data = f:read("*a")
  f:close()
  if not data or data == "" then
    return nil
  end
  local ok, parsed = pcall(vim.json.decode, data)
  if not ok or type(parsed) ~= "table" or type(parsed.views) ~= "table" then
    return nil
  end
  if parsed.version ~= SIDECAR_VERSION then
    return nil
  end
  -- Older v1 sidecars have no digest. Reject a mismatch before using
  -- either the view list or its cleanup metadata.
  if parsed.session_sha256 ~= nil and parsed.session_sha256 ~= session_digest() then
    return nil
  end
  -- Drop non-table / non-string elements so a hand-edited sidecar can't
  -- crash the restore loop or feed garbage into `vim.fn.bufnr`.
  local entries = {}
  for _, e in ipairs(parsed.views) do
    if type(e) == "table" then
      entries[#entries + 1] = e
    end
  end
  local created_paths = {}
  if type(parsed.created_paths) == "table" then
    for _, p in ipairs(parsed.created_paths) do
      if type(p) == "string" and p ~= "" then
        created_paths[#created_paths + 1] = p
      end
    end
  end
  return entries, created_paths
end

-- Adapter discovery pumps the event loop via vim.wait. Replay only the
-- latest load after the current discovery has unwound.
local restore_in_progress = false
local pending_restore ---@type (fun())?

---@return fun(): boolean
local function load_guard()
  local id, path = generation, vim.v.this_session
  return function()
    return id == generation and path == vim.v.this_session
  end
end

-- Constructors register views before returning. Drop only an unopened
-- view if a nested load won the race, never an existing live tab.
local function superseded(lib, view, current)
  if current() then
    return false
  end
  if not view.tabpage then
    lib.dispose_view(view)
  end
  return true
end

local function warn_failed(err)
  local ok, utils = pcall(require, "diffview.utils")
  if ok then
    utils.warn("Failed to restore view: " .. tostring(err))
  else
    vim.notify("[diffview+] Failed to restore view: " .. tostring(err), vim.log.levels.WARN)
  end
end

---Turn a raw sidecar `cursor_map` into `StandardView.CarryState`s, or nil if
---nothing usable remains. Accepts entries as either a bare `winsaveview` dict
---or a `{ winview = ... }` wrapper.
---@param raw any
---@return table<string, StandardView.CarryState>?
local function sanitize_cursor_map(raw)
  if type(raw) ~= "table" then
    return nil
  end
  local out = {}
  for path, value in pairs(raw) do
    if type(path) == "string" and type(value) == "table" then
      -- A sidecar written before the carry holds the `winsaveview` dict bare.
      out[path] = { winview = type(value.winview) == "table" and value.winview or value }
    end
  end
  if next(out) == nil then
    return nil
  end
  return out
end

---@param lib any
---@param entry diffview.session.ViewEntry
---@param current fun(): boolean
local function restore_diffview_entry(lib, entry, current)
  if type(entry.args) ~= "table" then
    return
  end
  local root = type(entry.literal_cpath) == "string" and entry.literal_cpath or nil
  local create_ok, view = pcall(lib.diffview_open, entry.args, root, current)
  if not create_ok then
    warn_failed(view)
    return
  end
  if not view or superseded(lib, view, current) then
    return
  end
  -- Cursor positioning is owned by `cursor_map` + `file_open_new`;
  -- `selected_file` only chooses which file the view opens first.
  if type(entry.selected_file) == "string" then
    view.options = view.options or {}
    view.options.selected_file = entry.selected_file
  end
  local cursor_map = sanitize_cursor_map(entry.cursor_map)
  if cursor_map then
    view.cursor_map = cursor_map
  end
  if not (view.tabpage and api.nvim_tabpage_is_valid(view.tabpage)) then
    local open_ok, open_err = pcall(view.open, view)
    if not open_ok then
      warn_failed(open_err)
    end
  end
end

---@param lib any
---@param entry diffview.session.ViewEntry
---@param current fun(): boolean
local function restore_file_history_entry(lib, entry, current)
  if type(entry.args) ~= "table" then
    return
  end
  local range = type(entry.range) == "table" and entry.range or nil
  local create_ok, view = pcall(lib.file_history, range, entry.args, current)
  if not create_ok then
    warn_failed(view)
    return
  end
  if not view or superseded(lib, view, current) then
    return
  end
  local cursor_map = sanitize_cursor_map(entry.cursor_map)
  if cursor_map then
    view.cursor_map = cursor_map
    if view.emitter then
      -- Only the first completed open resumes the browse; later file switches keep folds closed.
      view.emitter:once("file_open_post", function(_, file)
        local state = file and view.cursor_map[file.path]
        if state then
          state.reveal = true
        end
      end)
    end
  end
  local open_ok, open_err = pcall(view.open, view)
  if not open_ok then
    warn_failed(open_err)
  end
end

---@param entries diffview.session.ViewEntry[]
---@param current fun(): boolean
local function replay(entries, current)
  if not current() or not enabled() or #entries == 0 then
    return
  end
  if restore_in_progress then
    -- A newer load reached its second tick inside an adapter bootstrap.
    -- Resume it once the old constructor has returned.
    pending_restore = function()
      replay(entries, current)
    end
    return
  end

  -- Force the main diffview module to load so its global autocmds are
  -- wired up before any view opens.
  local ok_diffview = pcall(require, "diffview")
  if not ok_diffview then
    return
  end
  local lib = require("diffview.lib")

  -- If a view is already live (e.g., from `-c DiffviewOpen ...` or a
  -- user's own autocmd), honour that instead of overwriting it.
  for _, view in ipairs(lib.views or {}) do
    if view.tabpage and api.nvim_tabpage_is_valid(view.tabpage) then
      return
    end
  end

  -- Defensive: a hand-edited sidecar may have non-numeric tabpage_order.
  table.sort(entries, function(a, b)
    local ao = type(a.tabpage_order) == "number" and a.tabpage_order or math.huge
    local bo = type(b.tabpage_order) == "number" and b.tabpage_order or math.huge
    return ao < bo
  end)

  -- Snapshot pre-existing views so supersession can tell which live tabs
  -- this replay owns vs. ones the user opened independently.
  local pre_existing = {}
  for _, v in ipairs(lib.views or {}) do
    pre_existing[v] = true
  end

  -- Set before any `lib.diffview_open` (which can yield); pcall-wrap so
  -- a throw doesn't leave the guard latched.
  restore_in_progress = true
  local ok, err = pcall(function()
    for _, entry in ipairs(entries) do
      if not current() then
        break
      end
      if entry.kind == "diffview_open" then
        restore_diffview_entry(lib, entry, current)
      elseif entry.kind == "file_history" then
        restore_file_history_entry(lib, entry, current)
      end
    end
  end)
  restore_in_progress = false
  -- If a nested load superseded this one after we had already opened a
  -- view, close and dispose it. Otherwise `replay`'s honour-existing-view
  -- check would see our stale tab and skip the replacement session.
  if not current() then
    local to_dispose = {}
    for _, v in ipairs(lib.views or {}) do
      if not pre_existing[v] then
        to_dispose[#to_dispose + 1] = v
      end
    end
    for _, v in ipairs(to_dispose) do
      pcall(v.close, v)
      lib.dispose_view(v)
    end
  end
  if pending_restore then
    vim.schedule(pending_restore)
    pending_restore = nil
  end
  if not ok then
    warn_failed(err)
  end
end

---Re-open the current session's saved views. Direct callers bypass
---SessionLoadPost cleanup, so unlist stale LOCALs here as well.
function M.restore()
  if restore_in_progress or not enabled() then
    return
  end
  local entries, created_paths = read_sidecar()
  if entries then
    local current = load_guard()
    unlist_stale_locals(created_paths or {})
    replay(entries, current)
  end
end

---Record the args used to create `view` so they can be re-invoked on
---session restore. Called from `lua/diffview/init.lua` entry points.
---@param view any
---@param kind "diffview_open"|"file_history"
---@param args string[]
---@param range? integer[]
---@param literal_cpath? string
function M.record_view(view, kind, args, range, literal_cpath)
  if not view then
    return
  end
  view._session_record = {
    kind = kind,
    args = vim.deepcopy(args or {}),
    literal_cpath = literal_cpath,
    range = range and vim.deepcopy(range) or nil,
  }
end

---Register session autocmds. The save path uses both `VimLeave` and
---`SessionWritePost`; either alone is incomplete (see comments inside).
function M.setup()
  local group = api.nvim_create_augroup("diffview_session", { clear = true })

  -- Keep the sidecar paired with the last :mksession, even if the user
  -- later opens or closes reviews. ExitPre precedes session managers'
  -- VimLeavePre handlers. Scripted exits can skip ExitPre, so remember
  -- explicit writes and loads as well.
  local function session_stamp()
    local path = vim.v.this_session
    local stat = path ~= "" and vim.uv.fs_stat(path)
    if stat then
      return { path, stat.ino, stat.size, stat.mtime }
    end
  end

  local observed = session_stamp()
  local function remember_session()
    observed = session_stamp()
  end

  api.nvim_create_autocmd("ExitPre", { group = group, callback = remember_session })

  api.nvim_create_autocmd("SessionLoadPost", {
    group = group,
    -- Defer past the autocmd context: deleting the cursor's buffer
    -- inside the autocmd hits `E814` (would leave only the autocmd
    -- window). The next tick drops into `[No Name]` instead.
    callback = function()
      remember_session()
      -- A session script can emit SessionLoadPost for multiple buffers.
      generation = generation + 1
      local current = load_guard()
      vim.schedule(function()
        if not current() then
          return
        end
        local entries, created_paths = read_sidecar()
        cleanup(created_paths, entries)
        -- Let TabClosed/WinClosed run before opening views. Use the
        -- same sidecar as cleanup, even if another writer replaces it.
        if entries then
          vim.schedule(function()
            replay(entries, current)
          end)
        end
      end)
    end,
  })

  -- Session managers run `:mksession` from `VimLeavePre`, and nested
  -- `SessionWritePost` events are suppressed unless the parent was
  -- registered `nested = true` -- so we can't rely on it. `VimLeave`
  -- fires after every `VimLeavePre`, by which point `v:this_session`
  -- is set.
  --
  -- TODO: when Neovim ports Vim 9.1's `SessionWritePre`
  -- (neovim/neovim#39004, neovim/neovim#22814), switch to it and embed
  -- the payload in a `g:` variable so it rides inside the session file.
  api.nvim_create_autocmd("VimLeave", {
    group = group,
    callback = function()
      local current = session_stamp()
      if current and not vim.deep_equal(current, observed) then
        M.save()
      end
    end,
  })

  -- Catch interactive `:mksession` outside any session-manager exit hook.
  if vim.fn.exists("##SessionWritePost") ~= 0 then
    api.nvim_create_autocmd("SessionWritePost", {
      group = group,
      callback = function()
        remember_session()
        M.save()
      end,
    })
  end
end

return M
