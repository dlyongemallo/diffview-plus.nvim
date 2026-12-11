-- Diff and hunk computation for `connector_ribbons.lua`. Exposes
-- `parse_diffopt`, `diffopt_has_filler`, `diffopt_linematch_entry`, and
-- `compute_hunks_from_lines`, reproducing Neovim `diff.c`'s incremental
-- multi-buffer block merging and 3-/4-way `linematch` dynamic programming
-- on top of `vim.text.diff` / `vim.diff`.

local bit = require("bit")

local M = {}

-- `vim.text.diff` was added in Nvim 0.12; fall back to `vim.diff` on 0.10 to 0.11.
---@diagnostic disable-next-line: deprecated
local vim_diff = (vim.text and vim.text.diff) or vim.diff

---@return boolean
local function diffopt_has_filler()
  return vim.tbl_contains(vim.split(vim.o.diffopt, ",", { trimempty = true }), "filler")
end

---@return string?
local function diffopt_linematch_entry()
  for _, item in ipairs(vim.split(vim.o.diffopt, ",", { trimempty = true })) do
    if item:sub(1, 10) == "linematch:" then
      return item
    end
  end
  return nil
end

---Parse global `'diffopt'` into options accepted by `vim.diff`, plus a boolean
---indicating whether `icase` is active (handled outside `vim.diff`).
---@param diffopt_str? string
---@return table opts
---@return boolean icase
local function parse_diffopt(diffopt_str)
  local opts = { result_type = "indices", indent_heuristic = false }
  local icase = false
  local raw = diffopt_str ~= nil and diffopt_str or vim.o.diffopt
  for _, item in ipairs(vim.split(raw, ",", { trimempty = true })) do
    local key, val = item:match("^([%w_-]+):(.+)$")
    if key == "algorithm" then
      opts.algorithm = val
    elseif key == "linematch" then
      opts.linematch = tonumber(val)
    elseif item == "indent-heuristic" then
      opts.indent_heuristic = true
    elseif item == "iwhite" then
      opts.ignore_whitespace_change = true
    elseif item == "iwhiteall" then
      opts.ignore_whitespace = true
    elseif item == "iwhiteeol" then
      opts.ignore_whitespace_change_at_eol = true
    elseif item == "iblank" then
      opts.ignore_blank_lines = true
    elseif item == "icase" then
      icase = true
    end
  end
  return opts, icase
end

---Lowercase a list of lines using Neovim-compatible case folding for `icase`.
---@param lines string[]
---@return string[]
local function normalize_case(lines)
  local out = {}
  for i, line in ipairs(lines) do
    if line:find("[\128-\255]") then
      out[i] = vim.fn.tolower(line)
    else
      out[i] = line:lower()
    end
  end
  return out
end

---Normalise horizontal whitespace in `line` according to active `'diffopt'`
---whitespace-ignore flags (`iwhiteall`, `iwhite`, `iwhiteeol`), matching `xdiff`.
---@param line string
---@param opts? table
---@return string
local function normalize_line_ws(line, opts)
  if not opts then
    return line
  end
  if opts.ignore_whitespace then
    return (line:gsub("[ \t\r]+", ""))
  elseif opts.ignore_whitespace_change then
    -- `iwhite` collapses runs of spaces/tabs to a single space and strips
    -- trailing whitespace, matching Neovim's `diff_cmp`.
    return (line:gsub("[ \t\r]+$", ""):gsub("[ \t\r]+", " "))
  elseif opts.ignore_whitespace_change_at_eol then
    return (line:gsub("[ \t\r]+$", ""))
  end
  return line
end

---@param opts? table
---@return boolean
local function has_ws_ignore(opts)
  return opts ~= nil
    and (
      opts.ignore_whitespace == true
      or opts.ignore_whitespace_change == true
      or opts.ignore_whitespace_change_at_eol == true
    )
end

---@param lines string[][]
---@param first integer
---@param first_range { start: integer, count: integer }
---@param second integer
---@param second_range { start: integer, count: integer }
---@param opts? table
---@return boolean
local function same_lines(lines, first, first_range, second, second_range, opts)
  if first_range.count ~= second_range.count then
    return false
  end
  local ws = has_ws_ignore(opts)
  for offset = 0, first_range.count - 1 do
    local l1 = lines[first][first_range.start + offset]
    local l2 = lines[second][second_range.start + offset]
    if ws then
      l1 = normalize_line_ws(l1 or "", opts)
      l2 = normalize_line_ws(l2 or "", opts)
    end
    if l1 ~= l2 then
      return false
    end
  end
  return true
end

---Count leading lines in `block[index]` that Neovim highlights as `DiffChange`
---rather than `DiffAdd`.
---@param block table<integer, { start: integer, count: integer }>
---@param index integer
---@param lines string[][]
---@param opts? table
---@return integer
local function changed_count(block, index, lines, opts)
  local longest = 0
  local same = true
  for other, other_range in pairs(block) do
    if other ~= index and other_range.count > 0 then
      if other_range.count > longest then
        longest = other_range.count
      end
      same = same and same_lines(lines, index, block[index], other, other_range, opts)
    end
  end
  return same and 0 or math.min(block[index].count, longest)
end

---Split one merged diff block between buffer indices `left` and `right` into
---hunks matching Neovim's `DiffChange` / `DiffAdd` line highlights.
---@param block table<integer, { start: integer, count: integer }>
---@param left integer
---@param right integer
---@param lines string[][]
---@param opts? table
---@return diffview.RibbonHunk[]
local function hunks_between(block, left, right, lines, opts)
  local lr, rr = block[left], block[right]
  if lr.count == 0 and rr.count == 0 then
    return {}
  end

  local lc = changed_count(block, left, lines, opts)
  local rc = changed_count(block, right, lines, opts)

  -- Both sides hold identical lines that differ only from a third buffer.
  if lc == 0 and rc == 0 and lr.count > 0 and rr.count > 0 then
    return {
      {
        kind = "add",
        left_start = lr.start,
        left_count = lr.count,
        right_start = rr.start,
        right_count = rr.count,
      },
    }
  end

  local out = {}
  if lc > 0 or rc > 0 then
    out[#out + 1] = {
      kind = "change",
      left_start = lc > 0 and lr.start or lr.start - 1,
      left_count = lc,
      right_start = rc > 0 and rr.start or rr.start - 1,
      right_count = rc,
    }
  end

  local la = lr.count - lc
  local ra = rr.count - rc
  if la > 0 then
    out[#out + 1] = {
      kind = "delete",
      left_start = lr.start + lc,
      left_count = la,
      right_start = rr.start + rc - 1,
      right_count = 0,
    }
  end
  if ra > 0 then
    out[#out + 1] = {
      kind = "add",
      left_start = lr.start + lc - 1,
      left_count = 0,
      right_start = rr.start + rc,
      right_count = ra,
    }
  end

  return out
end

---Convert one raw `vim.diff(..., { result_type = "indices" })` entry into ribbon
---hunks while preserving `linematch` sub-hunk alignment boundaries.
---@param sa integer
---@param ca integer
---@param sb integer
---@param cb integer
---@param out diffview.RibbonHunk[]
local function append_two_way_entry(sa, ca, sb, cb, out)
  if ca == 0 and cb > 0 then
    out[#out + 1] = {
      kind = "add",
      left_start = sa,
      left_count = 0,
      right_start = sb,
      right_count = cb,
    }
  elseif ca > 0 and cb == 0 then
    out[#out + 1] = {
      kind = "delete",
      left_start = sa,
      left_count = ca,
      right_start = sb,
      right_count = 0,
    }
  elseif ca > 0 and cb > 0 then
    local common = math.min(ca, cb)
    out[#out + 1] = {
      kind = "change",
      left_start = sa,
      left_count = common,
      right_start = sb,
      right_count = common,
    }
    if ca > common then
      out[#out + 1] = {
        kind = "delete",
        left_start = sa + common,
        left_count = ca - common,
        right_start = sb + common - 1,
        right_count = 0,
      }
    end
    if cb > common then
      out[#out + 1] = {
        kind = "add",
        left_start = sa + common - 1,
        left_count = 0,
        right_start = sb + common,
        right_count = cb - common,
      }
    end
  end
end

---Precompute byte frequency histograms for `lines[range.start .. range.start+range.count-1]`.
---@param lines string[]
---@param range { start: integer, count: integer }
---@return table<integer, integer>[]
local function line_byte_hists(lines, range)
  local hists = {}
  for k = 1, range.count do
    local s = lines[range.start + k - 1] or ""
    local h = {}
    for i = 1, #s do
      local b = s:byte(i)
      h[b] = (h[b] or 0) + 1
    end
    hists[k] = h
  end
  return hists
end

---Count shared bytes between two line histograms (matching Neovim's
---`linematch.c` character-overlap heuristic).
---@param h1 table<integer, integer>
---@param h2 table<integer, integer>
---@return integer
local function matched_char_count(h1, h2)
  local total = 0
  for b, c1 in pairs(h1) do
    local c2 = h2[b]
    if c2 then
      total = total + (c1 < c2 and c1 or c2)
    end
  end
  return total
end
local LINEMATCH_MAX_STATES = 15000

---Refine a 3- or 4-buffer diff block with dynamic-programming line alignment
---when `linematch` is enabled and the block has more than two distinct sides.
---@param cmp_lines string[][]
---@param block { start: integer, count: integer }[]
---@param nbuf integer
---@param opts table
---@return { start: integer, count: integer }[][]?
local function linematch_multi_block(cmp_lines, block, nbuf, opts)
  local total_lines = 0
  local active = 0
  local total_states = 1
  local counts = {}
  local strides = {}
  for j = 1, nbuf do
    local c = block[j].count
    counts[j] = c
    total_lines = total_lines + c
    if c > 0 then
      active = active + 1
    end
  end
  if active < 2 or total_lines > opts.linematch then
    return nil
  end
  for j = nbuf, 1, -1 do
    strides[j] = total_states
    total_states = total_states * (counts[j] + 1)
    if total_states > LINEMATCH_MAX_STATES then
      return nil
    end
  end

  local hists = {}
  for j = 1, nbuf do
    hists[j] = line_byte_hists(cmp_lines[j], block[j])
  end

  -- Precompute length-normalised pairwise similarity scores across all pairs of
  -- buffers (matching Neovim's `linematch.c` ratio scoring).
  local pair_scores = {}
  for a = 1, nbuf - 1 do
    pair_scores[a] = {}
    for b = a + 1, nbuf do
      local tbl = {}
      local ca, cb = counts[a], counts[b]
      local sa_off, sb_off = block[a].start - 1, block[b].start - 1
      for ia = 1, ca do
        local row = {}
        local la = cmp_lines[a][sa_off + ia]
        local lena = #la
        local ha = hists[a][ia]
        for ib = 1, cb do
          local lb = cmp_lines[b][sb_off + ib]
          local lenb = #lb
          local mc = matched_char_count(ha, hists[b][ib])
          local denom = lena + lenb
          local ratio = denom > 0 and (2 * mc / denom) or 1
          local exact = la == lb and 1 or 0
          row[ib] = 10 + math.floor(ratio * 1000 + 0.5) + exact * 500
        end
        tbl[ia] = row
      end
      pair_scores[a][b] = tbl
    end
  end

  -- Precompute non-empty advance masks whose active buffers all have lines.
  -- Buffer 1 occupies the MSB (`bit nbuf - 1`) and masks run ascending
  -- `1 .. max_mask` so strict `>` in backward DP breaks ties with smaller
  -- MSB-first masks on earlier rows (matching Neovim's `linematch.c`).
  local masks = {}
  local max_mask = bit.lshift(1, nbuf) - 1
  for m = 1, max_mask do
    local bits = {}
    local delta = 0
    local valid = true
    for j = 1, nbuf do
      if bit.band(m, bit.lshift(1, nbuf - j)) ~= 0 then
        if counts[j] == 0 then
          valid = false
          break
        end
        bits[#bits + 1] = j
        delta = delta + strides[j]
      end
    end
    if valid then
      local nbits = #bits
      local npairs = nbits * (nbits - 1) / 2
      masks[#masks + 1] = {
        mask = m,
        bits = bits,
        nbits = nbits,
        npairs = npairs,
        delta = delta,
      }
    end
  end

  -- Backward DP from `(counts[1], ..., counts[nbuf])` down to `(0, ..., 0)` so
  -- earliest rows resolve ties cleanly and reconstruction walks forward.
  local dp_score = {}
  local dp_next = {}
  local dp_mask = {}
  dp_score[total_states] = 0

  local pos = {}
  for j = 1, nbuf do
    pos[j] = counts[j]
  end

  for idx = total_states, 1, -1 do
    if idx < total_states then
      local best_score = -1
      local best_next = nil
      local best_mask = nil
      for _, entry in ipairs(masks) do
        local bits = entry.bits
        local nbits = entry.nbits
        local ok = true
        for k = 1, nbits do
          local j = bits[k]
          if pos[j] >= counts[j] then
            ok = false
            break
          end
        end
        if ok then
          local next_idx = idx + entry.delta
          local tail = dp_score[next_idx]
          if tail and tail >= 0 then
            local step = 0
            if nbits >= 2 then
              -- Scale mean pairwise similarity by `(nbits - 1)` merged rows so
              -- adding an unrelated buffer dilutes a strong 2-way match instead
              -- of inflating it, while strong 3-/4-way matches stay aligned.
              local sum = 0
              for i1 = 1, nbits - 1 do
                local a = bits[i1]
                local pa = pos[a] + 1
                for i2 = i1 + 1, nbits do
                  local b = bits[i2]
                  sum = sum + pair_scores[a][b][pa][pos[b] + 1]
                end
              end
              step = (nbits - 1) * (sum / entry.npairs)
            end
            if dp_mask[next_idx] == entry.mask then
              step = step + 1
            end
            local cand = step + tail
            if cand > best_score then
              best_score = cand
              best_next = next_idx
              best_mask = entry.mask
            end
          end
        end
      end
      dp_score[idx] = best_score
      dp_next[idx] = best_next
      dp_mask[idx] = best_mask
    end

    -- Decrement `pos` in reverse lexicographic order to match `idx - 1`.
    for j = nbuf, 1, -1 do
      if pos[j] > 0 then
        pos[j] = pos[j] - 1
        break
      else
        pos[j] = counts[j]
      end
    end
  end

  if not dp_score[1] or dp_score[1] < 0 then
    return nil
  end

  local sub_blocks = {}
  local off = {}
  for j = 1, nbuf do
    off[j] = 0
  end
  local open_block = nil
  local open_mask = nil

  local cur = 1
  local ws = has_ws_ignore(opts)
  while cur < total_states do
    local m = dp_mask[cur]
    cur = dp_next[cur]
    local all_same = false
    if m == max_mask then
      all_same = true
      local first_line = cmp_lines[1][block[1].start + off[1]] or ""
      if ws then
        first_line = normalize_line_ws(first_line, opts)
      end
      for j = 2, nbuf do
        local lj = cmp_lines[j][block[j].start + off[j]] or ""
        if ws then
          lj = normalize_line_ws(lj, opts)
        end
        if lj ~= first_line then
          all_same = false
          break
        end
      end
    end

    if all_same then
      open_block = nil
      open_mask = nil
      for j = 1, nbuf do
        off[j] = off[j] + 1
      end
    elseif open_block and open_mask == m then
      for j = 1, nbuf do
        if bit.band(m, bit.lshift(1, nbuf - j)) ~= 0 then
          open_block[j].count = open_block[j].count + 1
          off[j] = off[j] + 1
        end
      end
    else
      local sb = {}
      for j = 1, nbuf do
        local adv = bit.band(m, bit.lshift(1, nbuf - j)) ~= 0
        sb[j] = {
          start = block[j].start + off[j],
          count = adv and 1 or 0,
        }
        if adv then
          off[j] = off[j] + 1
        end
      end
      sub_blocks[#sub_blocks + 1] = sb
      open_block = sb
      open_mask = m
    end
  end

  return sub_blocks
end

---Build multi-buffer diff blocks incrementally against base buffer 1, matching
---Neovim's `src/nvim/diff.c` (`diff_read`) merge and EOF-clamping rules, with
---`linematch` sub-block refinement for both two-sided and multi-sided blocks.
---@param cmp_lines string[][]
---@param texts string[]
---@param opts table
---@return table<integer, { start: integer, count: integer }>[]
local function build_multi_blocks(cmp_lines, texts, opts)
  -- `diff.c` builds the multi-buffer block list from raw `xdiff` hunks without
  -- `linematch`, then aligns lines within blocks afterwards.
  local base_opts = vim.tbl_extend("force", opts, {})
  base_opts.linematch = nil

  local blocks = {}
  for idx = 2, #cmp_lines do
    local indices = vim_diff(texts[1], texts[idx], base_opts) --[[@as integer[][] ]]
    local off = 0
    local p = 1

    local function ensure_idx(dp)
      if dp.lnum[idx] == nil then
        dp.lnum[idx] = dp.lnum[1] + off
        dp.count[idx] = dp.count[1]
      end
    end

    for _, item in ipairs(indices) do
      local f1 = item[2] == 0 and item[1] + 1 or item[1]
      local c1 = item[2]
      local f2 = item[4] == 0 and item[3] + 1 or item[3]
      local c2 = item[4]

      while p <= #blocks and blocks[p].lnum[1] + blocks[p].count[1] < f1 do
        ensure_idx(blocks[p])
        p = p + 1
      end

      if p > #blocks or f1 + c1 < blocks[p].lnum[1] then
        local prev = p > 1 and blocks[p - 1] or nil
        local lnum, count = {}, {}
        for j = 1, idx - 1 do
          local j_off = prev and ((prev.lnum[j] + prev.count[j]) - (prev.lnum[1] + prev.count[1]))
            or 0
          lnum[j] = f1 + j_off
          count[j] = c1
        end
        lnum[idx] = f2
        count[idx] = c2
        table.insert(blocks, p, { lnum = lnum, count = count })
        p = p + 1
      else
        local dp = blocks[p]
        ensure_idx(dp)

        if f1 < dp.lnum[1] then
          local delta = dp.lnum[1] - f1
          for j = 1, idx do
            dp.lnum[j] = dp.lnum[j] - delta
            dp.count[j] = dp.count[j] + delta
          end
        end

        while p + 1 <= #blocks and f1 + c1 >= blocks[p + 1].lnum[1] do
          local nxt = blocks[p + 1]
          local gap = nxt.lnum[1] - (dp.lnum[1] + dp.count[1])
          for j = 1, idx - 1 do
            dp.count[j] = (nxt.lnum[j] + nxt.count[j]) - dp.lnum[j]
          end
          dp.count[idx] = dp.count[idx] + gap + nxt.count[1]
          table.remove(blocks, p + 1)
        end

        if f1 + c1 > dp.lnum[1] + dp.count[1] then
          local delta = (f1 + c1) - (dp.lnum[1] + dp.count[1])
          for j = 1, idx do
            dp.count[j] = dp.count[j] + delta
          end
        end

        dp.count[idx] = dp.count[idx] + (c2 - c1)
        -- The block absorbed hunk `(f2, c2)`, so its span in buffer `idx` must
        -- reach at least `f2 + c2` even if an earlier hunk in this block hit
        -- the EOF clamp before a subsequent deletion reduced `count`.
        local min_c = (f2 + c2) - dp.lnum[idx]
        if dp.count[idx] < min_c then
          dp.count[idx] = min_c
        end
        local max_c = #cmp_lines[idx] - dp.lnum[idx] + 1
        if dp.count[idx] > max_c then
          dp.count[idx] = math.max(0, max_c)
        end
        if dp.count[idx] < 0 then
          dp.count[idx] = 0
        end
      end

      off = off + (c2 - c1)
    end

    while p <= #blocks do
      ensure_idx(blocks[p])
      p = p + 1
    end
  end

  local nbuf = #cmp_lines
  local result = {}

  for _, dp in ipairs(blocks) do
    local block = {}
    for j = 1, nbuf do
      block[j] = { start = dp.lnum[j], count = dp.count[j] }
    end

    -- When `linematch` is active and a multi-buffer block has only two distinct
    -- sides (e.g., two identical panes against one modified pane), refine it
    -- with `vim.diff` so leading/trailing insertions keep `linematch` order.
    local refined = false
    if opts.linematch and opts.linematch > 0 then
      local group_a = { 1 }
      local group_b = {}
      local b_rep = nil
      local two_sided = true
      for j = 2, nbuf do
        if same_lines(cmp_lines, 1, block[1], j, block[j], opts) then
          group_a[#group_a + 1] = j
        elseif not b_rep then
          b_rep = j
          group_b[#group_b + 1] = j
        elseif same_lines(cmp_lines, b_rep, block[b_rep], j, block[j], opts) then
          group_b[#group_b + 1] = j
        else
          two_sided = false
          break
        end
      end

      if two_sided and b_rep and block[1].count > 0 and block[b_rep].count > 0 then
        local slice_a, slice_b = {}, {}
        for k = 0, block[1].count - 1 do
          slice_a[k + 1] = cmp_lines[1][block[1].start + k]
        end
        for k = 0, block[b_rep].count - 1 do
          slice_b[k + 1] = cmp_lines[b_rep][block[b_rep].start + k]
        end
        local sub =
          vim_diff(table.concat(slice_a, "\n") .. "\n", table.concat(slice_b, "\n") .. "\n", opts) --[[@as integer[][] ]]
        if #sub > 1 then
          refined = true
          for _, item in ipairs(sub) do
            local sa = item[2] == 0 and item[1] + 1 or item[1]
            local ca = item[2]
            local sb = item[4] == 0 and item[3] + 1 or item[3]
            local cb = item[4]
            local sub_block = {}
            for _, j in ipairs(group_a) do
              sub_block[j] = { start = block[j].start + sa - 1, count = ca }
            end
            for _, j in ipairs(group_b) do
              sub_block[j] = { start = block[j].start + sb - 1, count = cb }
            end
            result[#result + 1] = sub_block
          end
        end
      elseif not two_sided then
        local sub_blocks = linematch_multi_block(cmp_lines, block, nbuf, opts)
        if sub_blocks then
          refined = true
          for _, sb in ipairs(sub_blocks) do
            result[#result + 1] = sb
          end
        end
      end
    end

    if not refined then
      result[#result + 1] = block
    end
  end

  return result
end

---Compute hunks for each `{ left_idx, right_idx }` link across `line_lists`,
---preserving `linematch` sub-hunk boundaries for 2-way diffs and matching
---Neovim's incremental `diff.c` block construction for 3- and 4-way diffs.
---@param line_lists string[][]
---@param links [integer, integer][]
---@param diff_opts? table
---@param icase? boolean
---@return diffview.RibbonHunk[][]
local function compute_hunks_from_lines(line_lists, links, diff_opts, icase)
  local opts = diff_opts
  local ignore_case = icase
  if not opts then
    opts, ignore_case = parse_diffopt()
  end

  local cmp_lines = line_lists
  if ignore_case then
    cmp_lines = {}
    for i, lines in ipairs(line_lists) do
      cmp_lines[i] = normalize_case(lines)
    end
  end

  local texts = {}
  for i, lines in ipairs(cmp_lines) do
    texts[i] = table.concat(lines, "\n") .. "\n"
  end

  -- Fast path for 2-way diffs: preserve `vim.diff` sub-hunks directly so
  -- adjacent `linematch` ranges never collapse into one block.
  if #texts == 2 then
    local indices = vim_diff(texts[1], texts[2], opts) --[[@as integer[][] ]]
    local result = {}
    for link_idx, link in ipairs(links) do
      local hlist = {}
      local reversed = link[1] == 2 and link[2] == 1
      for _, item in ipairs(indices) do
        if reversed then
          append_two_way_entry(item[3], item[4], item[1], item[2], hlist)
        else
          append_two_way_entry(item[1], item[2], item[3], item[4], hlist)
        end
      end
      result[link_idx] = hlist
    end
    return result
  end

  local blocks = build_multi_blocks(cmp_lines, texts, opts)

  local result = {}
  for link_idx, link in ipairs(links) do
    local hlist = {}
    for _, block in ipairs(blocks) do
      local items = hunks_between(block, link[1], link[2], cmp_lines, opts)
      for _, h in ipairs(items) do
        hlist[#hlist + 1] = h
      end
    end
    result[link_idx] = hlist
  end

  return result
end

M.diffopt_has_filler = diffopt_has_filler
M.diffopt_linematch_entry = diffopt_linematch_entry
M.parse_diffopt = parse_diffopt
M.compute_hunks_from_lines = compute_hunks_from_lines

return M
