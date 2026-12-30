local AsyncListStream = require("diffview.stream").AsyncListStream
local Commit = require("diffview.vcs.adapters.jj.commit").JjCommit
local Diff2Hor = require("diffview.scene.layouts.diff_2_hor").Diff2Hor
local FileEntry = require("diffview.scene.file_entry").FileEntry
local FlagOption = require("diffview.vcs.flag_option").FlagOption
local Job = require("diffview.job").Job
local JjRev = require("diffview.vcs.adapters.jj.rev").JjRev
local JobStatus = require("diffview.vcs.utils").JobStatus
local LogEntry = require("diffview.vcs.log_entry").LogEntry
local MultiJob = require("diffview.multi_job").MultiJob
local RevType = require("diffview.vcs.rev").RevType
local VCSAdapter = require("diffview.vcs.adapter").VCSAdapter
local arg_parser = require("diffview.arg_parser")
local async = require("diffview.async")
local config = require("diffview.config")
local lazy = require("diffview.lazy")
local oop = require("diffview.oop")
local utils = require("diffview.utils")
local vcs_utils = require("diffview.vcs.utils")

local await = async.await
local fmt = string.format
local logger = DiffviewGlobal.logger
local pl = lazy.access(utils, "path") --[[@as PathLib ]]
local uv = vim.uv

local M = {}

---@class JjAdapter : VCSAdapter
---@operator call : JjAdapter
---@field _merge_context_cache? JjAdapter.MergeContextData # Set by `tracked_files` when it detects a working-copy conflict; read by `get_merge_context`.
local JjAdapter = oop.create_class("JjAdapter", VCSAdapter)

JjAdapter.Rev = JjRev
JjAdapter.config_key = "jj"
JjAdapter.bootstrap = {
  done = false,
  ok = false,
  version = {},
}

function JjAdapter.run_bootstrap()
  local jj_cmd = config.get_config().jj_cmd
  local bs = JjAdapter.bootstrap
  local err = VCSAdapter.bootstrap_preamble(bs, jj_cmd, "JjAdapter", "jj_cmd")
  if not err then
    return
  end

  local out = utils.job(utils.flatten({ jj_cmd, "--version" }))
  bs.version_string = out[1] and out[1]:match("jj (%S+)") or nil

  if not bs.version_string then
    return err("Could not get Jujutsu version!")
  end

  bs.ok = true
end

---@param path_args string[] # Raw path args
---@param cpath string? # Cwd path given by the `-C` flag option
---@return string[] path_args # Resolved path args
---@return string[] top_indicators # Top-level indicators
function JjAdapter.get_repo_paths(path_args, cpath)
  return VCSAdapter.build_top_indicators(path_args, cpath)
end

---@param path string
---@return string?
local function get_toplevel(path)
  local out, code = utils.job(utils.flatten({ config.get_config().jj_cmd, { "root" } }), path)
  if code ~= 0 then
    return nil
  end
  return out[1] and vim.trim(out[1])
end

---Find the root of the repository that directly contains `path`. The root is
---the nearest directory, starting at `path` itself, that has `.jj` or `.git`.
---@param path string
---@return string? root
local function nearest_repo_root(path)
  local dir = pl:is_dir(path) and path or pl:parent(path)
  -- `jj root` runs in the resolved directory, so resolve symlinks first.
  dir = dir and (pl:realpath(dir) or dir)

  while dir do
    if uv.fs_stat(pl:join(dir, ".jj")) or uv.fs_stat(pl:join(dir, ".git")) then
      return dir
    end
    -- The parent of the filesystem root is the root itself.
    local parent = pl:parent(dir)
    dir = parent ~= dir and parent or nil
  end
end

---@param top_indicators string[]
---@return string? err
---@return string toplevel
function JjAdapter.find_toplevel(top_indicators)
  -- `jj root` searches every ancestor for `.jj`. From a Git worktree, or from
  -- a Git repository inside a Jujutsu repository, it reports the outer
  -- repository, which does not track the files of the inner one. Decline when
  -- the first indicator that is in a repository is in one without `.jj`, so
  -- that the Git adapter takes it. A colocated repository has both `.jj` and
  -- `.git` and stays eligible.
  for _, indicator in ipairs(top_indicators) do
    local root = nearest_repo_root(indicator)
    if root then
      if not uv.fs_stat(pl:join(root, ".jj")) then
        local rel_path = pl:relative(root, ".")
        local quoted = utils.str_quote(rel_path == "" and "." or rel_path)
        return "Path is in a repo that Jujutsu does not manage: " .. quoted, ""
      end
      break
    end
  end

  return VCSAdapter.find_toplevel_with(top_indicators, get_toplevel, "Jujutsu")
end

---@param toplevel string
---@param path_args string[]
---@param cpath string?
---@return string? err
---@return JjAdapter
function JjAdapter.create(toplevel, path_args, cpath)
  local err
  local adapter = JjAdapter({
    toplevel = toplevel,
    path_args = path_args,
    cpath = cpath,
  })

  if not adapter.ctx.toplevel then
    err = "Could not find the top-level of the repository!"
  elseif not pl:is_dir(adapter.ctx.toplevel) then
    err = "The top-level is not a readable directory: " .. adapter.ctx.toplevel
  end

  if not adapter.ctx.dir then
    err = "Could not find the Jujutsu directory!"
  elseif not pl:is_dir(adapter.ctx.dir) then
    err = "The Jujutsu directory is not readable: " .. adapter.ctx.dir
  end

  return err, adapter
end

---@param opt vcs.adapter.VCSAdapter.Opt
function JjAdapter:init(opt)
  opt = opt or {}
  self:super(opt)

  self.ctx = {
    toplevel = opt.toplevel,
    dir = self:get_dir(opt.toplevel),
    path_args = opt.path_args or {},
  }

  self:init_completion()
end

---@return string[]
function JjAdapter:get_command()
  return config.get_config().jj_cmd
end

---Escape a path as a jj fileset string literal: double-quoted, with `\` and
---`"` backslash-escaped to satisfy jj's string-literal grammar. Quoting stops
---jj from reading the fileset parser's metacharacters (`(`, `)`, `|`, `&`,
---`~`, whitespace) in a real path (e.g., a Svelte route group like `(group)`)
---as operators. The returned string still carries jj's default `cwd` pattern
---kind, which matches the path and its descendants and leaves glob symbols
---(`*`, `?`, `[`, `]`) active; callers needing an exact single file must use
---`fileset_exact` instead.
---@param path string
---@return string
local function fileset_string(path)
  return '"' .. path:gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'
end

---Build an exact-file jj fileset pattern for `path`. The `file:` (a.k.a.
---`cwd-file:`) kind matches exactly one file relative to cwd, with no prefix
---or glob expansion, so a path containing parser metacharacters (`(`, `|`,
---...) or glob symbols (`*`, `?`, `[`, `]`) resolves to that one file rather
---than erroring or matching siblings. Used for single-file operations
---(`show`, `restore`) where `path` is a concrete tracked file.
---@param path string
---@return string
local function fileset_exact(path)
  return "file:" .. fileset_string(path)
end

---Build a literal `cwd:` jj fileset pattern for `path`. Like the default
---pattern kind, `cwd:` matches the path and its descendants, but it does not
---treat glob symbols (`*`, `?`, `[`, `]`) as wildcards, so a real file or
---directory whose name contains them (e.g. a SvelteKit route `[id]`) resolves
---to itself rather than globbing a sibling. Used for a file-history path
---argument that names an existing path on disk.
---@param path string
---@return string
local function fileset_cwd(path)
  return "cwd:" .. fileset_string(path)
end

-- jj's glob metacharacters (`*`, `?`, `[`, `]`). Their presence in a bare path
-- marks it as a potential glob rather than a plain literal.
local GLOB_METACHARS = "[*?%[%]]"

---Whether `p` contains a jj glob metacharacter (`*`, `?`, `[`, `]`).
---@param p string
---@return boolean
local function has_glob_metachar(p)
  return p:match(GLOB_METACHARS) ~= nil
end

-- The fileset pattern kinds jj recognises before a `:` (see `jj help -k
-- filesets`). A leading `<kind>:` marks an intentional fileset expression
-- rather than a literal path. Glob kinds also accept a case-insensitive `-i`
-- suffix, which is stripped before the lookup.
local JJ_PATTERN_KINDS = {
  cwd = true,
  root = true,
  file = true,
  ["cwd-file"] = true,
  ["root-file"] = true,
  glob = true,
  ["cwd-glob"] = true,
  ["root-glob"] = true,
  ["prefix-glob"] = true,
  ["cwd-prefix-glob"] = true,
  ["root-prefix-glob"] = true,
}

---The jj fileset kind named by `p`'s `<kind>:` prefix, or nil when `p` has no
---recognised kind prefix. Only jj's real kinds count, so an unknown `<word>:`
---(a literal filename with a colon, or a user-defined fileset alias) returns
---nil.
---@param p string
---@return string?
local function fileset_kind_prefix(p)
  local kind = p:match("^([%w-]+):")
  if not kind then
    return nil
  end
  -- Strip the optional case-insensitive `-i` suffix before the lookup.
  local base_kind = kind:gsub("%-i$", "")
  return JJ_PATTERN_KINDS[base_kind] and kind or nil
end

---Detect a non-literal jj pathspec: one carrying a known fileset kind prefix
---(`glob:`, `root:`, `file:`, ...) or a bare glob (`*.lua`). The per-path
---canonicalise in `compute_fh_scope_args` can't resolve either, and
---`quote_path_args` hands them to jj untouched so intentional filesets keep
---working. Only jj's recognised kinds count: an unknown `<word>:` prefix is
---treated as literal, so a real filename that merely contains a colon (e.g.
---`foo:bar.txt`, legal on Unix) gets quoted rather than parsed by jj as an
---invalid pattern kind. A user-defined fileset alias (also `<word>:`) is
---likewise treated as literal, which is the safe default for a path argument.
---@param p string
---@return boolean
local function is_non_literal_pathspec(p)
  if p == "." or p == "" then
    return false
  end
  if fileset_kind_prefix(p) then
    return true
  end
  if has_glob_metachar(p) then
    return true
  end
  return false
end

-- jj fileset parser operators (`(`, `)`, `|`, `&`, `~`) and whitespace, which
-- make a bare, unquoted path fail to parse as a fileset expression.
local FILESET_OPERATORS = "[()|&~%s]"

---True when diffview would hand `p` to jj as a bare fileset -- it carries a glob
---metacharacter (`*`, `?`, `[`, `]`) but no explicit kind prefix, so
---`quote_path_args` leaves it unquoted -- yet it also contains a fileset
---operator that jj rejects. Such an argument is almost always a literal
---filename (e.g. the SvelteKit route `src/routes/(app)/[id]/page.svelte`) that
---needs an explicit `file:` pattern. Used only to phrase a clearer error once
---jj has actually reported a fileset parse failure, so a valid bare fileset
---such as `(*.lua | *.md)` -- which matches this shape but parses fine -- is
---never wrongly flagged.
---@param p string
---@return boolean
local function is_ambiguous_literal_path(p)
  if fileset_kind_prefix(p) then
    return false
  end
  return has_glob_metachar(p) and p:match(FILESET_OPERATORS) ~= nil
end

---Whether `p` resolves to an existing file or directory. A relative `p` is
---resolved against `toplevel`, the workspace root jj runs the history commands
---in, so the probe predicts how jj itself will resolve the path.
---@param p string
---@param toplevel string
---@return boolean
local function path_exists(p, toplevel)
  return uv.fs_stat(pl:absolute(p, toplevel)) ~= nil
end

---Quote each literal path in `path_args` as a fileset string literal (see
---`fileset_string`) so jj matches it verbatim. Non-literal pathspecs
---(`glob:*.lua`, `root:foo`) and the `.`/empty sentinels are left untouched so
---intentional fileset expressions keep working. Applied at every boundary
---where user-supplied or derived paths are handed to a jj command after `--`,
---since jj parses those arguments as filesets.
---
---A glob metacharacter (`*`, `?`, `[`, `]`) usually marks an intentional glob,
---but it is also legal in a real filename (e.g. a SvelteKit route
---`(app)/[id]`). When `toplevel` is given and the path names something on disk,
---it is matched literally with the non-globbing `cwd:` kind; otherwise it is
---left as a glob. Without `toplevel` (callers that can't probe the filesystem),
---a glob-character path stays a glob.
---@param path_args string[]
---@param toplevel? string
---@return string[]
local function quote_path_args(path_args, toplevel)
  return vim.tbl_map(function(p)
    if p == "" or p == "." or fileset_kind_prefix(p) then
      return p
    end
    if has_glob_metachar(p) then
      if toplevel and path_exists(p, toplevel) then
        return fileset_cwd(p)
      end
      return p
    end
    return fileset_string(p)
  end, path_args) --[[@as string[] ]]
end

---List the files matching `path_args` at the working-copy revision (`@`). The
---path args are quoted (see `quote_path_args`) so fileset metacharacters in a
---literal path don't get parsed as operators. The scope helpers below use this
---to count matches and to canonicalise a pathspec to its concrete
---workspace-relative file(s).
---@param path_args string[]
---@return string[] # Workspace-relative paths, one per line
function JjAdapter:list_files_at_head(path_args)
  local out = self:exec_sync(
    utils.vec_join("file", "list", "-r", "@", "--", quote_path_args(path_args, self.ctx.toplevel)),
    { cwd = self.ctx.toplevel, silent = true }
  )
  return out or {}
end

---@param path string
---@param rev Rev?
---@return string[]
function JjAdapter:get_show_args(path, rev)
  return utils.vec_join(
    self:args(),
    "file",
    "show",
    "-r",
    rev and rev:object_name() or "@",
    "--",
    fileset_exact(path)
  )
end

---@param args string[]
---@param paths? string[] # Optional file paths to filter the log by.
---@return string[]
function JjAdapter:get_log_args(args, paths)
  -- `jj log` treats positional arguments as filesets, so non-flag args (the
  -- revsets `JjRev.to_range` produces) need to go through `-r`. Flags pass
  -- through unchanged. `self:args()` carries any user-configured global
  -- flags (e.g., `--repository`) ahead of the subcommand, matching how
  -- `get_show_args` builds its invocation. `--no-graph` drops the graph
  -- glyphs: they add no signal in the `CommitLogPanel` (whose buffer is
  -- `filetype=git` and can't highlight them) and just prefix every line
  -- with `○`/`│`/`~`. `paths` (if given) are passed through
  -- `quote_path_args` so literal filenames with fileset metacharacters
  -- (`*`, `~`, `:`, whitespace, ...) match themselves instead of getting
  -- interpreted as fileset expressions. The `--` separator before them
  -- matches `list_files_at_head` / `file_history_dry_run`.
  local out = utils.vec_join(self:args(), "log", "--no-graph")
  for _, arg in ipairs(args) do
    if vim.startswith(arg, "-") then
      utils.vec_push(out, arg)
    else
      utils.vec_push(out, "-r", arg)
    end
  end
  if paths and #paths > 0 then
    utils.vec_push(out, "--")
    utils.vec_extend(out, quote_path_args(paths, self.ctx.toplevel))
  end
  return out
end

---@param path string
---@return string?
function JjAdapter:get_dir(path)
  local root = get_toplevel(path)
  if not root then
    return nil
  end

  local jj_dir = pl:join(root, ".jj")
  if pl:is_dir(jj_dir) then
    return jj_dir
  end

  return root
end

---@return table<string, boolean>
function JjAdapter:get_bookmark_map()
  if self._bookmark_map then
    return self._bookmark_map
  end

  local out, code = self:exec_sync(
    { "bookmark", "list", "-a", "-T", [[name ++ "\n"]] },
    { cwd = self.ctx.toplevel, silent = true }
  )

  local map = {}
  if code == 0 then
    for _, line in ipairs(out) do
      local name = vim.trim(line)
      if name ~= "" then
        map[name] = true
      end
    end
  end

  self._bookmark_map = map
  return map
end

---@param name string
---@return boolean
function JjAdapter:has_bookmark(name)
  return self:get_bookmark_map()[name] == true
end

---@param rev_arg string
---@return string
function JjAdapter:normalize_rev_arg(rev_arg)
  -- Special-case fallback for repositories that use 'master' instead of 'main'.
  if rev_arg == "main" and not self:has_bookmark("main") and self:has_bookmark("master") then
    return "master"
  end

  return rev_arg
end

---@param rev_arg string
---@return string?
function JjAdapter:resolve_rev_arg(rev_arg)
  rev_arg = self:normalize_rev_arg(rev_arg)

  local out, code, stderr = self:exec_sync({ "show", "-T", "commit_id", rev_arg, "--no-patch" }, {
    cwd = self.ctx.toplevel,
    retry = 2,
    fail_on_empty = true,
    log_opt = { label = "JjAdapter:resolve_rev_arg()" },
  })

  if code ~= 0 or not out[1] then
    utils.err(
      utils.vec_join(
        fmt("Failed to parse rev %s!", utils.str_quote(rev_arg)),
        "Jujutsu output: ",
        stderr
      )
    )
    return
  end

  return vim.trim(out[1])
end

---@return JjRev?
function JjAdapter:head_rev()
  local head_hash = self:resolve_rev_arg("@")
  if not head_hash then
    return
  end

  return JjRev(RevType.COMMIT, head_hash, true)
end

---@param rev_arg string
---@return JjRev? left
---@return JjRev? right
function JjAdapter:symmetric_diff_revs(rev_arg)
  local r1 = self:normalize_rev_arg(rev_arg:match("(.+)%.%.%.") or "@")
  local r2 = self:normalize_rev_arg(rev_arg:match("%.%.%.(.+)") or "@")

  local h1 = self:resolve_rev_arg(r1)
  local h2 = self:resolve_rev_arg(r2)

  if not (h1 and h2) then
    return
  end

  -- Resolve a single fork-point commit with JJ revsets. This mirrors
  -- merge-base style behavior, but works in pure JJ repositories as well.
  local revset = fmt('latest(fork_point(commit_id("%s") | commit_id("%s")), 1)', h1, h2)
  local out, code, stderr = self:exec_sync(
    { "log", "-r", revset, "-T", [[commit_id ++ "\n"]], "--no-graph" },
    {
      cwd = self.ctx.toplevel,
      retry = 2,
      fail_on_empty = true,
      log_opt = { label = "JjAdapter:symmetric_diff_revs()" },
    }
  )

  if code ~= 0 or not out[1] then
    utils.err(
      utils.vec_join(
        fmt("Failed to compute merge-base for rev range %s!", utils.str_quote(rev_arg)),
        "Jujutsu output: ",
        stderr
      )
    )
    return
  end

  local left_hash = vim.trim(out[1])

  return JjRev(RevType.COMMIT, left_hash), JjRev(RevType.COMMIT, h2)
end

---@param rev_arg string
---@return boolean
function JjAdapter:is_rev_arg_range(rev_arg)
  if rev_arg:match("%.%.%.") then
    return true
  end

  if rev_arg:match("::") then
    return false
  end

  return rev_arg:match(".*%.%..*") ~= nil
end

---@param rev_arg string?
---@param opt table
---@return Rev? left
---@return Rev? right
function JjAdapter:parse_revs(rev_arg, opt)
  local left
  local right

  if not rev_arg then
    -- Wrap `@-` in `latest(...)` so a merge working copy (2+ parents) picks
    -- the most-recent parent instead of erroring on "resolved to more than
    -- one revision". Non-merge cases collapse back to `@-`.
    local parent_hash = self:resolve_rev_arg("latest(@-)") or self:resolve_rev_arg("root()")
    left = parent_hash and JjRev(RevType.COMMIT, parent_hash) or JjRev.new_null_tree()
    right = JjRev(RevType.LOCAL)
  elseif rev_arg:match("%.%.%.") then
    local r2 = self:normalize_rev_arg(rev_arg:match("%.%.%.(.+)") or "@")
    left, right = self:symmetric_diff_revs(rev_arg)
    if left and right and r2 == "@" then
      -- In JJ, '@' is the mutable working-copy commit. Keep the right side as
      -- LOCAL so refresh reflects latest filesystem content even when commit
      -- identifiers are stable across edits.
      right = JjRev(RevType.LOCAL)
    end
  elseif self:is_rev_arg_range(rev_arg) then
    local r1 = self:normalize_rev_arg(rev_arg:match("^(.-)%.%.") or "@")
    local r2 = self:normalize_rev_arg(rev_arg:match("%.%.(.-)$") or "@")

    if r1 == "" then
      r1 = "@"
    end
    if r2 == "" then
      r2 = "@"
    end

    local h1 = self:resolve_rev_arg(r1)
    local h2 = self:resolve_rev_arg(r2)

    if not (h1 and h2) then
      return
    end

    left = JjRev(RevType.COMMIT, h1)
    right = JjRev(RevType.COMMIT, h2)
  else
    local hash = self:resolve_rev_arg(self:normalize_rev_arg(rev_arg))
    if not hash then
      return
    end

    left = JjRev(RevType.COMMIT, hash)
    right = JjRev(RevType.LOCAL)
  end

  if opt.cached then
    utils.warn("The '--cached/--staged' option is not supported for Jujutsu. Ignoring.")
  end

  if opt.imply_local then
    utils.warn("The '--imply-local' option is not supported for Jujutsu. Ignoring.")
  end

  return left, right
end

---@param left Rev
---@param right Rev
---@return string|nil
function JjAdapter:single_change_subject(left, right)
  -- Preconditions: `left` is a resolved commit, `right` is either a resolved
  -- commit or LOCAL (which spells `@` on the CLI); reject the null-tree
  -- sentinel because `jj show` on it emits a template error.
  if not left.commit or right.commit == JjRev.NULL_TREE_SHA then
    return
  end
  local right_arg = right.commit or (right.type == RevType.LOCAL and "@")
  if not right_arg then
    return
  end

  -- Emit `parent_hash\ndescription`. `\n` is officially supported in jj
  -- template strings, and `description.first_line()` guarantees no embedded
  -- newlines, so the output splits cleanly across two lines. `self:args()`
  -- carries any user-configured global flags (e.g., `--repository`) ahead
  -- of the subcommand, matching how `get_show_args`/`get_log_args` build
  -- their invocations.
  local out, code = self:exec_sync(
    utils.vec_join(
      self:args(),
      "--ignore-working-copy",
      "show",
      "--no-patch",
      "-T",
      [[parents.first().commit_id() ++ "\n" ++ description.first_line()]],
      right_arg
    ),
    {
      cwd = self.ctx.toplevel,
      retry = 2,
      silent = true,
      log_opt = { label = "JjAdapter:single_change_subject()" },
    }
  )

  -- Explicit `not out` catches the bootstrap-fail path where `exec_sync`
  -- returns bare nils; we don't want to rely on `code ~= 0`'s short-circuit
  -- to shield the following `out[1]` index.
  if code ~= 0 or not out or not out[1] then
    return
  end

  local parent = vim.trim(out[1])
  if parent ~= left.commit then
    return
  end

  local subject = vim.trim(out[2] or "")
  if subject == "" then
    return
  end

  return subject
end

---Convert revs to the display-only label shown in the file panel.
---Unlike `rev_to_pretty_string`, the result need not be parseable as a rev.
---For a single-change range, use the change description; otherwise fall
---back to the caller's `rev_arg` or the default pretty string.
---@param rev_arg string?
---@param left Rev
---@param right Rev
---@return string|nil
function JjAdapter:rev_to_panel_name(rev_arg, left, right)
  local subject = self:single_change_subject(left, right)
  if subject then
    return subject
  end

  return rev_arg or self:rev_to_pretty_string(left, right)
end

---@param rev_arg string?
---@param left Rev
---@param right Rev
---@return Rev? new_left
---@return Rev? new_right
function JjAdapter:refresh_revs(rev_arg, left, right)
  -- Keep bookmark state current between refreshes.
  self._bookmark_map = nil

  local new_left, new_right = self:parse_revs(rev_arg, {})
  if not (new_left and new_right) then
    return nil, nil
  end

  if
    new_left.type == left.type
    and new_right.type == right.type
    and new_left:object_name() == left:object_name()
    and new_right:object_name() == right:object_name()
  then
    return nil, nil
  end

  return new_left, new_right
end

---Jj may rewrite working-copy files (its working copy is a commit) even
---when the LOCAL rev's `object_name()` looks unchanged, so the diff view's
---NOOP-keep path routes every LOCAL side through this hook to catch the
---rewrite via `checktime`. Overriding `force_entry_refresh_on_noop` to
---force a full entry rebuild would also work but tears down and re-loads
---the diff buffers, briefly attaching them to `diffview://null`.
---@param bufnr integer
function JjAdapter:on_local_buffer_reused(bufnr)
  local api = vim.api

  if not api.nvim_buf_is_loaded(bufnr) then
    vim.fn.bufload(bufnr)
  end

  if not vim.bo[bufnr].modified then
    pcall(vim.api.nvim_command, ("checktime %d"):format(bufnr))
  end
end

---@param left Rev
---@param right Rev
---@return string[]
function JjAdapter:rev_to_args(left, right)
  assert(
    not (left.type == RevType.LOCAL and right.type == RevType.LOCAL),
    "InvalidArgument :: Can't diff LOCAL against LOCAL!"
  )

  if left.type == RevType.COMMIT and right.type == RevType.COMMIT then
    return { "--from", left.commit, "--to", right.commit }
  elseif right.type == RevType.LOCAL and left.type == RevType.COMMIT then
    return { "--from", left.commit }
  elseif left.type == RevType.LOCAL and right.type == RevType.COMMIT then
    return { "--to", right.commit }
  end

  error(fmt("InvalidArgument :: Unsupported rev range: '%s..%s'!", left, right))
end

---@param argo ArgObject
---@return {left: Rev, right: Rev, options: DiffViewOptions}?
function JjAdapter:diffview_options(argo)
  local rev_arg = argo.args[1]

  local left, right = self:parse_revs(rev_arg, {
    cached = argo:get_flag({ "cached", "staged" }),
    imply_local = argo:get_flag("imply-local"),
  })

  if not (left and right) then
    return
  end

  logger:fmt_debug("Parsed revs: left = %s, right = %s", left, right)

  if argo:get_flag("rename-threshold") then
    utils.warn("The '--rename-threshold' option is not supported for Jujutsu. Ignoring.")
  end

  local options = {
    show_untracked = arg_parser.ambiguous_bool(
      argo:get_flag({ "u", "untracked-files" }, { plain = true }),
      nil,
      { "all", "normal", "true" },
      { "no", "false" }
    ),
    selected_file = argo:get_flag("selected-file", { no_empty = true, expand = true })
      or (vim.bo.buftype == "" and pl:vim_expand("%:p"))
      or nil,
  }

  return { left = left, right = right, options = options }
end

---@param path_args string[]?
---@param lflags? string[] # Ignored; jj has no `-L` line-trace mode.
---@diagnostic disable-next-line: unused-local
function JjAdapter:is_single_file(path_args, lflags)
  if path_args and self.ctx.toplevel then
    return #path_args == 1
      and not pl:is_dir(path_args[1])
      and #self:list_files_at_head(path_args) < 2
  end
  return true
end

---@override
---@param path_args string[]
---@param log_options JjLogOptions
---@return vcs.adapter.HistoryScope
function JjAdapter:history_scope(path_args, log_options) ---@diagnostic disable-line: unused-local
  -- jj has no `-L` line-trace mode (`file_history_options` rejects `range`),
  -- so the scope question reduces to "is this a single-file pathspec?".
  if not (path_args and #path_args == 1 and self.ctx.toplevel) then
    return { single_file = false }
  end
  if pl:is_dir(path_args[1]) then
    return { single_file = false }
  end
  -- See `GitAdapter:history_scope` for why we resolve through `jj file list`
  -- instead of using `path_args[1]` raw. We diverge from git on `#out == 0`:
  -- git uses `path = path_args[1]` as a `--follow` rename anchor, but jj has
  -- no `--follow` and callers consume `scope.path` as a literal post-filter
  -- against `f.target().path()`. Returning a non-canonical `path_args[1]`
  -- (`./foo.txt`, `glob:*`, ...) there would empty otherwise-valid history.
  local out = self:list_files_at_head(path_args)
  if #out == 1 then
    return { single_file = true, path = out[1] }
  end
  if #out == 0 then
    -- Still single-file (matches `is_single_file`'s `< 2`), but the path
    -- isn't tracked at `@` so we can't canonicalise it. Omit `path` and let
    -- callers fall back to `compute_fh_scope_args`, which handles both
    -- literal and non-literal shapes.
    return { single_file = true }
  end
  return { single_file = false }
end

---Resolve `path_args` to workspace-relative paths used by `parse_fh_data`'s
---`in_scope` post-filter. The per-path canonicalise handles literal paths
---(absolute or cwd-relative). Non-literal jj pathspecs (e.g. `glob:*.lua`)
---can't be canonicalised that way, so we ask jj to list the matching files
---at `@` and use that as the scope set. When jj returns nothing (a deleted
---path or a pathspec matching no current file), we drop the post-filter
---rather than silently emptying the history `jj log` already found.
---
---Literal paths are routed through `pl:absolute` then `pl:relative` so a
---`./foo.txt`, a bare `foo.txt` issued from a subdir of the workspace, and an
---absolute `/repo/foo.txt` all collapse to the same workspace-relative form
---that `f.target().path()` emits. Without that, the `in_scope` post-filter
---would reject every file and the history would come back empty.
---@param path_args string[]
---@return string[]
function JjAdapter:compute_fh_scope_args(path_args)
  local toplevel = self.ctx.toplevel
  for _, p in ipairs(path_args) do
    if is_non_literal_pathspec(p) then
      local out = self:list_files_at_head(path_args)
      return #out > 0 and out or {}
    end
  end
  return vim.tbl_map(function(p)
    if p == "." or p == "" then
      return p
    end
    return pl:relative(pl:absolute(p), toplevel)
  end, path_args) --[[@as string[] ]]
end

---@param range? { [1]: integer, [2]: integer }
---@param paths string[]
---@param argo ArgObject
---@return JjLogOptions?
function JjAdapter:file_history_options(range, paths, argo)
  if range then
    utils.err("Line ranges are not supported for jj!")
    return
  end

  if argo:get_flag("rename-threshold") then
    utils.warn("The '--rename-threshold' option is not supported for Jujutsu. Ignoring.")
  end

  local rel_paths = vim.tbl_map(function(v)
    return v == "." and "." or pl:relative(v, ".")
  end, paths) --[[@as string[] ]]

  local log_flag_names = {
    { "revisions", "r" },
    { "limit", "n" },
    { "reversed", "R" },
  }

  ---@type JjLogOptions
  ---@diagnostic disable-next-line: missing-fields
  local log_options = {}
  for _, names in ipairs(log_flag_names) do
    local key = names[1]:gsub("%-", "_")
    local v = argo:get_flag(names, {
      expect_string = type(config.log_option_defaults[self.config_key][key]) ~= "boolean",
    })
    log_options[key] = v
  end

  log_options.path_args = paths

  local ok, opt_description, parse_err = self:file_history_dry_run(log_options)

  if not ok then
    if parse_err then
      utils.err(parse_err)
      return
    end

    local msg = "No jj history for the target(s) given the current options! Targets: %s\n"
      .. "Current options: [ %s ]"

    if #rel_paths == 0 then
      utils.info(fmt(msg, "':(top)'", opt_description))
    else
      local msg_paths = vim.tbl_map(utils.str_quote, rel_paths)
      utils.info(fmt(msg, table.concat(msg_paths, ", "), opt_description))
    end

    return
  end

  return log_options
end

---@class JjAdapter.PreparedLogOpts
---@field revisions? string
---@field path_args string[]
---@field flags string[]

---@class JjAdapter.FHState
---@field path_args string[]
---@field scope_args string[] # Workspace-relative form of `path_args`, used by `parse_fh_data` to filter the per-commit file list.
---@field log_options JjLogOptions
---@field prepared_log_opts JjAdapter.PreparedLogOpts
---@field layout_opt vcs.adapter.LayoutOpt
---@field single_file boolean
---@field pushed_set? table<string, true> Commit hashes reachable from any `remote_bookmarks()` head, restricted to commits touching `path_args`. Absent if not computed (e.g. `subject_highlight = "plain"`) or if the query failed.
---@field merged_set? table<string, true> Commit hashes reachable from `trunk()`, restricted to commits touching `path_args`. Absent unless `subject_highlight = "merge_aware"` (or the query failed).

---Run `jj log -r <base_revset>` (optionally intersected with `files(...)` when
---`path_args` is non-empty) and collect the resulting change_ids into a set.
---Each path is fileset-escaped via `quote_path_args` so literal paths
---containing fileset metacharacters (`(`, `|`, ...) don't get parsed as
---operators. The all-`z` synthetic root that jj emits when the revset (e.g.
---`::trunk()`) resolves to nothing is stripped, since downstream comparisons
---key off real change_ids only. Returns `nil` if jj exits non-zero.
---@param self JjAdapter
---@param base_revset string
---@param path_args string[]
---@param label string
---@return table<string, true>?
local function fh_collect_revset(self, base_revset, path_args, label)
  local revset = base_revset
  if #path_args > 0 then
    local quoted = quote_path_args(path_args, self.ctx.toplevel)
    revset = revset .. " & files(" .. table.concat(quoted, " | ") .. ")"
  end

  local out, code = self:exec_sync({
    "log",
    "--no-graph",
    "-T",
    [[ change_id ++ "\n" ]],
    "-r",
    revset,
  }, {
    cwd = self.ctx.toplevel,
    log_opt = { label = label },
  })

  if code ~= 0 then
    return nil
  end

  local set = {}
  for _, cid in ipairs(out) do
    if #cid > 0 and cid ~= JjRev.NULL_CHANGE_ID then
      set[cid] = true
    end
  end
  return set
end

---Collect the set of commit hashes reachable from any remote bookmark,
---restricted to commits modifying `path_args` (or repo-wide when `path_args`
---is empty). Used by the file-history panel to colour pushed vs unpushed
---commits when `subject_highlight ~= "plain"`. Returns `nil` if jj exits
---non-zero so the caller can fall back to the decoration-based heuristic.
---@param path_args string[]
---@return table<string, true>?
function JjAdapter:fh_compute_pushed_set(path_args)
  return fh_collect_revset(
    self,
    "::remote_bookmarks()",
    path_args,
    "JjAdapter:fh_compute_pushed_set()"
  )
end

---Counterpart to `fh_compute_pushed_set` for the trunk-reachable set. `jj`'s
---`trunk()` resolves to the head of the default remote's default bookmark
---(usually `main@origin`), and `::trunk()` is the set of its ancestors. Empty
---when the repo has no remote/trunk; `nil` on jj failure.
---@param path_args string[]
---@return table<string, true>?
function JjAdapter:fh_compute_merged_set(path_args)
  return fh_collect_revset(self, "::trunk()", path_args, "JjAdapter:fh_compute_merged_set()")
end

---@param log_options JjLogOptions
---@param single_file boolean
---@return JjAdapter.PreparedLogOpts
function JjAdapter:prepare_fh_options(log_options, single_file) ---@diagnostic disable-line: unused-local
  local o = log_options
  return {
    revisions = o.revisions,
    path_args = log_options.path_args,
    flags = utils.vec_join(
      o.limit and { "--limit=" .. o.limit } or nil,
      o.reversed and { "--reversed" } or nil
    ),
  }
end

---@param log_opt JjLogOptions
---@return boolean ok, string description, string? err # Actionable error when a
---path argument is not valid fileset syntax (as opposed to an empty history).
function JjAdapter:file_history_dry_run(log_opt)
  local single_file = self:is_single_file(log_opt.path_args)
  local log_options = config.get_log_options(single_file, log_opt, self.config_key) --[[@as JjLogOptions ]]

  local options = vim.tbl_map(function(v)
    return vim.fn.shellescape(v)
  end, self:prepare_fh_options(log_options, single_file).flags) --[[@as vector ]]

  local description = utils.vec_join(
    fmt("Top-level path: '%s'", pl:vim_fnamemodify(self.ctx.toplevel, ":~")),
    log_options.revisions and fmt("Revisions: '%s'", log_options.revisions) or nil,
    fmt("Flags: %s", table.concat(options, " "))
  )

  -- Probe for at least one matching commit by re-running with limit=1 and a
  -- minimal template. `--no-graph` keeps the output one line per commit.
  log_options = utils.tbl_clone(log_options) --[[@as JjLogOptions ]]
  log_options.limit = 1
  options = self:prepare_fh_options(log_options, single_file).flags

  local cmd = utils.vec_join(
    "log",
    "--no-graph",
    "-T",
    'commit_id ++ "\n"',
    log_options.revisions and { "-r", log_options.revisions } or nil,
    options,
    "--",
    quote_path_args(log_options.path_args, self.ctx.toplevel)
  )

  local out, code, stderr = self:exec_sync(cmd, {
    cwd = self.ctx.toplevel,
    log_opt = { label = "JjAdapter:file_history_dry_run()" },
  })

  if code == 0 and #out > 0 then
    return true, table.concat(description, ", ")
  end

  logger:fmt_debug("[JjAdapter:file_history_dry_run] Dry run failed.")

  -- A fileset parse failure (as opposed to an empty history) means a path
  -- argument was not valid fileset syntax. When it looks like a literal path
  -- that merely contains fileset metacharacters, point the user at the `file:`
  -- pattern instead of the misleading "no history" message.
  if
    code ~= 0
    and stderr
    and table.concat(stderr, "\n"):find("Failed to parse fileset", 1, true)
  then
    for _, p in ipairs(log_options.path_args) do
      if is_ambiguous_literal_path(p) then
        return false,
          table.concat(description, ", "),
          fmt(
            "Could not parse %s as a jj fileset. If this is a literal path, "
              .. "prefix it with `file:` to match it literally; see "
              .. "`:h :DiffviewFileHistory` for quoting paths that contain "
              .. "`(`, `)`, or spaces.",
            utils.str_quote(p)
          )
      end
    end
  end

  return false, table.concat(description, ", ")
end

---Template fed to `jj log -T ...` by the file-history worker.
---
---Each commit produces exactly one line terminated by `\n`. Fields within a
---commit are separated by `\x01` (ASCII SOH). The final field is the file
---list, where individual file entries are separated by `\x1e` (ASCII RS)
---and each entry's `<status, path, additions, deletions>` tuple is separated
---by `\x1f` (ASCII US).
---
---Choosing a one-line-per-commit format -- rather than the line-per-field
---layout used by the hg adapter -- sidesteps two problems unique to jj:
---  1. Fields like `author.email()` can be legitimately empty, which
---     collides with the diffview job runner's habit of dropping empty
---     lines (and dispatching phantom empties at chunk boundaries when a
---     chunk ends on a `\n`).
---  2. Files-per-commit is variable, so a fixed line-index parse would
---     drift; here it's a single trailing field.
---
---Three distinct control chars (`\x01`, `\x1e`, `\x1f`) are needed because
---the file-list field contains nested separators: if the outer field
---separator and the inner tuple separator were the same byte, a single
---top-level split would shred each file entry into multiple fields.
---
---The per-file stats come from `diff.stat().files()` rather than
---`diff.files()`: `DiffStatEntry` carries `.lines_added()` and
---`.lines_removed()`, which `TreeDiffEntry` does not. Both lists are derived
---from the same diff and report the same files in the same order (binary
---files show as `0/0`), so the swap doesn't change which files surface in
---the panel.
---
---Uses `change_id` (not `commit_id`) as the primary identifier and for parent
---links. jj resolves either form as a revset, but change_ids are the stable
---jj-native identity (they survive amends, rebases, and `describe`) and match
---what `jj log` shows, so downstream operations (yank-and-paste into `jj -r`,
---the commit-log panel, single-commit inspection) all round-trip against the
---identifier the user sees in the panel.
---
---Field order, by index:
---  1. change_id (full k-z form)
---  2. parent change_ids (space-separated; empty for the root commit)
---  3. author email
---  4. author timestamp (unix epoch, UTC)
---  5. author timestamp offset (e.g. `+0200`, `-0500`)
---  6. relative date (e.g. `2 minutes ago`)
---  7. ref names (comma-separated local bookmarks + tags)
---  8. subject (first line of description)
---  9. files blob (`\x1e`-separated entries, each
---     `<status>\x1f<path>\x1f<additions>\x1f<deletions>`)
local FH_TEMPLATE = table.concat({
  [[ change_id ++ "\x01" ]],
  [[ ++ parents.map(|p| p.change_id()).join(" ") ++ "\x01" ]],
  [[ ++ author.email() ++ "\x01" ]],
  [[ ++ author.timestamp().format("%s") ++ "\x01" ]],
  [[ ++ author.timestamp().format("%z") ++ "\x01" ]],
  [[ ++ author.timestamp().ago() ++ "\x01" ]],
  [[ ++ separate(", ", local_bookmarks, tags) ++ "\x01" ]],
  [[ ++ description.first_line() ++ "\x01" ]],
  [[ ++ diff.stat().files().map(|f| ]],
  [[ f.status_char() ++ "\x1f" ++ f.path() ]],
  [[ ++ "\x1f" ++ f.lines_added() ++ "\x1f" ++ f.lines_removed() ]],
  [[ ).join("\x1e") ++ "\n" ]],
}, "")

---Parse one line of jj log output (a single `\x01`-separated commit record)
---into the table shape that `parse_fh_data` consumes.
---@param line string
---@return table?
local function structure_fh_data(line)
  local fields = vim.split(line, "\x01", { plain = true })
  local change_id = fields[1]
  if not change_id or change_id == "" then
    return nil
  end
  -- The root commit's change_id is all `z`s and has no description, parents,
  -- or diff entries. Skip it: it doesn't belong in the file-history list.
  if change_id == JjRev.NULL_CHANGE_ID then
    return nil
  end

  -- Strip empty and null-root parent slots: empty appears when the parents
  -- field rendered to `""` (no parents on the root commit); the null change
  -- appears when jj surfaces the synthetic root as a parent.
  local function clean_parent(p)
    if not p or p == "" or p == JjRev.NULL_CHANGE_ID then
      return nil
    end
    return p
  end

  local parents = utils.str_split(fields[2] or "")
  local left_hash = clean_parent(parents[1])
  local merge_hash = clean_parent(parents[2])

  -- The trailing field is a `\x1e`-separated list of
  -- `<status>\x1f<path>\x1f<additions>\x1f<deletions>` tuples. jj returns
  -- `lines_added()`/`lines_removed()` as integer 0 for binary files (and for
  -- mode-only or pure-rename changes), so collapse the `(0, 0)` case to
  -- `stats = nil`, matching how the git adapter handles `- -` numstat for
  -- binaries (see `git/parser.lua:parse_namestat_entry`).
  local namestat = {}
  local files_blob = fields[9] or ""
  if files_blob ~= "" then
    for _, entry in ipairs(vim.split(files_blob, "\x1e", { plain = true })) do
      local parts = vim.split(entry, "\x1f", { plain = true })
      local status, path = parts[1], parts[2]
      if path and status ~= "" and path ~= "" then
        local additions = tonumber(parts[3])
        local deletions = tonumber(parts[4])
        local stats
        if additions and deletions and (additions > 0 or deletions > 0) then
          stats = { additions = additions, deletions = deletions }
        end
        namestat[#namestat + 1] = {
          status = status,
          path = path,
          stats = stats,
        }
      end
    end
  end

  return {
    right_hash = change_id,
    left_hash = left_hash,
    merge_hash = merge_hash,
    author = fields[3] or "",
    time = tonumber(fields[4] or "0") or 0,
    time_offset = fields[5] or "",
    rel_date = fields[6] or "",
    ref_names = fields[7] or "",
    subject = fields[8] or "",
    namestat = namestat,
  }
end

---@param state JjAdapter.FHState
---@return AsyncListStream
function JjAdapter:stream_fh_data(state)
  ---@type AsyncListStream
  local stream
  ---@type diffview.Job
  local job

  local function on_stdout(_, line)
    if line == "" then
      -- Skip the empty trailing element vim.split produces after the final
      -- newline of a chunk.
      return
    end
    local log_data = structure_fh_data(line)
    if log_data then
      stream:push({ JobStatus.PROGRESS, log_data })
    end
  end

  stream = AsyncListStream({
    ---@param shutdown? SignalConsumer
    on_close = function(shutdown)
      if shutdown and shutdown:check() then
        if job:is_running() then
          logger:warn("Received shutdown signal. Killing file history job...")
          job:kill(64)
        else
          logger:warn("Received shutdown signal, but job is not running.")
        end

        stream:push({ JobStatus.KILLED })
        return
      end

      if job.code ~= 0 then
        stream:push({
          JobStatus.ERROR,
          nil,
          table.concat(job.stderr or {}, "\n"),
        })
      else
        stream:push({ JobStatus.SUCCESS })
      end
    end,
  })

  local prepared = state.prepared_log_opts
  job = Job({
    command = self:bin(),
    args = utils.vec_join(
      self:args(),
      "log",
      "--no-graph",
      "-T",
      FH_TEMPLATE,
      prepared.revisions and { "-r", prepared.revisions } or nil,
      prepared.flags,
      "--",
      quote_path_args(prepared.path_args, self.ctx.toplevel)
    ),
    cwd = self.ctx.toplevel,
    log_opt = { label = "JjAdapter:stream_fh_data()" },
    on_stdout = on_stdout,
    on_exit = utils.hard_bind(stream.close, stream),
  })
  job:start()

  return stream
end

---@param self JjAdapter
---@param out_stream AsyncListStream
---@param opt vcs.adapter.FileHistoryWorkerSpec
JjAdapter.file_history_worker = async.void(function(self, out_stream, opt)
  -- Use `history_scope` rather than bare `is_single_file` so that a
  -- single-file scope resolved from a non-literal pathspec (e.g. `glob:*.lua`,
  -- `file:foo`) is canonicalised to its concrete workspace-relative path.
  -- `parse_fh_data`'s `in_scope` matches files literally, so without this
  -- the post-filter would drop every file and the history would come back
  -- empty.
  local log_opt = opt.log_opt.single_file --[[@as JjLogOptions ]]
  local scope = self:history_scope(log_opt.path_args, log_opt)
  local single_file = scope.single_file

  -- When `history_scope` resolved a concrete workspace-relative path (from
  -- `jj file list`), use it for both the `jj log` pathspec and the scope
  -- filter. Otherwise fall through to the raw `path_args` for the query and
  -- `compute_fh_scope_args` for the filter (which handles literal and
  -- non-literal shapes, but would mis-resolve an already-canonical path if
  -- the user's cwd isn't the workspace toplevel).
  local path_args = scope.path and { scope.path } or log_opt.path_args

  local log_options = config.get_log_options(
    single_file,
    single_file and opt.log_opt.single_file or opt.log_opt.multi_file,
    "jj"
  ) --[[@as JjLogOptions ]]
  log_options.path_args = path_args

  -- Precompute the workspace-relative scope here, before the per-commit loop
  -- enters a fast event context. `pl:vim_expand` calls Vimscript's `expand()`
  -- which errors out in a fast context, so doing this once up front (instead
  -- of per commit inside `parse_fh_data`) both saves work and keeps the
  -- post-filter callable from the stream listener.
  local scope_args = scope.path and { scope.path } or self:compute_fh_scope_args(path_args)

  ---@type JjAdapter.FHState
  local state = {
    path_args = path_args,
    scope_args = scope_args,
    log_options = log_options,
    prepared_log_opts = self:prepare_fh_options(log_options, single_file),
    layout_opt = opt.layout_opt,
    single_file = single_file,
  }

  -- Precompute pushed/merged sets so the panel can colour each commit by
  -- reachability from a remote/trunk bookmark rather than from `ref_names`
  -- decoration alone. The template only includes `local_bookmarks` and `tags`
  -- in `ref_names`, and jj's bookmark format (`main@origin`) doesn't match
  -- LogEntry's `origin/`/`upstream/`/`remotes/` substring fallback, so without
  -- the precompute every jj commit would render as `DiffviewCommitLocalOnly`.
  -- The query is path-scoped via `files(...)`, mirroring git's `rev-list -- <path>`,
  -- so we don't pay for traversing the whole graph on large repos.
  local subj_hl = config.get_config().file_history_panel.subject_highlight
  if subj_hl ~= "plain" then
    state.pushed_set = self:fh_compute_pushed_set(path_args)
    -- Only query `::trunk()` when the pushed query succeeded with a non-empty
    -- result: (a) on jj failure both sets must stay unset together, otherwise
    -- the panel would render the contradictory "unpushed but merged" combo
    -- (LogEntry's `ref_names` fallback returns `is_pushed = false` for jj
    -- since the FH template emits no remote refs); (b) `::trunk()` is a subset
    -- of `::remote_bookmarks()`, so an empty pushed set implies an empty
    -- merged set and the second jj invocation would be wasted.
    if subj_hl == "merge_aware" and state.pushed_set and next(state.pushed_set) then
      state.merged_set = self:fh_compute_merged_set(path_args)
    end
  end

  logger:info(
    "[FileHistory] Updating with options:",
    vim.inspect(state.prepared_log_opts, { newline = " ", indent = "" })
  )

  local in_stream = self:stream_fh_data(state)

  ---@param shutdown? SignalConsumer
  out_stream:on_close(function(shutdown)
    if shutdown then
      in_stream:close(shutdown)
    end
  end)

  local last_wait = uv.hrtime()
  local interval = (1000 / 15) * 1E6

  for _, item in in_stream:iter() do
    ---@type JobStatus, table?, string?
    local status, new_data, msg = unpack(item, 1, 3)

    -- Yield periodically so the editor stays responsive.
    local now = uv.hrtime()
    if now - last_wait > interval then
      last_wait = now
      await(async.schedule_now())
    end

    if status == JobStatus.KILLED then
      logger:warn("File history processing was killed.")
      out_stream:push({ status })
      out_stream:close()
      return
    elseif status == JobStatus.ERROR then
      out_stream:push({ status, nil, msg })
      out_stream:close()
      return
    elseif status == JobStatus.SUCCESS then
      out_stream:push({ status })
      out_stream:close()
      return
    elseif status ~= JobStatus.PROGRESS then
      error("Unexpected state!")
    end

    assert(new_data, "No data received from scheduler!")

    local commit = Commit({
      hash = new_data.right_hash,
      parent_hash = new_data.left_hash,
      author = new_data.author,
      time = tonumber(new_data.time),
      time_offset = new_data.time_offset,
      rel_date = new_data.rel_date,
      ref_names = new_data.ref_names,
      subject = new_data.subject,
    })

    local ok, entry = self:parse_fh_data(new_data, commit, state)

    if ok then
      out_stream:push({ JobStatus.PROGRESS, entry })
    end
  end
end)

---@param data table
---@param commit JjCommit
---@param state JjAdapter.FHState
---@return boolean success
---@return LogEntry|string ret
function JjAdapter:parse_fh_data(data, commit, state)
  local files = {}
  -- jj's `diff.files()` template ignores the CLI pathspec, so the per-commit
  -- file list contains every file the commit changed. Re-apply the path
  -- scope (precomputed by `file_history_worker` in workspace-relative form)
  -- so single-file/scoped history doesn't drag in unrelated files from
  -- commits that happen to touch the requested path.
  local scope_args = state.scope_args or {}

  ---@param path string
  ---@return boolean
  local function in_scope(path)
    if #scope_args == 0 then
      return true
    end
    for _, p in ipairs(scope_args) do
      if p == "." or p == "" then
        return true
      end
      local trimmed = p:gsub("/+$", "")
      if path == trimmed or vim.startswith(path, trimmed .. "/") then
        return true
      end
    end
    return false
  end

  -- `--pin-local` is rejected upstream for jj (see `lib.file_history`), so we
  -- always diff each commit against its parent. The pin-local code paths
  -- mirroring the git/hg adapters are deferred until `build_local_log_entry`
  -- lands for jj.
  for _, file in ipairs(data.namestat) do
    if in_scope(file.path) then
      -- TODO: surface rename source. jj exposes `f.source().path()` on
      -- TreeDiffEntry; threading it into the template + parser is a follow-up.
      local oldname = nil

      local rev_a = data.left_hash and JjRev(RevType.COMMIT, data.left_hash)
        or JjRev.new_null_tree()
      local rev_b = JjRev(RevType.COMMIT, data.right_hash)

      table.insert(
        files,
        self:build_pin_local_file_entry({
          layout_class = state.layout_opt.default_layout or Diff2Hor,
          layout_opt = state.layout_opt,
          path = file.path,
          oldpath = oldname,
          status = file.status,
          stats = file.stats,
          commit = commit,
          rev_a = rev_a,
          rev_b = rev_b,
          single_file = state.single_file,
        })
      )
    end
  end

  -- `nil` defers to LogEntry's decoration-based fallback; an explicit
  -- boolean reflects an authoritative answer from the precomputed set.
  local function lookup(set)
    return set and set[commit.hash] == true or nil
  end

  local entry_opt = {
    path_args = state.path_args,
    commit = commit,
    single_file = state.single_file,
    is_pushed = lookup(state.pushed_set),
    is_merged = lookup(state.merged_set),
  }

  if files[1] then
    entry_opt.files = files
    return true, LogEntry(entry_opt)
  end

  if state.path_args[1] then
    logger:warn("[JjAdapter:parse_fh_data] Encountered commit with no file data:", data)
    return false, "Found no relevant file data with given path args!"
  end

  -- Commit had no file changes (e.g. empty commit). Return a null entry so
  -- the file-history panel still surfaces it.
  entry_opt.files = { FileEntry.new_null_entry(self) }
  entry_opt.nulled = true
  return true, LogEntry(entry_opt)
end

JjAdapter.flags = {
  ---@type FlagOption[]
  switches = {
    FlagOption("-R", "--reversed", "Show revisions oldest-first"),
  },
  ---@type FlagOption[]
  options = {
    FlagOption("=r", "--revisions=", "Revset", { prompt_label = "(Revset)" }),
    FlagOption("=n", "--limit=", "Limit the number of revisions"),
  },
}

-- Add reverse lookups so the option panel can look up a FlagOption by its
-- `key` slug. Mirrors the pattern used by the hg adapter.
for _, list in pairs(JjAdapter.flags) do
  for i, option in ipairs(list) do
    list[i] = option
    list[option.key] = option
  end
end

---@param opt? VCSAdapter.show_untracked.Opt
---@return boolean
function JjAdapter:show_untracked(opt)
  return false
end

---@class JjAdapter.MergeContextData
---@field paths string[] # Conflicted file paths (workspace-relative).
---@field ours string # First-parent commit id.
---@field theirs string # Second-parent commit id.
---@field base? string # Merge-base commit id; nil when `fork_point` yields nothing.

---@param self JjAdapter
---@param revset string
---@param template string
---@param label string
---@return diffview.Job
local function log_job(self, revset, template, label)
  return Job({
    command = self:bin(),
    args = utils.vec_join(self:args(), "log", "-r", revset, "--no-graph", "-T", template),
    cwd = self.ctx.toplevel,
    log_opt = { label = label },
  })
end

---Restrict `ctx.paths` to those inside the user's pathspec, dropping the
---ctx entirely if nothing remains. Prefix-match is best-effort: bare paths
---match by directory prefix (`foo` matches `foo/bar.txt`); anything with
---jj-fileset metacharacters (`~`, `&`, `|`, `+`, `-`, `(`, `)`, `:`, `~`,
---`^`, `*`, `?`, `[`, `]`, `{`, `}`) skips the filter for that entry rather
---than risk under-including. Returns `ctx` unchanged when `path_args` is
---empty (no scoping requested).
---@param ctx JjAdapter.MergeContextData?
---@param path_args string[]?
---@return JjAdapter.MergeContextData?
local function filter_conflict_paths(ctx, path_args)
  if not ctx or not path_args or #path_args == 0 then
    return ctx
  end

  local prefixes = {}
  for _, arg in ipairs(path_args) do
    if arg:match("[~&|+%-():^*?%[%]{}]") then
      -- Complex fileset expression: skip Lua-side filtering and be
      -- permissive (over-inclusive) rather than drop legitimate matches.
      return ctx
    end
    prefixes[#prefixes + 1] = arg:gsub("/+$", "")
  end

  local kept = {}
  for _, path in ipairs(ctx.paths) do
    for _, prefix in ipairs(prefixes) do
      if path == prefix or vim.startswith(path, prefix .. "/") then
        kept[#kept + 1] = path
        break
      end
    end
  end

  if #kept == 0 then
    return nil
  end

  return {
    paths = kept,
    ours = ctx.ours,
    theirs = ctx.theirs,
    base = ctx.base,
  }
end

---Query the working copy for a 2-sided merge conflict context. Locates the
---nearest still-conflicted ancestor merge of `@` (which is `@` itself when
---the working copy is the merge) and derives OURS/THEIRS from its parents;
---this covers the common propagated-conflict shape where `@` is a linear
---descendant of a conflicted merge (e.g., after `jj new` on top of an
---unresolved merge). Returns nil for non-conflicts, for conflicts with no
---conflicted merge ancestor (rebase-only edit conflicts, where no ancestor
---merge is the source), and for merges with 3+ parents; the last two log a
---warning to `:DiffviewLog`.
---@param self JjAdapter
---@param callback fun(err: string[]?, ctx: JjAdapter.MergeContextData?)
JjAdapter._query_merge_context = async.wrap(function(self, callback)
  -- Delimit paths with `\x1f` (Unit Separator) rather than `\n` so filenames
  -- containing literal newlines don't get shredded by the line-based stdout
  -- reader. Concatenate stdout back into one stream first, then split.
  local paths_job = log_job(
    self,
    "@",
    [[self.conflicted_files().map(|f| f.path()).join("\x1f")]],
    "JjAdapter:_query_merge_context() paths"
  )
  if not await(paths_job) or paths_job.code ~= 0 then
    callback(paths_job.stderr or {}, nil)
    return
  end

  local paths = vim.tbl_filter(function(s)
    return s ~= ""
  end, vim.split(table.concat(paths_job.stdout, "\n"), "\x1f", { plain = true }))
  if #paths == 0 then
    callback(nil, nil)
    return
  end

  -- Locate the nearest still-conflicted ancestor merge and read its parents
  -- in one call. `ancestors(@)` includes `@` itself, so a working-copy-as-
  -- merge still resolves to itself; `& conflicts()` restricts to merges whose
  -- conflicts are the source of `@`'s (a resolved ancient merge in ancestry
  -- wouldn't propagate conflicts, so its OURS/THEIRS would be unrelated to
  -- the current conflict and mislead the 3-way layout); `latest(..., 1)`
  -- picks the most recent such merge and guards against multi-commit output
  -- clobbering the fixed layout below. Template line 1 is the merge's
  -- `commit_id`; lines 2+ are its parents in positional order (index 1
  -- OURS, index 2 THEIRS).
  local merge_job = log_job(
    self,
    "latest(ancestors(@) & merges() & conflicts(), 1)",
    [[commit_id ++ "\n" ++ parents.map(|c| c.commit_id()).join("\n")]],
    "JjAdapter:_query_merge_context() merge"
  )
  if not await(merge_job) or merge_job.code ~= 0 then
    callback(merge_job.stderr or {}, nil)
    return
  end

  local lines = vim.tbl_filter(function(s)
    return s ~= ""
  end, merge_job.stdout)
  if #lines == 0 then
    logger:warn(
      fmt(
        "[JjAdapter] Skipping merge-tool layout for %d conflicted file(s): "
          .. "no ancestor merge found (conflict has no 2-sided source).",
        #paths
      )
    )
    callback(nil, nil)
    return
  end

  local merge_id = lines[1]
  local parents = {}
  for i = 2, #lines do
    parents[#parents + 1] = lines[i]
  end
  if #parents ~= 2 then
    logger:warn(
      fmt(
        "[JjAdapter] Skipping merge-tool layout for %d conflicted file(s): "
          .. "nearest ancestor merge has %d parents, only 2-sided merges are supported.",
        #paths,
        #parents
      )
    )
    callback(nil, nil)
    return
  end

  local ctx = { paths = paths, ours = parents[1], theirs = parents[2] }

  -- Anchor `fork_point` at the merge's parents, not `@-`: when `@` is a
  -- descendant of the merge, `@-` is a single commit and `fork_point(@-)`
  -- yields that commit itself, not the merge's base. `latest(..., 1)`
  -- matches the sibling pattern at `symmetric_diff_revs`: bare
  -- `fork_point(...)` can resolve to multiple commits in a criss-cross
  -- merge, and `commit_id` templates would concatenate them into a garbage
  -- 80+ char string without the guard.
  local base_job = log_job(
    self,
    fmt("latest(fork_point(%s-), 1)", merge_id),
    "commit_id",
    "JjAdapter:_query_merge_context() base"
  )
  if await(base_job) and base_job.code == 0 and base_job.stdout[1] and base_job.stdout[1] ~= "" then
    ctx.base = base_job.stdout[1]
  end

  callback(nil, ctx)
end)

---Template fed to `jj diff -T ...` by `tracked_files` to list the status,
---path, and (for renames/copies) old path of each changed file.
---
---Each file produces exactly one line terminated by `\n`. Fields are
---separated by `\x1f` (ASCII US) and are, in order:
---  1. status_char (`M`, `A`, `D`, `R`, `C`, ...)
---  2. path (the target/right path -- the only path for non-renames)
---  3. old path, or an empty string when the entry isn't a rename/copy
---
---`-T` is used instead of `--summary`: `--summary`'s built-in rename/copy
---display (`display_diff_path()`) factors out the common prefix/suffix of
---the two paths into `prefix{old => new}suffix`, unescaped. That's lossy,
---not just awkward to parse: renaming `p => q` to `z`, and separately
---renaming `p` to `q => z`, both render as `R {p => q => z}` -- no parser
---can recover which happened from that string alone. Calling
---`self.source().path()` / `self.target().path()` directly instead always
---yields the full, unabbreviated paths.
---
---The old-path field is always present (empty when unused) rather than
---omitted, so every line has exactly 3 fields and parsing never has to
---branch on how many separators showed up.
local TRACKED_FILES_TEMPLATE = table.concat({
  [[ self.status_char() ++ "\x1f" ++ self.path() ++ "\x1f" ]],
  [[ ++ if(self.status() == "renamed" || self.status() == "copied", ]],
  [[      self.source().path(), "") ]],
  [[ ++ "\n" ]],
}, "")

---Parse one line of `TRACKED_FILES_TEMPLATE` output.
---
---Returns `nil` for a line with no path (e.g. a stray blank line), so
---callers can `if not status then goto continue end`-style skip it.
---@param line string
---@return string? status
---@return string? path
---@return string? oldpath
local function parse_tracked_files_line(line)
  local fields = vim.split(line, "\x1f", { plain = true })
  local status, path = fields[1], fields[2]

  if not status or not path or path == "" then
    return nil
  end

  local oldpath = fields[3] ~= "" and fields[3] or nil

  return status, path, oldpath
end

---Parse NUL-delimited path output (e.g., `jj file list -T 'self.path() ++ "\x00"'`)
---into a set of present workspace-relative paths. Reassembles the line-split
---stdout stream before splitting on `\0` so filenames containing literal
---newlines are preserved intact.
---@param stdout string[]
---@return table<string, boolean>
local function parse_nul_delimited_paths(stdout)
  local present = {}
  local fields = vim.split(table.concat(stdout, "\n"), "\0", { plain = true })
  for _, path in ipairs(fields) do
    if path ~= "" then
      present[path] = true
    end
  end
  return present
end

---Query which conflicted paths exist in each side of `merge_ctx` using one
---batched `jj file list` per side. Returns a map from path to `nulled_sides`
---(`{ a = bool, c = bool, d = bool }`). A failed probe for a side biases to
---"exists" (false) so transient jj errors never null a real conflict pane.
---@param self JjAdapter
---@param merge_ctx JjAdapter.MergeContextData
---@param callback fun(nulled_by_path: table<string, table<string, boolean>>)
JjAdapter._query_conflict_side_presence = async.wrap(function(self, merge_ctx, callback)
  local fileset_args = {}
  for _, p in ipairs(merge_ctx.paths) do
    fileset_args[#fileset_args + 1] = fileset_exact(p)
  end

  local sides = {
    { sym = "a", rev = merge_ctx.ours },
    { sym = "c", rev = merge_ctx.theirs },
  }
  if merge_ctx.base then
    sides[#sides + 1] = { sym = "d", rev = merge_ctx.base }
  end

  local jobs = {}
  local side_jobs = {}
  for _, side in ipairs(sides) do
    local job = Job({
      command = self:bin(),
      args = utils.vec_join(
        self:args(),
        -- Side revs are immutable commit IDs, so skip the working-copy
        -- snapshot each parallel invocation would otherwise take. Letting
        -- 2 or 3 jobs snapshot the working copy concurrently risks lock
        -- contention and divergent op heads that interfere with the
        -- `:!jj op undo` recovery flow in `JjAdapter:accept_delete`.
        "--ignore-working-copy",
        "file",
        "list",
        "-r",
        side.rev,
        "-T",
        [[self.path() ++ "\x00"]],
        "--",
        fileset_args
      ),
      cwd = self.ctx.toplevel,
      log_opt = { label = fmt("JjAdapter:_query_conflict_side_presence() %s", side.sym) },
    })
    jobs[#jobs + 1] = job
    side_jobs[#side_jobs + 1] = { sym = side.sym, job = job }
  end

  await(MultiJob(jobs, { retry = 2, log_opt = { silent = true } }))

  local present_by_sym = {}
  for _, entry in ipairs(side_jobs) do
    if entry.job.code == 0 then
      present_by_sym[entry.sym] = parse_nul_delimited_paths(entry.job.stdout)
    else
      logger:warn(
        fmt(
          "[JjAdapter] Conflict side-presence probe failed for slot '%s' (code=%s): %s",
          entry.sym,
          tostring(entry.job.code),
          table.concat(entry.job.stderr or {}, "\n")
        )
      )
    end
  end

  local nulled_by_path = {}
  for _, path in ipairs(merge_ctx.paths) do
    nulled_by_path[path] = {
      a = present_by_sym.a ~= nil and not present_by_sym.a[path] or false,
      c = present_by_sym.c ~= nil and not present_by_sym.c[path] or false,
      d = (not merge_ctx.base) or (present_by_sym.d ~= nil and not present_by_sym.d[path]) or false,
    }
  end

  callback(nulled_by_path)
end)

---@param self JjAdapter
---@param left Rev
---@param right Rev
---@param args string[]
---@param kind vcs.FileKind
---@param opt vcs.adapter.LayoutOpt
---@param callback function
JjAdapter.tracked_files = async.wrap(function(self, left, right, args, kind, opt, callback)
  local job = Job({
    command = self:bin(),
    args = utils.vec_join(self:args(), "diff", "-T", TRACKED_FILES_TEMPLATE, args),
    cwd = self.ctx.toplevel,
    retry = 2,
    log_opt = { label = "JjAdapter:tracked_files()" },
  })

  local ok = await(job)

  if not ok or job.code ~= 0 then
    callback(job.stderr or {}, nil)
    return
  end

  -- Detect conflicts only when the caller is showing the working copy
  -- (`right == LOCAL`); a historical range like `v1.0..v1.1` doesn't touch
  -- `@` even though `kind == "working"` (that's a FileDict bucket name,
  -- not a claim about the diff endpoints). Also require a merge layout to
  -- render into. Cache the result so `get_merge_context` can serve
  -- `DiffView:update_files` without re-querying jj.
  local merge_ctx
  if kind == "working" and opt.merge_layout and right.type == RevType.LOCAL then
    local _, ctx = await(self:_query_merge_context())
    merge_ctx = filter_conflict_paths(ctx, self.ctx.path_args)
    self._merge_context_cache = merge_ctx
  end

  local conflicting = {}
  if merge_ctx then
    for _, p in ipairs(merge_ctx.paths) do
      conflicting[p] = true
    end
  end

  local files = {}
  for _, line in ipairs(job.stdout) do
    local status, path, oldpath = parse_tracked_files_line(line)

    if status and path and not conflicting[path] then
      files[#files + 1] = FileEntry.with_layout(opt.default_layout, {
        adapter = self,
        path = path,
        oldpath = oldpath,
        status = status,
        stats = {},
        kind = kind,
        revs = { a = left, b = right },
      })
    end
  end

  local conflicts = {}
  if merge_ctx then
    local nulled_by_path = await(self:_query_conflict_side_presence(merge_ctx))
    -- Fall back to the null tree when `fork_point` yields no base: it keeps
    -- `revs.d` non-nil so a Diff4 layout renders a well-formed (empty) BASE
    -- pane instead of crashing in `File.create_buffer` on `rev.type` nil-
    -- indexing. `JjAdapter:show` handles the null tree specially by
    -- returning empty content.
    local base_rev = merge_ctx.base and JjRev(RevType.COMMIT, merge_ctx.base)
      or JjRev.new_null_tree()
    for _, path in ipairs(merge_ctx.paths) do
      conflicts[#conflicts + 1] = FileEntry.with_layout(opt.merge_layout, {
        adapter = self,
        path = path,
        status = "U",
        stats = {},
        kind = "conflicting",
        nulled_sides = nulled_by_path[path],
        revs = {
          a = JjRev(RevType.COMMIT, merge_ctx.ours),
          b = JjRev(RevType.LOCAL),
          c = JjRev(RevType.COMMIT, merge_ctx.theirs),
          d = base_rev,
        },
      })
    end
  end

  callback(nil, files, conflicts)
end)

---@return vcs.MergeContext?
function JjAdapter:get_merge_context()
  local ctx = self._merge_context_cache
  if not ctx then
    return nil
  end

  -- Fill `ref_names` as nil for now: jj doesn't have git's colon-separated
  -- decorations format, and looking up bookmarks/tags per side would need
  -- extra queries. Winbar rendering only fires when `hash` is truthy, so
  -- returning an empty table for a missing `base` (rather than an empty
  -- string) matches the git adapter's convention and leaves the default
  -- winbar in place.
  return {
    ours = { hash = ctx.ours, ref_names = nil },
    theirs = { hash = ctx.theirs, ref_names = nil },
    base = ctx.base and { hash = ctx.base, ref_names = nil } or {},
  }
end

---@param self JjAdapter
---@param left Rev
---@param right Rev
---@param opt vcs.adapter.LayoutOpt
---@param callback function
JjAdapter.untracked_files = async.wrap(function(self, left, right, opt, callback)
  callback(nil, {})
end)

---@param self JjAdapter
---@param path string
---@param rev? Rev
---@param callback fun(stderr: string[]?, stdout: string[]?)
JjAdapter.show = async.wrap(function(self, path, rev, callback)
  if not rev or rev:object_name() == self.Rev.NULL_TREE_SHA then
    callback(nil, {})
    return
  end

  local job
  job = Job({
    command = self:bin(),
    args = self:get_show_args(path, rev),
    cwd = self.ctx.toplevel,
    retry = 2,
    fail_cond = Job.FAIL_COND.on_empty,
    log_opt = { label = "JjAdapter:show()" },
    on_exit = async.void(function(_, ok, err)
      if job.code ~= 0 then
        local out = job.stderr and job.stderr[1] or ""
        if out:match("No such path") then
          callback(nil, {})
        else
          callback(utils.vec_join(err, job.stderr), nil)
        end
        return
      end
      -- Still empty after the retries: an empty file.
      callback(nil, ok and job.stdout or {})
    end),
  })
  vcs_utils.queue_sync_job(job)
end)

---@param path string
---@param rev Rev
---@return boolean
function JjAdapter:is_binary(path, rev)
  return false
end

---Emit a warning at most once per adapter instance for a given key. The file
---panel batches stage/unstage by retrying file-by-file when a batch fails, so
---an unconditional `utils.warn` would fire N+1 times for a selection of N
---files. Keying lets us coalesce all "no staging in jj" surfaces into a single
---visible message per session.
---@param key string
---@param msg string
function JjAdapter:_warn_once(key, msg)
  self._warned = self._warned or {}
  if self._warned[key] then
    return
  end
  self._warned[key] = true
  utils.warn(msg)
end

---@param path string
---@param kind vcs.FileKind
---@param commit string?
---@param callback fun(ok: boolean, undo?: string)
JjAdapter.file_restore = async.wrap(function(self, path, kind, commit, callback)
  if kind == "staged" then
    self:_warn_once(
      "no_staging",
      "Jujutsu has no staging index; staging-related operations are not supported."
    )
    callback(false)
    return
  end

  -- `jj restore --from <commit> -- <path>` rewrites the working copy from
  -- the source commit. When `commit` is nil this defaults to `@-` (the
  -- parent). Do NOT wrap in `latest(...)` here: on a merge working copy
  -- `@-` is ambiguous by design, and picking one parent silently would
  -- discard content from the other side, potentially destroying an
  -- in-progress conflict resolution. Let jj surface the ambiguity as a
  -- loud error instead; callers that need a specific side must pass
  -- `commit` explicitly.
  local from = commit or "@-"
  local abs_path = pl:join(self.ctx.toplevel, path)
  local _, code, stderr = self:exec_sync(
    { "restore", "--from", from, "--", fileset_exact(path) },
    { cwd = self.ctx.toplevel }
  )

  if code ~= 0 then
    utils.err(
      utils.vec_join(
        fmt("Failed to restore %s from %s!", utils.str_quote(path), utils.str_quote(from)),
        "Jujutsu output:",
        stderr
      )
    )
    callback(false)
    return
  end

  -- Refresh any open buffer for the restored file so its contents are picked
  -- up from disk instead of staying stale.
  await(async.scheduler())
  local bn = utils.find_file_buffer(abs_path)
  if bn then
    vim.cmd(fmt("checktime %d", bn))
  end

  callback(true, ":!jj op undo")
end)

---Accept the deletion of a conflicted file in the jj working copy. Snapshots
---the working copy before unlinking so any just-saved edits are preserved in
---the operation log for `:!jj op undo`, then unlinks the path and snapshots
---the removal.
---@param self JjAdapter
---@param path string
---@param target? DiffviewConflictSideTarget
---@param callback fun(ok: boolean, undo?: string)
JjAdapter.accept_delete = async.wrap(function(self, path, target, callback)
  if type(target) == "function" then
    callback = target
    target = nil
  end
  local abs_path = pl:join(self.ctx.toplevel, path)

  -- Revalidate live conflict state before touching disk so a stale cache or
  -- out-of-band command (for example, `jj edit`, `jj new`, or `jj resolve`)
  -- that changed the conflict since the view last refreshed can never cause
  -- the wrong file to be unlinked.
  local _, merge_ctx = await(self:_query_merge_context())
  local still_conflicted = false
  if merge_ctx and merge_ctx.paths then
    for _, p in ipairs(merge_ctx.paths) do
      if p == path then
        still_conflicted = true
        break
      end
    end
  end
  if not still_conflicted then
    utils.err(fmt("'%s' is no longer in a merge conflict. Aborting file deletion.", path), true)
    callback(false)
    return
  end

  if target == "base" and not merge_ctx.base then
    utils.err(
      fmt("Side 'base' is a null-tree sentinel for '%s' (no fork point); refusing to delete.", path),
      true
    )
    callback(false)
    return
  end

  local nulled_by_path = await(self:_query_conflict_side_presence(merge_ctx))
  local sides = nulled_by_path[path]
  if target then
    local target_sym = target == "ours" and "a" or target == "theirs" and "c" or "d"
    if not (sides and sides[target_sym]) then
      utils.err(fmt("Side '%s' still has '%s'; refusing to delete.", target, path), true)
      callback(false)
      return
    end
  else
    -- Without an explicit target, require at least one real side to be
    -- absent (ignoring a null-tree BASE sentinel) so modify/modify
    -- conflicts, which have no deleted side, cannot be resolved by
    -- unlinking the working-copy file.
    local any_real_absent = sides and (sides.a or sides.c or (merge_ctx.base and sides.d))
    if not any_real_absent then
      utils.err(fmt("'%s' has no deleted side; refusing to delete.", path), true)
      callback(false)
      return
    end
  end

  -- Validate entry type before snapshotting so unsupported entries (such as
  -- directories) fail without creating an orphan snapshot operation.
  local stat = uv.fs_lstat(abs_path)
  local pre_content
  local unlinked = false

  local function read_entry(kind, size)
    if kind == "file" then
      local fd = uv.fs_open(abs_path, "r", 438)
      if not fd then
        return nil
      end
      local data = uv.fs_read(fd, size or 0, 0)
      uv.fs_close(fd)
      return data
    end
    return uv.fs_readlink(abs_path)
  end

  if stat then
    if stat.type ~= "file" and stat.type ~= "link" then
      utils.err(
        fmt(
          "Refusing to delete '%s': unsupported entry type '%s'. Resolve manually.",
          path,
          tostring(stat.type)
        ),
        true
      )
      callback(false)
      return
    end

    -- Capture the pre-snapshot bytes so we can detect any content drift
    -- that slips past `ino`+`size` (for example a same-length in-place
    -- write through an open descriptor) and so we have a byte-exact
    -- fallback to restore if the post-unlink snapshot fails.
    pre_content = read_entry(stat.type, stat.size)

    -- Snapshot before unlinking so edits saved right before accepting the
    -- delete (while a debounced refresh is still pending) are captured in an
    -- operation and remain recoverable via `:!jj op undo`.
    local _, snap_code, snap_stderr = self:exec_sync(
      { "util", "snapshot" },
      { cwd = self.ctx.toplevel }
    )
    if snap_code ~= 0 then
      utils.err(
        utils.vec_join(
          fmt("Failed to snapshot working copy before deleting '%s'!", path),
          "Jujutsu output:",
          snap_stderr
        ),
        true
      )
      callback(false)
      return
    end

    -- `exec_sync` pumps Neovim's event loop while waiting on jj, so
    -- autosaves or external writers can land on `abs_path` after
    -- `jj util snapshot` reads it but before we unlink. The `ino`+`size`
    -- comparison is stable across that yield (unlike `mtime`/`ctime`
    -- nanoseconds, which wobble on some filesystems); re-reading the
    -- bytes catches a same-length in-place write that preserves both.
    local post_snap_stat = uv.fs_lstat(abs_path)
    local drifted = post_snap_stat
      and (stat.ino ~= post_snap_stat.ino or stat.size ~= post_snap_stat.size)
    if not drifted and pre_content and post_snap_stat then
      local post_content = read_entry(stat.type, post_snap_stat.size)
      if post_content and post_content ~= pre_content then
        drifted = true
      end
    end
    if post_snap_stat and drifted then
      utils.err(
        fmt("'%s' was modified during snapshot; aborting so new changes are preserved.", path),
        true
      )
      callback(false)
      return
    end

    local ok, err = uv.fs_unlink(abs_path)
    if not ok and uv.fs_lstat(abs_path) ~= nil then
      utils.err(fmt("Failed to delete '%s': %s", abs_path, err or "unknown error"), true)
      callback(false)
      return
    end
    unlinked = true
  end

  -- Snapshot the removal immediately so `:!jj op undo` reliably reverts the
  -- deletion back to the pre-unlink snapshot even before a refresh runs.
  local _, post_code, post_stderr = self:exec_sync(
    { "util", "snapshot" },
    { cwd = self.ctx.toplevel }
  )
  if post_code ~= 0 then
    -- Attempt to restore the working-copy file from the captured bytes
    -- so the failed snapshot doesn't leave the deletion half-applied:
    -- a deleted file on disk with no matching op-log entry would skip
    -- the caller's buffer cleanup and silently drop the recovery path.
    local restored = false
    if unlinked and stat and pre_content then
      if stat.type == "file" then
        local fd = uv.fs_open(abs_path, "w", stat.mode or 420)
        if fd then
          uv.fs_write(fd, pre_content, 0)
          uv.fs_close(fd)
          restored = uv.fs_lstat(abs_path) ~= nil
        end
      elseif stat.type == "link" then
        restored = uv.fs_symlink(pre_content, abs_path) and true or false
      end
      if restored then
        self:exec_sync({ "util", "snapshot" }, { cwd = self.ctx.toplevel })
      end
    end

    utils.err(
      utils.vec_join(
        fmt("Deleted '%s', but failed to snapshot the deletion!", path),
        restored and "Restored the working-copy file; the deletion was undone."
          or fmt("Could not auto-restore '%s'; run `:!jj op undo` to recover.", path),
        "Jujutsu output:",
        post_stderr
      ),
      true
    )
    callback(false)
    return
  end

  -- `exec_sync` pumps the event loop while jj snapshots the deletion, so a
  -- concurrent writer can recreate `abs_path` in that window; jj then
  -- snapshots the re-created file and the return value would otherwise
  -- promise a clean deletion backed by an undo that reverts the wrong
  -- operation. Warn so the caller surfaces the mismatch instead.
  if unlinked and uv.fs_lstat(abs_path) ~= nil then
    utils.warn(fmt("'%s' was recreated on disk during deletion and left untouched.", path), true)
  end

  local undo_cmd = utils.vec_join(self:get_command(), { "-R", self.ctx.toplevel, "op", "undo" })
  local escaped_undo = table.concat(
    vim.tbl_map(function(arg)
      return vim.fn.shellescape(arg, true)
    end, undo_cmd),
    " "
  )
  callback(true, ":!" .. escaped_undo)
end)

-- The staging methods below are deliberate no-ops: jj has no staging index, so
-- there is nothing to do. We return `true` (rather than `false`) because the
-- diff-view staging listeners surface a "Failed to stage/unstage" error on a
-- `false` return, and the user has already been told via `_warn_once` that the
-- operation is unsupported. A `true` return signals "request handled" without
-- piling a misleading error on top of the warning.

---@param file vcs.File
---@return boolean
function JjAdapter:stage_index_file(file) ---@diagnostic disable-line: unused-local
  self:_warn_once(
    "no_staging",
    "Jujutsu has no staging index; staging-related operations are not supported."
  )
  return true
end

---@return boolean
function JjAdapter:has_staging()
  return false
end

---@param paths string[]?
---@return boolean
function JjAdapter:reset_files(paths) ---@diagnostic disable-line: unused-local
  self:_warn_once(
    "no_staging",
    "Jujutsu has no staging index; staging-related operations are not supported."
  )
  return true
end

---@param paths string[]
---@return boolean
function JjAdapter:add_files(paths) ---@diagnostic disable-line: unused-local
  self:_warn_once(
    "no_staging",
    "Jujutsu has no staging index; staging-related operations are not supported."
  )
  return true
end

---@param arg_lead string
---@param opt? RevCompletionSpec
---@return string[]
function JjAdapter:rev_candidates(arg_lead, opt)
  opt = vim.tbl_extend("keep", opt or {}, { accept_range = false }) --[[@as RevCompletionSpec ]]
  logger:lvl(1):debug("[completion] Revision candidates requested.")

  local ret = { "@", "@-", "root()" }
  local bookmarks = self:exec_sync(
    { "bookmark", "list", "-a", "-T", [[name ++ "\n"]] },
    { cwd = self.ctx.toplevel, silent = true }
  )

  local tags = self:exec_sync(
    { "tag", "list", "-T", [[name ++ "\n"]] },
    { cwd = self.ctx.toplevel, silent = true }
  )

  ret = utils.vec_join(ret, bookmarks, tags)

  local seen = {}
  ret = vim.tbl_filter(function(v)
    if not v or v == "" or seen[v] then
      return false
    end
    seen[v] = true
    return true
  end, ret)

  if opt.accept_range then
    local _, range_end = utils.str_match(arg_lead, {
      "^(%.%.%.?)()$",
      "^(%.%.%.?)()[^.]",
      "[^.](%.%.%.?)()$",
      "[^.](%.%.%.?)()[^.]",
    })

    if range_end then
      local range_lead = arg_lead:sub(1, range_end - 1)
      ret = vim.tbl_map(function(v)
        return range_lead .. v
      end, ret)
    end
  end

  return ret
end

function JjAdapter:init_completion()
  self.comp.open:put({ "u", "untracked-files" }, { "true", "normal", "all", "false", "no" })
  self.comp.open:put({ "C" }, function(_, arg_lead)
    return vim.fn.getcompletion(arg_lead, "dir")
  end)
  self.comp.open:put({ "selected-file" }, function(_, arg_lead)
    return vim.fn.getcompletion(arg_lead, "file")
  end)
  self.comp.open:put({ "no-panel" })

  self.comp.file_history:put({ "--revisions", "-r" }, function(_, arg_lead)
    return self:rev_candidates(arg_lead, { accept_range = true })
  end)

  self.comp.file_history:put({ "--reversed", "-R" })
  self.comp.file_history:put({ "--no-panel" })
  self.comp.file_history:put({ "--limit", "-n" }, {})
end

M.JjAdapter = JjAdapter
-- Internals exposed for unit testing only. Do not consume from outside the
-- adapter; the shape is unstable.
M._test = {
  structure_fh_data = structure_fh_data,
  parse_tracked_files_line = parse_tracked_files_line,
  parse_nul_delimited_paths = parse_nul_delimited_paths,
  is_non_literal_pathspec = is_non_literal_pathspec,
  is_ambiguous_literal_path = is_ambiguous_literal_path,
  quote_path_args = quote_path_args,
}
return M
