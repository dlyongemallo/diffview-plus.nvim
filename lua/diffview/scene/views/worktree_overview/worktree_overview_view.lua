local lazy = require("diffview.lazy")

local Job = lazy.access("diffview.job", "Job") ---@type diffview.Job|LazyModule
local View = lazy.access("diffview.scene.view", "View") ---@type View|LazyModule
local config = lazy.require("diffview.config") ---@module "diffview.config"
local oop = lazy.require("diffview.oop") ---@module "diffview.oop"
local renderer = lazy.require("diffview.renderer") ---@module "diffview.renderer"
local utils = lazy.require("diffview.utils") ---@module "diffview.utils"

local api = vim.api

---Opt-in phase profiler for `:DiffviewWorktreeOverview`. Enable by setting
---`DIFFVIEW_OVERVIEW_PROFILE_LOG` to a file path (or `1` for the default
---`stdpath("cache")/diffview-overview-profile.log`). Writes one TSV line
---per phase: `<unix_ms>\t<phase>\t<ms-since-last-sample>`. No-op otherwise.
---Kept behind an env flag so production runs pay zero.
---@return fun(phase: string)
local function new_profiler()
  local target = vim.env.DIFFVIEW_OVERVIEW_PROFILE_LOG
  if not target or target == "" then
    return function() end
  end
  if target == "1" then
    target = vim.fn.stdpath("cache") .. "/diffview-overview-profile.log"
  end
  local last = vim.uv.hrtime()
  return function(phase)
    local now = vim.uv.hrtime()
    local f = io.open(target, "a")
    if f then
      f:write(string.format("%d\t%s\t%.2f\n", os.time() * 1000, phase, (now - last) / 1e6))
      f:close()
    end
    last = now
  end
end

---Highlight-group aliases for the overview columns, named by role rather
---than by the underlying group so a future theme pass can be rerouted in
---one place. Groups are the standard diffview palette shared with every
---other panel; see `lua/diffview/hl.lua`.
local HL = {
  cursor_marker = "DiffviewFilePanelSelected",
  branch_cur = "DiffviewFilePanelSelected",
  branch = "DiffviewReference",
  bare = "DiffviewNonText",
  detached = "DiffviewReference",
  status = "DiffviewFilePanelCounter",
  arrow = "DiffviewNonText",
  counter = "DiffviewFilePanelCounter",
  files_suffix = "DiffviewNonText",
  insertions = "DiffviewFilePanelInsertions",
  deletions = "DiffviewFilePanelDeletions",
  staged = "DiffviewStatusAdded",
  unstaged = "DiffviewStatusModified",
  untracked = "DiffviewFilePanelCounter",
  dim = "DiffviewNonText",
  path = "DiffviewFilePanelPath",
}

local M = {}

---@class WorktreeOverviewView.StatusSegment
---@field text string # The run of text to render.
---@field hl? string # Highlight group; defaults to the status column's `HL.status` when omitted.

---@alias WorktreeOverviewView.StatusSegments WorktreeOverviewView.StatusSegment[]
---@alias WorktreeOverviewView.StatusResult string | WorktreeOverviewView.StatusSegments | nil
---@alias WorktreeOverviewView.StatusProvider fun(entry: GitAdapter.WorktreeEntry, done: fun(result: WorktreeOverviewView.StatusResult))

---Companion plugins (`diffview-coding-agents.nvim` and friends) register
---here to fill the overview's status column from external state. Multiple
---providers are supported; the view fans out one call per entry per
---provider, collects their `done(result)` payloads, filters nil and empty
---results, and joins the rest with a space.
---@type WorktreeOverviewView.StatusProvider[]
local status_providers = {}

---Forward-declared so `WorktreeOverviewView:refresh_status` and
---`:refresh` can reach it; the definition sits further below next to the
---other provider plumbing. Results are stored as segment lists so each
---row's render can push per-segment highlights (a provider that returned
---a plain string is normalised into a single-segment list up front).
---@type fun(entries: GitAdapter.WorktreeEntry[], done: fun(by_path: table<string, WorktreeOverviewView.StatusSegments>))
local collect_statuses

---Upper bound on how long one `collect_statuses` batch waits for every
---provider to report. If a provider never calls `done`, the batch settles
---with whatever came in and ignores any late calls, so a buggy provider
---cannot stall the status column forever.
local STATUS_TIMEOUT_MS = 10000

---Register a status provider.
---
---Contract:
---  - A provider is `fun(entry, done)` and MUST call `done(result)` exactly
---    once. `result` is one of:
---      - `nil` or `""` to leave the entry blank;
---      - a string, rendered with the status column's default highlight;
---      - a list of `{ text = <string>, hl? = <highlight group> }` segments
---        rendered in order, with each segment carrying its own highlight
---        (a segment that omits `hl` inherits the default). Segments make
---        it possible to colour a glyph differently from its label, e.g.,
---        `{{text="●",hl="DiffviewNonText"},{text="agy:neon:high"}}`.
---    Calling `done` more than once is a no-op; failing to call it stalls
---    the whole batch until the timeout fires (currently 10s), at which
---    point whatever has arrived is published and late calls are dropped.
---  - `done` may be called synchronously inside the provider body (for cached
---    or trivial results) or later from any libuv thread or scheduled
---    callback. The view runs every provider × entry pair concurrently, so
---    the batch's wall-clock is bounded by the slowest cell rather than the
---    sum of all cells. The batch publishes once every cell has reported (or
---    the timeout fires), so faster cells are not rendered individually.
---  - Blocking work (shell-outs, `/proc` scans, HTTP calls) MUST happen off
---    the main loop (e.g., via `diffview.job`, `vim.system`, `vim.uv.spawn`)
---    and feed its result into `done` from the completion callback. The
---    editor is frozen while the provider body itself runs, so a provider
---    that blocks (whether or not it has already called `done`) stalls the
---    main loop until it returns.
---  - Segment text (and plain-string results) must not contain `\n` or `\r`;
---    the view defensively collapses them to spaces to avoid E5086 at render
---    time, but a provider that passes multi-line output through will lose
---    structure.
---  - A segment's `hl` must be a syntactically valid highlight group name
---    (letters/digits/`_@.-`, not leading with a digit). A segment whose
---    `hl` is malformed is rendered with the status column's default
---    highlight instead; this keeps `nvim_buf_set_extmark`'s deferred
---    E5248/E669 noise out of `:messages` on every refresh.
---  - Errors raised while invoking the provider are swallowed with `pcall`;
---    the row is treated as if `done(nil)` had been called, so a broken
---    companion plugin cannot take the overview down.
---@param fn WorktreeOverviewView.StatusProvider
function M.register_status_provider(fn)
  table.insert(status_providers, fn)
end

---@param fn WorktreeOverviewView.StatusProvider
function M.unregister_status_provider(fn)
  for i = #status_providers, 1, -1 do
    if status_providers[i] == fn then
      table.remove(status_providers, i)
    end
  end
end

---Remove every registered status provider. Mainly for tests.
function M.clear_status_providers()
  status_providers = {}
end

---Skeleton view that lists every linked git worktree in a single buffer.
---@class WorktreeOverviewView : View
---@field adapter GitAdapter
---@field cwd_path? string # Toplevel of the worktree the overview was launched from. Nil when launched from outside any worktree (e.g., a bare repo root); the view then stars no row.
---@field entries GitAdapter.WorktreeEntry[]
---@field bufnr integer?
---@field winid integer?
---@field render_data RenderData?
---@field _status_by_path? table<string, WorktreeOverviewView.StatusSegments> # `refresh` resolves each row's status column into this map so `render` reads segment lists instead of calling providers in its hot path.
---@field _status_epoch? integer # Monotonic counter. Each `refresh`/`refresh_status` increments it before kicking off `collect_statuses`; a batch whose epoch no longer matches is a stale result from an earlier call and is dropped.
---@field _on_status_refresh? fun() # Handler we installed on `DiffviewGlobal.emitter` for `refresh_worktree_overview_status`.
---@field _spinner_timer uv_timer_t?
---@field _spinner_start? integer # hrtime nanoseconds at the start of this spin.
---@field _spinner_frame? integer # Next frame index to paint.
---@operator call : WorktreeOverviewView
local WorktreeOverviewView = oop.create_class("WorktreeOverviewView", View.__get())

---@class WorktreeOverviewView.InitOpt
---@field adapter GitAdapter
---@field cwd_path? string

---@param opt WorktreeOverviewView.InitOpt
function WorktreeOverviewView:init(opt)
  self:super(opt)
  self.adapter = assert(opt.adapter, "WorktreeOverviewView requires an adapter")
  self.cwd_path = opt.cwd_path
  self.entries = {}
  self:init_event_listeners()
end

---Attach the handlers the keymap config routes action events to. The actions
---live on `require("diffview").emit`, which dispatches to the current view's
---local emitter (see `diffview.init._emit`).
function WorktreeOverviewView:init_event_listeners()
  self.emitter:on("close", function()
    if self:is_cur_tabpage() then
      require("diffview").close()
    end
  end)
  self.emitter:on("refresh_files", function()
    self:refresh()
  end)
  self.emitter:on("worktree_overview_enter", function()
    self:enter_selected()
  end)
  -- `common_panel_keymaps` routes `j`/`k`/`<down>`/`<up>` through these
  -- events. The file panel's handlers snap the cursor to column 0 after
  -- each row move; we mirror that so the overview feels the same (every
  -- row-move leaves the cursor at the beginning of the line, regardless
  -- of where in the row it was before).
  self.emitter:on("next_entry", function()
    self:move_cursor(vim.v.count1)
  end)
  self.emitter:on("prev_entry", function()
    self:move_cursor(-vim.v.count1)
  end)
  -- Companion plugins (notably `diffview-plus-agents`) emit this on the
  -- global emitter when a provider's underlying state changes (e.g., a
  -- sidekick session was attached or detached, or the user focused the
  -- overview buffer and we want to recheck). It is a status-only refresh:
  -- no git calls, no spinner, just rerun the registered providers against
  -- the current entries and rerender. Nothing emits it when no companion
  -- is loaded, so stock diffview is unaffected.
  self._on_status_refresh = function()
    if self.bufnr and api.nvim_buf_is_valid(self.bufnr) then
      self:refresh_status()
    end
  end
  DiffviewGlobal.emitter:on("refresh_worktree_overview_status", self._on_status_refresh)
end

---Rerun every registered status provider against the current entries and
---rerender. Does NOT touch git state (no worktree_list, no base/stats
---probes), so this is the right path for cheap, companion-driven
---updates (e.g., a sidekick session attached). The batch runs
---asynchronously, so a slow provider never blocks the caller. No-op
---when there are no entries to score, so a call before the first
---refresh is safe. If a newer refresh starts before this one settles,
---the stale batch's result is dropped via the epoch guard.
function WorktreeOverviewView:refresh_status()
  if not (self.bufnr and api.nvim_buf_is_valid(self.bufnr)) then
    return
  end
  if not self.entries or #self.entries == 0 then
    return
  end
  local entries = self.entries
  local epoch = (self._status_epoch or 0) + 1
  self._status_epoch = epoch
  -- Defer onto the main loop so the companion's emit returns before any
  -- provider runs, matching the "overview renders first" invariant.
  vim.schedule(function()
    if not (self.bufnr and api.nvim_buf_is_valid(self.bufnr)) then
      return
    end
    collect_statuses(entries, function(by_path)
      if self._status_epoch ~= epoch then
        return
      end
      if not (self.bufnr and api.nvim_buf_is_valid(self.bufnr)) then
        return
      end
      self._status_by_path = by_path
      self:render()
    end)
  end)
end

---Move the cursor `delta` rows (positive = down, negative = up) in the
---current window showing this view, clamped to the buffer's extent, and
---always drop it at column 0 so horizontal drift between row-moves is
---erased (matches the behaviour of `file_panel`'s `next_entry`).
---@param delta integer
function WorktreeOverviewView:move_cursor(delta)
  if not (self.bufnr and api.nvim_buf_is_valid(self.bufnr)) then
    return
  end
  local win = api.nvim_get_current_win()
  local row = api.nvim_win_get_cursor(win)[1]
  local last = api.nvim_buf_line_count(self.bufnr)
  local target = math.min(math.max(1, row + delta), last)
  api.nvim_win_set_cursor(win, { target, 0 })
end

---@override
function WorktreeOverviewView:init_layout()
  self.winid = api.nvim_get_current_win()
  self.bufnr = api.nvim_create_buf(false, true)

  api.nvim_win_set_buf(self.winid, self.bufnr)

  vim.bo[self.bufnr].bufhidden = "wipe"
  vim.bo[self.bufnr].buftype = "nofile"
  vim.bo[self.bufnr].swapfile = false
  vim.bo[self.bufnr].modifiable = false
  vim.bo[self.bufnr].filetype = "DiffviewWorktreeOverview"
  -- Per-buffer URI so multiple overview tabs can coexist without E95.
  api.nvim_buf_set_name(self.bufnr, ("diffview:///worktree_overview/%d"):format(self.bufnr))

  self:bind_keys()
  self:paint_placeholder()
end

local SPINNER_FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local SPINNER_INTERVAL_MS = 100

---Paint the placeholder line. Called without arguments for the static
---first frame; the spinner timer passes `frame_idx` and `elapsed_ms` to
---animate it. `render` later reuses `self.render_data` and overwrites
---whatever was last written here.
---@param frame_idx? integer
---@param elapsed_ms? integer
function WorktreeOverviewView:paint_placeholder(frame_idx, elapsed_ms)
  if not (self.bufnr and api.nvim_buf_is_valid(self.bufnr)) then
    return
  end
  self.render_data = self.render_data or renderer.RenderData("diffview-worktree-overview")
  local data = self.render_data ---@cast data RenderData
  data:clear()
  if frame_idx then
    local frame = SPINNER_FRAMES[(frame_idx % #SPINNER_FRAMES) + 1]
    data.lines = { ("%s Scanning worktrees... %.1fs"):format(frame, (elapsed_ms or 0) / 1000) }
  else
    data.lines = { "Scanning worktrees..." }
  end
  renderer.render(self.bufnr, data)
end

---Repaint the placeholder with the next spinner frame and flush. Driven
---by both the libuv timer (while `vim.wait` is pumping) and explicit
---calls from `refresh` at phase boundaries (where the main thread is
---doing pure Lua work the timer cannot preempt).
function WorktreeOverviewView:_tick_spinner()
  if not self._spinner_start then
    return
  end
  local elapsed_ms = math.floor((vim.uv.hrtime() - self._spinner_start) / 1e6)
  self:paint_placeholder(self._spinner_frame, elapsed_ms)
  self._spinner_frame = self._spinner_frame + 1
  vim.cmd("redraw")
end

---Start a libuv timer that calls `_tick_spinner` every `SPINNER_INTERVAL_MS`
---while `refresh` is blocked in `vim.wait`. `refresh` also ticks explicitly
---between phases, so a `render` pass that outlives the last timer-driven
---tick does not freeze on a stale frame.
function WorktreeOverviewView:_start_spinner()
  if self._spinner_timer then
    return
  end
  self._spinner_start = vim.uv.hrtime()
  self._spinner_frame = 0
  local timer = assert(vim.uv.new_timer())
  self._spinner_timer = timer
  timer:start(
    SPINNER_INTERVAL_MS,
    SPINNER_INTERVAL_MS,
    vim.schedule_wrap(function()
      if self._spinner_timer ~= timer then
        return
      end
      self:_tick_spinner()
    end)
  )
end

function WorktreeOverviewView:_stop_spinner()
  local timer = self._spinner_timer
  if not timer then
    return
  end
  self._spinner_timer = nil
  self._spinner_start = nil
  timer:stop()
  if not timer:is_closing() then
    timer:close()
  end
end

---@override
function WorktreeOverviewView:post_open()
  -- Force a redraw so the placeholder reaches the screen before
  -- `refresh` blocks on its synchronous git probes. Without this, nvim
  -- defers the new tabpage's first draw to the next event-loop return
  -- (well after refresh), so the user sees a frozen UI for the scan.
  vim.cmd("redraw")

  -- Emit `worktree_overview_opened` before the initial refresh so the
  -- lifecycle order a subscriber sees is `opened` then `refreshed`.
  -- The view is still being populated at this point (`self.ready` is
  -- false and `self.entries` is nil), but the handle alone is enough
  -- to prep per-view state; data arrives on the first
  -- `worktree_overview_refreshed`.
  DiffviewGlobal.emitter:emit("worktree_overview_opened", self)

  self:_start_spinner()
  local ok, err = pcall(function()
    self:refresh()
  end)
  self:_stop_spinner()
  if not ok then
    error(err)
  end
  self.ready = true
end

---Fire a batch of jobs concurrently and wait for all of them. The main
---thread blocks inside each `job:sync()`, but libuv keeps every other job
---running during the wait, so the batch is bounded by the slowest single
---call rather than their sum.
---@param jobs diffview.Job[]
---@param yield_between? boolean # When true, yield 1ms to the event loop
---  between syncs so a running spinner's scheduled callbacks drain. Omit
---  for refreshes with no spinner (e.g., `refresh_files`), so they don't
---  pay for a UI update that never happens.
local function run_batch(jobs, yield_between)
  if #jobs == 0 then
    return
  end
  Job.start_all(jobs)
  for _, j in ipairs(jobs) do
    j:sync()
    if yield_between then
      -- Yield to the event loop so the spinner timer's scheduled callback
      -- can run. Without this, when a `j:sync` returns immediately (the
      -- job finished during an earlier sync's `vim.wait`), the next sync
      -- starts before any main-loop iteration, scheduled callbacks pile
      -- up, and the user sees a stale spinner frame.
      vim.wait(1)
    end
  end
end

---Pull the worktree list from the adapter, collect per-worktree stats, and
---redraw the buffer. Runs two parallel batches: a shared base-resolution
---batch (5 `rev-parse` probes total, since linked worktrees share the ref
---database) then a stats batch (3 probes per non-bare worktree with the
---resolved base baked in). Everything in a batch runs concurrently;
---worktrees are not resolved serially.
function WorktreeOverviewView:refresh()
  local profile = new_profiler()
  local entries = self.adapter:worktree_list()
  profile("worktree_list")
  if entries == nil then
    -- Keep the previous entries so a transient failure doesn't flash the
    -- view to empty, and distinguish failure from a genuinely empty list.
    utils.err("Failed to query worktree list.")
    self:render()
    return
  end
  local cfg = config.get_config().worktree_overview or {}

  -- Phase 1: resolve the default comparison base. Linked worktrees share
  -- the ref database, so `origin/HEAD`, `origin/main`, and friends are the
  -- same lookup in every worktree; one batch of probes (run against the
  -- first non-bare worktree) therefore answers for every row. A `base`
  -- override in config bypasses the probes entirely.
  local base_jobs = {}
  local base_parser
  local probe_cwd
  for _, e in ipairs(entries) do
    if not e.is_bare then
      probe_cwd = e.path
      break
    end
  end
  if not cfg.base and probe_cwd then
    local jobs, parse = self.adapter:build_default_base_probe_jobs(probe_cwd)
    base_parser = parse
    for _, j in ipairs(jobs) do
      base_jobs[#base_jobs + 1] = j
    end
  end
  profile("probes_built")
  local yield_between = self._spinner_start ~= nil
  run_batch(base_jobs, yield_between)
  self:_tick_spinner()
  profile("base_batch")

  local base = cfg.base or (base_parser and base_parser()) or nil

  -- Phase 2: with the shared base in hand, batch the three stats probes
  -- per worktree. Phase 2 cannot overlap phase 1 because each stats probe
  -- takes the resolved base as a CLI argument.
  local stats_jobs = {}
  local stats_parsers = {}
  for _, e in ipairs(entries) do
    if not e.is_bare then
      local jobs, parse = self.adapter:build_stats_probe_jobs(e.path, base)
      stats_parsers[e.path] = parse
      for _, j in ipairs(jobs) do
        stats_jobs[#stats_jobs + 1] = j
      end
    end
  end
  run_batch(stats_jobs, yield_between)
  self:_tick_spinner()
  profile("stats_batch")

  for _, e in ipairs(entries) do
    local parse = stats_parsers[e.path]
    if parse then
      e.stats = parse()
    end
  end
  self:_tick_spinner()
  profile("stats_parse")

  self.entries = entries
  self:render()
  profile("render")
  DiffviewGlobal.emitter:emit("worktree_overview_refreshed", self, entries)

  -- Resolve the status column asynchronously. Providers run concurrently
  -- across all entries via `collect_statuses`; any blocking work they do
  -- should be off the main loop (shell-outs, `/proc` scans, HTTP) and
  -- fed back through `done`. Deferring the batch by one tick keeps the
  -- overview visible with the previous `_status_by_path` in place, so a
  -- repeat refresh never momentarily blanks the column and a misbehaving
  -- synchronous provider still cannot freeze the first paint.
  local epoch = (self._status_epoch or 0) + 1
  self._status_epoch = epoch
  vim.schedule(function()
    if not (self.bufnr and api.nvim_buf_is_valid(self.bufnr)) then
      return
    end
    collect_statuses(entries, function(by_path)
      if self._status_epoch ~= epoch then
        return
      end
      if not (self.bufnr and api.nvim_buf_is_valid(self.bufnr)) then
        return
      end
      self._status_by_path = by_path
      self:render()
      profile("render:deferred")
    end)
  end)
end

---Highlight group names that pass `nvim_buf_set_extmark` without
---emitting E5248/E669 at render time: letters, digits, `_`, `@`, `.`,
---`-`; must not start with a digit. The render path does not `pcall`
---around extmark creation, and those vim errors fire outside the
---provider's own `pcall`, so an unvalidated `hl` from a buggy provider
---would spam `:messages` on every refresh.
---@param name string
---@return boolean
local function is_valid_hl_group_name(name)
  return name:match("^[%a_@.%-][%w_@.%-]*$") ~= nil
end

---Normalise a provider's `done(result)` payload to a segment list (or
---nil to skip). A plain string becomes a single-segment list; a segment
---list is cleaned up in place (drop empty segments, flatten newlines,
---drop malformed highlight names).
---@param result WorktreeOverviewView.StatusResult
---@return WorktreeOverviewView.StatusSegments?
local function normalize_status_result(result)
  -- `nvim_buf_set_lines` rejects any embedded `\n` with E5086. Flatten
  -- `\r` and `\n` to spaces defensively so a provider that leaks a
  -- trailing newline from a shell call, or returns a multi-line
  -- summary, cannot crash the render.
  if type(result) == "string" then
    if result == "" then
      return nil
    end
    return { { text = (result:gsub("[\r\n]+", " ")) } }
  end
  if type(result) ~= "table" then
    return nil
  end
  local segments = {}
  for _, seg in ipairs(result) do
    if type(seg) == "table" and type(seg.text) == "string" and seg.text ~= "" then
      local text = seg.text:gsub("[\r\n]+", " ")
      local hl = nil
      if type(seg.hl) == "string" and is_valid_hl_group_name(seg.hl) then
        hl = seg.hl
      end
      segments[#segments + 1] = { text = text, hl = hl }
    end
  end
  if #segments == 0 then
    return nil
  end
  return segments
end

---Run every registered status provider against each entry concurrently and
---call `done(by_path)` once the batch has settled. The batch settles when
---every provider × entry pair reports a result, OR when `STATUS_TIMEOUT_MS`
---has elapsed; late reports after that are dropped on the floor.
---
---`by_path[path]` is the concatenated segment list for each entry (empty
---list when no provider contributed a non-empty result). Each segment is
---`{ text = <string>, hl? = <group> }`; multi-provider results are joined
---with a text-only `" "` separator segment so the visual gap matches the
---plain-string join used before the segment contract existed.
---
---Provider invocation is pcall-wrapped: a provider that errors synchronously
---is treated as if it had called `done(nil)` and never stalls the batch.
---Multiple `done` calls from the same provider are ignored.
---@param entries GitAdapter.WorktreeEntry[]
---@param done fun(by_path: table<string, WorktreeOverviewView.StatusSegments>)
function collect_statuses(entries, done)
  local by_path = {}
  local pending = #entries * #status_providers
  if pending == 0 then
    for _, e in ipairs(entries) do
      by_path[e.path] = {}
    end
    done(by_path)
    return
  end

  -- Indexed by provider slot so `finalize` can concatenate in registration
  -- order regardless of which provider's `done` fires first; concurrent
  -- completion order must not reorder the status column.
  local n_providers = #status_providers
  local slots_by_path = {}
  for _, e in ipairs(entries) do
    slots_by_path[e.path] = {}
  end

  local settled = false
  local timeout_timer

  local function finalize()
    if settled then
      return
    end
    settled = true
    if timeout_timer then
      timeout_timer:close()
    end
    for _, e in ipairs(entries) do
      local slots = slots_by_path[e.path]
      -- Flatten each entry's per-provider segment lists into a single
      -- segment stream, inserting a space-only separator segment between
      -- consecutive providers so the visual gap matches the plain-string
      -- `" "` join we used before.
      local out = {}
      for i = 1, n_providers do
        local segs = slots[i]
        if segs then
          if #out > 0 then
            out[#out + 1] = { text = " " }
          end
          for _, seg in ipairs(segs) do
            out[#out + 1] = seg
          end
        end
      end
      by_path[e.path] = out
    end
    done(by_path)
  end

  local function on_result(path, idx, result)
    if settled then
      return
    end
    local segments = normalize_status_result(result)
    if segments then
      slots_by_path[path][idx] = segments
    end
    pending = pending - 1
    if pending == 0 then
      finalize()
    end
  end

  -- Arm the timeout guard before dispatch so a provider that calls `done`
  -- synchronously (completing the batch inside the dispatch loop) can close
  -- the timer from inside `finalize` and not leak a libuv handle.
  timeout_timer = vim.uv.new_timer()
  if timeout_timer then
    timeout_timer:start(STATUS_TIMEOUT_MS, 0, function()
      vim.schedule(finalize)
    end)
  end

  for _, e in ipairs(entries) do
    local path = e.path
    for idx, fn in ipairs(status_providers) do
      local called = false
      local function done_cb(result)
        if called then
          return
        end
        called = true
        -- Providers may call `done` from a libuv thread (`vim.uv` callbacks
        -- run in a fast context). Serialize the update onto the main loop
        -- so `slots_by_path` writes and the eventual `done(by_path)` never
        -- race the view's render path.
        if vim.in_fast_event() then
          vim.schedule(function()
            on_result(path, idx, result)
          end)
        else
          on_result(path, idx, result)
        end
      end
      local ok = pcall(fn, e, done_cb)
      if not ok and not called then
        -- Provider errored on invocation without ever calling `done`. Count
        -- it as a `nil` return so the batch can settle.
        done_cb(nil)
      end
    end
  end
end

---Pick the branch-column text and highlight for one entry.
---@param e GitAdapter.WorktreeEntry
---@param is_current boolean
---@return string label
---@return string hl
local function branch_label(e, is_current)
  if e.is_bare then
    return "(bare)", HL.bare
  end
  if e.is_detached then
    return ("(detached %s)"):format((e.head or ""):sub(1, 7)), HL.detached
  end
  return e.branch or "(unknown)", is_current and HL.branch_cur or HL.branch
end

---Byte length of the longest `/`-aligned prefix shared by every entry
---path (so no row ever shows a split basename). Returns 0 when there is
---nothing worth stripping; `path:sub(len + 1)` then yields the original
---path, so callers need no special case.
---@param entries GitAdapter.WorktreeEntry[]
---@return integer
local function common_dir_prefix_len(entries)
  if #entries < 2 then
    return 0
  end
  local first = entries[1].path
  local n = #first
  for i = 2, #entries do
    local other = entries[i].path
    local m = math.min(n, #other)
    local j = 0
    while j < m and first:byte(j + 1) == other:byte(j + 1) do
      j = j + 1
    end
    n = j
    if n == 0 then
      return 0
    end
  end
  -- Trim back to the last `/` so a split dir name is never shown. A match
  -- at position 1 is the Unix root `/`, and a match immediately after a
  -- `:` is a Windows drive-letter root like `C:/`; in either case the
  -- common prefix is just a filesystem root, so stripping it would turn
  -- absolute paths into relative ones (and leave a `/`-only entry empty).
  local sep = first:sub(1, n):find("/[^/]*$")
  if not sep or sep == 1 or first:sub(sep - 1, sep - 1) == ":" then
    return 0
  end
  return sep
end

---Measure the per-column widths needed to align every visible row. Numeric
---columns are measured as digit counts; the branch column is measured by
---display width so that double-wide chars don't break alignment. Pass
---`status_by_path` (nil when no status provider is registered) and the
---status column is sized to the widest resolved string across entries.
---@param entries GitAdapter.WorktreeEntry[]
---@param status_by_path? table<string, WorktreeOverviewView.StatusSegments>
---@return table
local function compute_widths(entries, status_by_path)
  local w = {
    branch = 1,
    status = 0,
    ahead = 1,
    behind = 1,
    files = 1,
    ins = 1,
    dels = 1,
    staged = 1,
    unstaged = 1,
    untracked = 1,
  }
  for _, e in ipairs(entries) do
    local label = branch_label(e, false)
    w.branch = math.max(w.branch, vim.fn.strdisplaywidth(label))
    if status_by_path then
      local segments = status_by_path[e.path]
      local text = ""
      if segments then
        for _, seg in ipairs(segments) do
          text = text .. seg.text
        end
      end
      w.status = math.max(w.status, vim.fn.strdisplaywidth(text))
    end
    if e.stats then
      w.ahead = math.max(w.ahead, #tostring(e.stats.ahead))
      w.behind = math.max(w.behind, #tostring(e.stats.behind))
      w.files = math.max(w.files, #tostring(e.stats.changed_files))
      w.ins = math.max(w.ins, #tostring(e.stats.insertions))
      w.dels = math.max(w.dels, #tostring(e.stats.deletions))
      w.staged = math.max(w.staged, #tostring(e.stats.staged))
      w.unstaged = math.max(w.unstaged, #tostring(e.stats.unstaged))
      w.untracked = math.max(w.untracked, #tostring(e.stats.untracked))
      -- Reserve the trio's columns both when a dirty count is non-zero AND
      -- when a status probe errored on this row. Without the second
      -- condition an all-clean batch where one row's `git status` failed
      -- would leave `trio_w = 0`, so `push_stats_cells` returns before
      -- it can render the `status_unknown` markers, and the row visually
      -- claims a clean worktree the resolver could not actually confirm.
      if
        e.stats.staged > 0
        or e.stats.unstaged > 0
        or e.stats.untracked > 0
        or vim.tbl_contains(e.stats.errors, "status")
      then
        w.any_dirty = true
      end
    end
  end
  return w
end

---Push a `{text, hl?}` segment onto the current line and record its byte
---range as a highlight on `data.hl`. Byte offsets (not display width) are
---correct here because extmarks address bytes.
---@param ctx { data: RenderData, line_idx: integer, line: string[], col: integer }
---@param text string
---@param hl? string
local function push(ctx, text, hl)
  if text == "" then
    return
  end
  if hl then
    ctx.data.hl[#ctx.data.hl + 1] = {
      group = hl,
      line_idx = ctx.line_idx,
      first = ctx.col,
      last = ctx.col + #text,
    }
  end
  ctx.line[#ctx.line + 1] = text
  ctx.col = ctx.col + #text
end

---@param ctx table
---@param n integer # Number of spaces; nil-safe clamp to zero.
local function pad(ctx, n)
  if n and n > 0 then
    push(ctx, string.rep(" ", n))
  end
end

---Probe failed: real count unknown. Visually loud so a stale probe can't
---pass for a clean row.
local UNKNOWN = "×"

---The question doesn't apply (e.g., diff cells on a row whose
---`base...HEAD` has no merge base). Quieter than `UNKNOWN` since nothing
---broke.
local NA = "·"

---@param marker? string # `UNKNOWN`, `NA`, or nil for "render the number".
---@param n integer
---@param hl string
---@return string text, integer width, string hl
local function fmt_cell(marker, n, hl)
  if marker then
    return marker, 1, HL.dim
  end
  local s = tostring(n)
  return s, #s, hl
end

---Push the ahead/behind/files/+ins/-dels run and the staged/unstaged/
---untracked run for one entry.
---@param ctx table
---@param e GitAdapter.WorktreeEntry
---@param w table
local function push_stats_cells(ctx, e, w)
  -- Display-column total of the dirty trio and the branch/diff run,
  -- including the inter-cell gaps that `push_stats_cells` emits around
  -- the arrows, 'f' suffix, and +/- prefixes. The arrows are 3 bytes but
  -- 1 display column each, so byte counts and display columns diverge in
  -- the populated row; this function pads by display column.
  local trio_w = w.any_dirty and (w.staged + 2 + w.unstaged + 2 + w.untracked + 2) or 0

  if e.is_bare or not e.stats then
    local blank = (w.ahead + 2) + (w.behind + 3) + (w.files + 3) + (w.ins + 2) + (w.dels + 3)
    pad(ctx, blank + trio_w)
    return
  end
  local s = e.stats ---@cast s GitAdapter.WorktreeStats

  -- Nil base means probes were skipped; without a marker the row would
  -- read as clean. Diff has the extra `no_merge_base` outcome.
  local branch_marker = (s.base == nil or vim.tbl_contains(s.errors, "rev-list")) and UNKNOWN or nil
  local diff_marker
  if s.base == nil or vim.tbl_contains(s.errors, "diff") then
    diff_marker = UNKNOWN
  elseif s.no_merge_base then
    diff_marker = NA
  end
  local status_unknown = vim.tbl_contains(s.errors, "status")

  local text, cw, hl
  text, cw, hl = fmt_cell(branch_marker, s.ahead, HL.counter)
  pad(ctx, w.ahead - cw)
  push(ctx, "↑", HL.arrow)
  push(ctx, text, hl)
  push(ctx, " ")

  text, cw, hl = fmt_cell(branch_marker, s.behind, HL.counter)
  pad(ctx, w.behind - cw)
  push(ctx, "↓", HL.arrow)
  push(ctx, text, hl)
  push(ctx, "  ")

  text, cw, hl = fmt_cell(diff_marker, s.changed_files, HL.counter)
  pad(ctx, w.files - cw)
  push(ctx, text, hl)
  push(ctx, "f", HL.files_suffix)
  push(ctx, "  ")

  text, cw, hl = fmt_cell(diff_marker, s.insertions, HL.insertions)
  pad(ctx, w.ins - cw)
  push(ctx, "+" .. text, hl)
  push(ctx, " ")

  text, cw, hl = fmt_cell(diff_marker, s.deletions, HL.deletions)
  pad(ctx, w.dels - cw)
  push(ctx, "-" .. text, hl)
  push(ctx, "  ")

  -- Dirty trio (`<n>s <n>u <n>?`, mirroring the git-status trio): pad
  -- past it entirely for a clean row; otherwise show all three with
  -- zero components dim so the user can tell at a glance which kind of
  -- dirt is present. When the batch has no dirty rows at all, `trio_w`
  -- is zero and this pad is a no-op. When the status probe errored the
  -- counts are not meaningful, so render unknown markers in place of
  -- zeros rather than claiming a clean row.
  if trio_w == 0 then
    return
  end
  if not status_unknown and s.staged == 0 and s.unstaged == 0 and s.untracked == 0 then
    pad(ctx, trio_w)
    return
  end
  local function dirty(count, width, hl_known, suffix)
    local marker = status_unknown and UNKNOWN or nil
    local t, w1, h = fmt_cell(marker, count, count > 0 and hl_known or HL.dim)
    pad(ctx, width - w1)
    push(ctx, t, h)
    push(ctx, suffix, h)
    push(ctx, " ")
  end
  dirty(s.staged, w.staged, HL.staged, "s")
  dirty(s.unstaged, w.unstaged, HL.unstaged, "u")
  dirty(s.untracked, w.untracked, HL.untracked, "?")
end

---Build the coloured, aligned buffer contents using the project's
---renderer. Each entry becomes a single row with these columns, left to
---right: cursor marker, branch label, branch state (ahead / behind /
---files / insertions / deletions), dirty counts, path. Numeric columns
---right-align to the widest value across entries, so the rows stack
---visually.
function WorktreeOverviewView:render()
  if not (self.bufnr and api.nvim_buf_is_valid(self.bufnr)) then
    return
  end
  local profile = new_profiler()

  self.render_data = self.render_data or renderer.RenderData("diffview-worktree-overview")
  local data = self.render_data ---@cast data RenderData
  data:clear()

  local cwd_top = self.cwd_path
  local cfg = config.get_config().worktree_overview or {}
  local has_status = #status_providers > 0

  -- Hide bare worktrees by default; `enter_selected` would reject them
  -- anyway. `self.entries` is left intact so callers that iterate it see
  -- every worktree; `_visible_entries` is what the cursor maps against.
  local visible = {}
  for _, e in ipairs(self.entries) do
    if cfg.include_bare or not e.is_bare then
      visible[#visible + 1] = e
    end
  end
  self._visible_entries = visible

  if #visible == 0 then
    data.lines = { "(no worktrees)" }
    renderer.render(self.bufnr, data)
    return
  end

  local w = compute_widths(visible, has_status and self._status_by_path or nil)
  local prefix_len = common_dir_prefix_len(visible)
  profile("render.widths")

  for i, e in ipairs(visible) do
    local is_current = cwd_top and e.path == cwd_top or false
    local ctx = { data = data, line_idx = i - 1, line = {}, col = 0 }

    push(ctx, is_current and "* " or "  ", is_current and HL.cursor_marker or nil)

    local label, label_hl = branch_label(e, is_current)
    push(ctx, label, label_hl)
    pad(ctx, w.branch - vim.fn.strdisplaywidth(label))
    push(ctx, "  ")

    -- Omit the status column entirely when no provider is registered so
    -- the stock view does not render dead space.
    if has_status then
      -- Resolved in `refresh`; the nil fallback covers a re-render
      -- after a transient `worktree_list` failure that returned before
      -- the map was populated. Each segment carries its own highlight
      -- so a provider can colour a glyph differently from its label.
      local segments = (self._status_by_path or {})[e.path] or {}
      local total = ""
      for _, seg in ipairs(segments) do
        push(ctx, seg.text, seg.hl or HL.status)
        total = total .. seg.text
      end
      pad(ctx, w.status - vim.fn.strdisplaywidth(total))
      push(ctx, "  ")
    end

    push_stats_cells(ctx, e, w)
    push(ctx, " ")
    push(ctx, e.path:sub(prefix_len + 1), HL.path)

    data.lines[i] = table.concat(ctx.line)
  end
  profile("render.rows")

  renderer.render(self.bufnr, data)
  profile("render.renderer")
end

---Install the user's `keymaps.worktree_overview` block on the overview
---buffer. Each entry is `{ mode, lhs, rhs, opts? }` matching the shape of
---every other panel in diffview. The default rhs values are action stubs
---that emit on the current view's emitter, which `init_event_listeners`
---routes to the methods on this view.
function WorktreeOverviewView:bind_keys()
  local conf = require("diffview.config").get_config()
  local default_opt = { buffer = self.bufnr, nowait = true, silent = true }
  for _, mapping in ipairs(conf.keymaps.worktree_overview or {}) do
    local opt = vim.tbl_extend("force", default_opt, mapping[4] or {}, { buffer = self.bufnr })
    vim.keymap.set(mapping[1], mapping[2], mapping[3], opt)
  end
end

---Open a DiffView scoped to the worktree on the cursor line.
---Builds a fresh git adapter at that worktree's toplevel so base probing
---sees that worktree's refs (branch state can differ across worktrees),
---then delegates to `diffview.open`, passing the Git-resolved worktree path
---as `literal_cpath` so bracketed names aren't re-expanded as globs by the
---`-C` flag parser. When a default base
---resolves, the diff is scoped to `<base>...HEAD` (merge-base to HEAD) so
---only commits unique to the branch show up; otherwise the DiffView opens
---with no rev arg, falling back to working-tree-vs-HEAD.
function WorktreeOverviewView:enter_selected()
  -- Read from the current window, not the cached `self.winid`, so a split
  -- that leaves the overview buffer in a different window doesn't crash
  -- with "Invalid window id" when the original window is closed.
  local lnum = api.nvim_win_get_cursor(0)[1]
  local entry = (self._visible_entries or self.entries)[lnum]
  if not entry then
    utils.info("No worktree on this line.")
    return
  end
  if entry.is_bare then
    utils.err("Cannot open a DiffView on a bare worktree.")
    return
  end
  if entry.is_prunable then
    local msg = "Cannot open a DiffView on a prunable worktree: " .. entry.path
    if entry.prune_reason then
      msg = msg .. " (" .. entry.prune_reason .. ")"
    end
    utils.err(msg)
    return
  end

  local cfg = config.get_config().worktree_overview or {}
  local GitAdapter = require("diffview.vcs.adapters.git").GitAdapter
  local target = GitAdapter({
    toplevel = entry.path,
    cpath = entry.path,
    path_args = {},
  })

  local base = cfg.base or target:resolve_default_base()
  -- Pin the dispatch to Git. The overview is strictly a Git feature and
  -- the rev arg we build below is Git-shorthand (`<base>...HEAD`), so
  -- `diffview.open` must not re-select a Jujutsu / Hg / P4 adapter in a
  -- colocated repo (which `preferred_adapter = "jj"` would otherwise do).
  local args = { "--adapter=git" }
  if base then
    -- If `HEAD` is reachable from `base` (equal, or behind it with no unique
    -- commits), the `base...HEAD` range collapses to empty AND the DiffView
    -- hides any staged/unstaged working-tree changes behind the empty
    -- revision view. Drop the rev arg so the DiffView falls through to
    -- working-tree-vs-HEAD, which still surfaces uncommitted work. The
    -- sha-equality form of this check caught `HEAD == base` but missed the
    -- ancestor case; `merge-base --is-ancestor` catches both.
    local _, ancestor_code = target:exec_sync({ "merge-base", "--is-ancestor", "HEAD", base }, {
      cwd = entry.path,
      log_opt = { label = "WorktreeOverviewView:enter_selected", debug_level = 1 },
    })
    -- Exit 0: HEAD is an ancestor of (or equal to) base; drop the rev arg.
    -- Exit 1: HEAD has unique commits; append the usual review scope.
    -- Any other exit (typically 128): git could not resolve `base` or `HEAD`;
    -- warn and drop the rev arg so DiffView falls through to working-tree
    -- rather than failing downstream on an unresolvable `base...` range.
    if ancestor_code == 1 then
      -- `A...` is git shorthand for `A...HEAD`: commits reachable from HEAD
      -- but not from the merge-base with `A`. Matches the usual review scope.
      table.insert(args, base .. "...")
    elseif ancestor_code ~= 0 then
      utils.warn(
        "Could not compare `"
          .. base
          .. "` to HEAD in "
          .. entry.path
          .. "; showing working-tree changes only. Check `worktree_overview.base`."
      )
    end
  else
    -- No resolvable base means a branch whose unique work is all committed
    -- (clean worktree, no `origin/HEAD` / `main` / `master`) opens into an
    -- empty-looking working-tree view. Warn so the user can set
    -- `worktree_overview.base` to override instead of staring at an empty
    -- panel wondering where their commits went.
    utils.warn(
      "No comparison base resolved for "
        .. entry.path
        .. "; showing working-tree changes only. Set `worktree_overview.base` to override."
    )
  end

  -- Emit before dispatching so a subscriber can prepare per-worktree state
  -- (focus a session, re-arm a status provider) in time for the DiffView.
  DiffviewGlobal.emitter:emit("worktree_overview_entered", self, entry)

  require("diffview").open(args, entry.path)
end

---@override
function WorktreeOverviewView:close()
  if self._on_status_refresh then
    DiffviewGlobal.emitter:off(self._on_status_refresh, "refresh_worktree_overview_status")
    self._on_status_refresh = nil
  end
  if self.bufnr and api.nvim_buf_is_valid(self.bufnr) then
    pcall(api.nvim_buf_delete, self.bufnr, { force = true })
  end
  View.close(self)
end

M.WorktreeOverviewView = WorktreeOverviewView

return M
