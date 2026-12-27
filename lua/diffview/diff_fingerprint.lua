local async = require("diffview.async")
local lazy = require("diffview.lazy")

local File = lazy.access("diffview.vcs.file", "File") ---@type vcs.File|LazyModule
local Job = lazy.access("diffview.job", "Job") ---@type diffview.Job|LazyModule
local RevType = lazy.access("diffview.vcs.rev", "RevType") ---@type RevType|LazyModule
local utils = lazy.require("diffview.utils") ---@module "diffview.utils"

local api = vim.api
local await = async.await

---Identifying the changes a file entry shows, so that a later refresh can tell
---whether they are still the same ones.
---
---Only the changed lines are hashed, without line numbers or context. A rebase
---that merely moves a file's changes therefore keeps its fingerprint.
local M = {}

---Content larger than this is not compared, as reading and diffing it blocks.
M.MAX_BYTES = 5 * 1024 * 1024

---Stands for changes that were replaced before they could be read. No other
---fingerprint equals it.
M.REPLACED = "replaced"

---@class diffview.DiffFingerprint.Side
---@field path string
---@field absolute_path string
---@field rev Rev
---@field text? string # Content captured from a buffer rather than read later.
---@field large? boolean # The buffer to capture is over `MAX_BYTES`.
---@field unreadable? boolean # How the buffer to capture would be written is not known.
---@field token? string # Identifies the content that was marked. See `side_token`.
---@field blob_hash? string # Same, for the content of an index side.

---@class diffview.DiffFingerprint.Request
---@field old? diffview.DiffFingerprint.Side # `nil` when the old side has no content.
---@field new? diffview.DiffFingerprint.Side # `nil` when the new side has no content.

---@class diffview.DiffFingerprint.Memo
---@field token string
---@field fingerprint? string # `nil` when the content is too large to compare.

---@param path string
---@return uv.aliases.fs_stat_table?
local function lstat(path)
  return (vim.uv.fs_lstat(path))
end

---@alias diffview.DiffFingerprint.Unmodified "ignore"|"displayed"|"loaded" # Which unmodified buffers to take content from.

---Whether to take content from `bufnr` rather than from where it was loaded.
---@param bufnr integer?
---@param unmodified diffview.DiffFingerprint.Unmodified
---@return boolean
local function is_buffer_used(bufnr, unmodified)
  if not (bufnr and api.nvim_buf_is_valid(bufnr) and api.nvim_buf_is_loaded(bufnr)) then
    return false
  end
  return vim.bo[bufnr].modified
    or unmodified == "loaded"
    or (unmodified == "displayed" and #utils.win_find_buf(bufnr) > 0)
end

---The bytes that writing `bufnr` would store.
---@param bufnr integer
---@return string? text
---@return boolean? large # The buffer is over `MAX_BYTES`, so was not read.
---@return boolean? unknown # How writing would encode the buffer is not known.
local function buffer_text(bufnr)
  local bo = vim.bo[bufnr]
  if api.nvim_buf_get_offset(bufnr, api.nvim_buf_line_count(bufnr)) > M.MAX_BYTES then
    return nil, true
  end
  local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
  -- No lines and one empty line look alike.
  if #lines == 1 and lines[1] == "" then
    local bytes = api.nvim_buf_call(bufnr, function()
      return vim.fn.wordcount().bytes
    end)
    if bytes == 0 then
      return ""
    end
  end
  local fenc = bo.fileencoding
  local nl = not bo.binary and ({ dos = "\r\n", mac = "\r" })[bo.fileformat] or "\n"
  -- Writing a modified buffer may add the final newline that was missing.
  local eol = bo.endofline or (bo.modified and bo.fixendofline and not bo.binary)
  -- Only Unicode encodings take a byte order mark.
  local bom = bo.bomb and not bo.binary and (fenc == "" or fenc:match("^u[ct][sf]%-"))
  local text = (bom and "\239\187\191" or "") .. table.concat(lines, nl) .. (eol and nl or "")
  if fenc == "" or fenc == "utf-8" then
    return text
  end
  local converted = vim.iconv(text, "utf-8", fenc)
  if not converted or (converted == "" and text ~= "") then
    return nil, nil, true
  end
  return converted
end

---@param side diffview.DiffFingerprint.Side
---@param bufnr integer
local function take_buffer_text(side, bufnr)
  local text, large, unknown = buffer_text(bufnr)
  side.text, side.large, side.unreadable = text, large, unknown
end

---Take what the user may have changed or seen in a buffer into account.
---@param file FileEntry
---@param side diffview.DiffFingerprint.Side
---@param unmodified diffview.DiffFingerprint.Unmodified
local function add_buffer_content(file, side, unmodified)
  if side.rev.type == RevType.LOCAL then
    local bufnr = utils.find_file_buffer(side.absolute_path)
    local stat = lstat(side.absolute_path)
    -- A buffer shows a symlink's target, whereas the diff is of the link.
    if is_buffer_used(bufnr, unmodified) and not (stat and stat.type == "link") then
      take_buffer_text(side, bufnr --[[@as integer ]])
    elseif unmodified == "loaded" then
      for _, f in ipairs(file.layout:files()) do
        if f.shown_empty and f:is_valid() and f.absolute_path == side.absolute_path then
          side.text = ""
        end
      end
    end
  elseif side.rev.type == RevType.STAGE and side.rev.stage == 0 then
    local toplevel = file.adapter.ctx.toplevel
    local bufnr = utils.tbl_access(File.index_bufmap, { toplevel, side.path }) ---@type integer?
    if not is_buffer_used(bufnr, unmodified) then
      return
    end
    if vim.bo[bufnr].modified then
      take_buffer_text(side, bufnr --[[@as integer ]])
      return
    end
    -- The buffer does not tell whether the blob has a final newline.
    for _, f in ipairs(file.layout:files()) do
      if f.bufnr == bufnr then
        side.blob_hash = f.blob_hash
      end
    end
  end
end

---A cheap token which changes whenever the side's content may have.
---@param adapter VCSAdapter
---@param side diffview.DiffFingerprint.Side?
---@return string? # `nil` when the content has to be read to know.
local function side_token(adapter, side)
  if not side then
    return "none"
  end
  if side.text or side.large or side.unreadable then
    return nil
  end
  if side.rev.type == RevType.COMMIT then
    -- Some adapters keep a symbolic name here, e.g., Perforce's `#head`.
    if not (#side.rev.commit >= 40 and side.rev.commit:match("^%x+$")) then
      return nil
    end
    return ("commit:%s:%s"):format(side.rev.commit, side.path)
  end
  local path = side.absolute_path
  if side.rev.type == RevType.STAGE then
    -- `git` then reads an index other than the one below.
    if vim.env.GIT_INDEX_FILE then
      return nil
    end
    path = utils.path:join(adapter.ctx.dir, "index")
  end
  local stat = lstat(path)
  return stat
    and ("%s:%d:%d:%d.%d:%d.%d:%s"):format(
      tostring(side.rev),
      stat.ino,
      stat.size,
      stat.ctime.sec,
      stat.ctime.nsec,
      stat.mtime.sec,
      stat.mtime.nsec,
      side.path
    )
end

---@class diffview.DiffFingerprint.RequestOpts
---@field unmodified? diffview.DiffFingerprint.Unmodified # Content always comes from a modified buffer. Defaults to `"ignore"`.
---@field marking? boolean # Compute `REPLACED` if the content changes before it is read.

---Describe what to fingerprint. The entry may be destroyed before the result is
---computed, so everything needed from it is copied here.
---@param file FileEntry
---@param opts? diffview.DiffFingerprint.RequestOpts
---@return diffview.DiffFingerprint.Request? # `nil` when the entry has no VCS content to read.
function M.request(file, opts)
  local revs = file.revs
  if not (revs and revs.b) then
    return nil
  end
  for _, f in ipairs(file.layout:owned_files()) do
    if f.get_data then
      return nil
    end
  end
  local unmodified = opts and opts.unmodified or "ignore"

  ---@param rev Rev
  ---@param path string
  ---@return diffview.DiffFingerprint.Side
  local function side(rev, path)
    ---@type diffview.DiffFingerprint.Side
    local s = {
      path = path,
      absolute_path = utils.path:absolute(path, file.adapter.ctx.toplevel),
      rev = rev,
    }
    add_buffer_content(file, s, unmodified)
    if opts and opts.marking then
      s.token = side_token(file.adapter, s)
      -- Unlike the token, not altered by changes to other paths in the index.
      if
        rev.type == RevType.STAGE
        and rev.stage == 0
        and not (s.text or s.large or s.unreadable or s.blob_hash)
      then
        s.blob_hash = file.adapter:file_blob_hash(path)
      end
    end
    return s
  end

  local request = {}
  -- A conflicted file has no single old side.
  if file.kind ~= "conflicting" and file.status ~= "A" and file.status ~= "?" then
    if not revs.a then
      return nil
    end
    request.old = side(revs.a, file.oldpath or file.path)
  end
  -- Mercurial lists removed files as "R" and missing ones as "!".
  local deleted = file.status == "D"
    or file.status == "!"
    or (file.status == "R" and not file.oldpath)
  if not deleted then
    request.new = side(revs.b, file.path)
  end

  for _, s in pairs(request) do
    if s.rev.type == RevType.CUSTOM then
      return nil
    end
  end
  return request
end

---@param adapter VCSAdapter
---@param side diffview.DiffFingerprint.Side?
---@param callback fun(text: string?, large: boolean?) # `text` is `nil` when the content is over `MAX_BYTES`, or unreadable.
local read_side = async.wrap(function(adapter, side, callback)
  if not side then
    callback("")
    return
  end
  if side.text or side.unreadable then
    callback(side.text)
    return
  end

  if side.rev.type == RevType.LOCAL then
    local stat = lstat(side.absolute_path)
    if stat and stat.type == "link" then
      callback((vim.uv.fs_readlink(side.absolute_path)))
      return
    end
    -- Opening a named pipe would block.
    if not (stat and stat.type == "file") then
      callback(nil)
      return
    end
    if stat.size > M.MAX_BYTES then
      callback(nil, true)
      return
    end
    local fd = io.open(side.absolute_path, "rb")
    if not fd then
      callback(nil)
      return
    end
    -- The file may have grown since it was checked. `nil` without an error is
    -- the end of an empty file.
    local data, err = fd:read(M.MAX_BYTES + 1)
    fd:close()
    if data and #data > M.MAX_BYTES then
      callback(nil, true)
      return
    end
    callback(data or (not err and "" or nil))
    return
  end

  -- `VCSAdapter:show` reports an empty file as a failure, whereas here a file
  -- that starts out empty must still be told apart from an unreadable one.
  local job = Job({
    command = adapter:bin(),
    args = adapter:get_show_args(side.path, side.rev),
    cwd = adapter.ctx.toplevel,
    log_opt = { label = "diff_fingerprint" },
  })
  -- `job.stdout` does not tell whether there was a final newline.
  local chunks, size, killed = {}, 0, false
  ---@diagnostic disable: invisible
  local reader = job.buffered_reader
  job.buffered_reader = function(self, pipe, out, on_eof, err, data)
    -- This also reads stderr.
    if pipe ~= self.p_out then
      reader(self, pipe, out, on_eof, err, data)
      return
    end
    size = size + (data and #data or 0)
    if size > M.MAX_BYTES then
      if not killed then
        killed = true
        -- Exit code 0, as this is not worth logging as an error.
        self:kill(0)
      end
      -- Only the end of the stream still matters.
      data = data and ""
    end
    chunks[#chunks + 1] = data
    reader(self, pipe, out, on_eof, err, data)
  end
  ---@diagnostic enable: invisible
  local ok = await(job)
  await(async.scheduler())
  if size > M.MAX_BYTES then
    callback(nil, true)
    return
  end
  callback(ok and job.code == 0 and table.concat(chunks) or nil)
end)

---@param text string
---@return string[] # The last line is marked if it lacks a newline.
local function split(text)
  local lines = vim.split(text, "\n", { plain = true })
  if lines[#lines] == "" then
    lines[#lines] = nil
  else
    lines[#lines] = lines[#lines] .. "\n\\"
  end
  return lines
end

---@param old string
---@param new string
---@return string?
function M.hash(old, new)
  -- A checkout may convert line endings.
  old, new = old:gsub("\r\n", "\n"), new:gsub("\r\n", "\n")
  ---@diagnostic disable-next-line: deprecated
  local ok, hunks = pcall(vim.diff, old, new, { result_type = "indices" })
  if not (ok and type(hunks) == "table") then
    return nil
  end

  local old_lines, new_lines = split(old), split(new)
  -- Kept apart, as context added between two changes splits their hunk.
  local removed, added = {}, {}
  for _, hunk in ipairs(hunks) do
    for i = hunk[1], hunk[1] + hunk[2] - 1 do
      removed[#removed + 1] = "-" .. old_lines[i]
    end
    for i = hunk[3], hunk[3] + hunk[4] - 1 do
      added[#added + 1] = "+" .. new_lines[i]
    end
  end
  return vim.fn.sha256(table.concat(vim.list_extend(removed, added), "\n"))
end

---@param side diffview.DiffFingerprint.Side?
---@return boolean
local function is_large_file(side)
  if not side or side.text then
    return false
  end
  if side.large then
    return true
  end
  if side.rev.type ~= RevType.LOCAL then
    return false
  end
  local stat = lstat(side.absolute_path)
  return stat ~= nil and stat.size > M.MAX_BYTES
end

---Whether the content of a marked side is no longer what it was when marked.
---@param adapter VCSAdapter
---@param side diffview.DiffFingerprint.Side?
---@return boolean
local function is_replaced(adapter, side)
  if not side then
    return false
  end
  -- More precise than the token, which any change to the index alters.
  if side.blob_hash then
    return adapter:file_blob_hash(side.path) ~= side.blob_hash
  end
  return side.token ~= nil and side_token(adapter, side) ~= side.token
end

---Compute the fingerprint for `request`. Calls back with `nil` when either side
---could not be read, or is too large.
---@param adapter VCSAdapter
---@param request diffview.DiffFingerprint.Request
---@param memo diffview.DiffFingerprint.Memo? # The previous result for the same entry.
---@param callback fun(fingerprint: string?, memo: diffview.DiffFingerprint.Memo?)
M.compute = async.wrap(function(adapter, request, memo, callback)
  -- Taken before reading, so a write that lands in between is noticed later.
  local old_token, new_token = side_token(adapter, request.old), side_token(adapter, request.new)
  local token = old_token and new_token and (old_token .. "\n" .. new_token)
  if token and memo and memo.token == token then
    callback(memo.fingerprint, memo)
    return
  end

  if is_large_file(request.old) or is_large_file(request.new) then
    callback(nil)
    return
  end

  local old, new, large
  old, large = await(read_side(adapter, request.old))
  if old then
    new, large = await(read_side(adapter, request.new))
  end
  if is_replaced(adapter, request.old) or is_replaced(adapter, request.new) then
    callback(M.REPLACED)
    return
  end
  local fingerprint = old and new and M.hash(old, new) or nil
  callback(
    fingerprint,
    token and (fingerprint or large) and { token = token, fingerprint = fingerprint } or nil
  )
end, 4)

return M
