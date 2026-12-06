# Evaluation of Connector Ribbons (Issue #383)

This document evaluates the Bézier connector-ribbon prototype shared in `dlyongemallo/diffview-plus.nvim#383` (`lucobellic/nvim-config`, under `local/diff-ribbon`), compares it with `CoreyKaylor/diffbandit.nvim`, explains why the prototype required ~1,800 lines of Lua, outlines more minimal and compatible designs, evaluates the current in-tree Option A implementation on branch `383-connector_ribbons` (Section 6), surveys curve geometry options used by other diff tools (Section 7), and outlines an incremental roadmap toward smooth curves and an optional Kitty backend (Section 8).

## 1. Evaluation of the Issue #383 Prototype

The prototype in `local/diff-ribbon` (1,809 total lines across 13 Lua files) layers Kitty-graphics Bézier ribbons on top of an unmodified `diffview-plus.nvim` setup.

### Strengths

- **Kitty Unicode placeholders (`a=T,U=1`) in a floating window:** Placing `U+10EEEE` with row/column diacritics inside a non-focusable float (`zindex = 45`) keeps the ribbons inside Neovim's compositor. Popups, clipping, and float stacking behave normally instead of raw Kitty placements bleeding over other UI elements.
- **Double-buffered image IDs:** Alternating between two Kitty image IDs per connector lets the next frame upload before the float swaps to it, preventing flicker while scrolling.
- **Frame-locked scrolling:** Running `render()` synchronously on `WinScrolled` and `WinResized` keeps ribbons aligned with text movement in the same frame.
- **Multi-window diff parity and visual row mapping:** `diff/hunks.lua` reproduces Neovim's `diff.c` multi-buffer block merging (for 3-way and 4-way layouts) and mirrors `'diffopt'` flags (`algorithm`, `linematch`, `iwhite*`, `indent-heuristic`, `iblank`). `ui/geometry.lua` maps buffer lines with `vim.api.nvim_win_text_height`, keeping ribbons aligned across wrapped lines and virtual lines.
- **Non-invasive highlight resolution:** `ui/palette.lua` resolves diff highlights inside each diff window via `nvim_win_call`, so window-local `winhighlight` remaps (e.g., `enhanced_diff_hl` red deletions on the left) match automatically.

### Weaknesses and Risks

- **Text and gutter occlusion (`width = 5` float):** A standard Neovim vertical split separator is only 1 cell wide. Centring a 5-column float over the separator overlaps 2 columns of the left window's text and 2 columns of the right window's gutter (`foldcolumn`/`signcolumn`/line numbers). Wherever a ribbon or opaque mask sits, underlying characters are covered by `Normal.bg`.
- **Global `'diffopt'` mutation:** Removing `filler` from `vim.o.diffopt` affects every diff tab in Neovim, as well as the stacked bottom window in `diff3_mixed` and `diff4_mixed` layouts that receives no ribbon.
- **Narrow compatibility envelope:**
  - Requires **Neovim 0.12+** (`vim.api.nvim_ui_send` and `vim.text.diff` are unavailable in Neovim 0.10 and 0.11), whereas `diffview-plus.nvim` targets **Neovim 0.10+** (`lua/diffview/health.lua`).
  - Requires a terminal supporting Kitty graphics **with Unicode placeholders** (primarily Kitty and Ghostty) and `termguicolors`. It has no capability probing (relying on `KITTY_WINDOW_ID` or `INSIDE_DOCKER`), no tmux passthrough, and no GUI support (e.g., Neovide).
  - Hardcodes Linux/macOS `TIOCGWINSZ` ioctl constants (`0x5413` and `0x40087468`), which break on BSDs, Windows, and some Linux architectures. It also runs `ioctl` / `open("/dev/tty")` on every scroll frame instead of caching the measurement until `VimResized`.
- **Visual and edge-case rough edges:**
  - Gutter bridging relies on `number_hl_group` extmarks, leaving an uncoloured gap across `signcolumn`/`foldcolumn` unless the user customises `statuscolumn`.
  - Opaque masking fills blanks with global `Normal.bg`, which breaks on transparent terminals (`bg = nil`) or per-window `winhighlight` backgrounds.
  - `diff/source.lua` assumes `layout.a` is always Neovim's first diff buffer, which can diverge in pinned layouts (`diff2_horizontal_pinned`) where the pinned side stays in diff mode across file swaps.
  - `ui/geometry.lua` does not subtract `smoothscroll` (`skipcol`) wrapped rows when scrolled partway into a long wrapped line.
  - Synchronous full-resolution RGBA rasterisation, compression, base64 encoding, and transmission on every `WinScrolled` tick can introduce scroll lag on HiDPI displays, over SSH, or with two ribbons in 3-way/4-way views.

## 2. Why So Much Code Was Necessary (~1,809 Lines)

First, **only 1,007 of the 1,809 lines are executable Lua**. The remaining 802 lines (44%) consist of 552 comment and LuaLS annotation lines (including multi-line annotations on anonymous `vim.iter` callbacks) and 250 blank lines.

Breaking down all 13 files by subsystem:

| Subsystem | Files | Total lines | Code lines | Primary driver |
|---|---|---:|---:|---|
| Kitty graphics, rasteriser, and float overlay | `raster.lua`, `kitty.lua`, `zlib.lua`, `overlay.lua`, `connector.lua` | 765 | 427 | Neovim has no vector, canvas, or image API. |
| Diff hunk reconstruction and viewport geometry | `hunks.lua`, `geometry.lua`, `filler.lua` | 424 | 231 | Neovim does not expose internal `diff.c` blocks to Lua. |
| Lifecycle, caching, config, palette, and view discovery | `init.lua`, `source.lua`, `config.lua`, `palette.lua` | 460 | 268 | External-plugin integration and multi-layer memoisation. |
| Gutter tinting and gap underlines | `decorations.lua` | 160 | 81 | Visual polish beyond the divider itself. |
| **Total** | **13 files** | **1,809** | **1,007** | |

Four concrete factors explain the code size:

1. **No Neovim graphics primitive (427 code lines):** Smooth Bézier ribbons require a software RGBA rasteriser (4x horizontal subsampling, coverage calculation, alpha blending, minimum-thickness clamping), a Kitty protocol encoder (297-entry diacritic table, 4 KB base64 chunking, FFI `ioctl` cell-size query, FFI `zlib` compression), double-buffered image lifecycle management, and a `winblend = 100` floating window with per-cell opacity masks.
2. **No Neovim API for diff blocks, plus 3/4-way merge parity (231 code lines):** Because Neovim does not expose its computed diff blocks to Lua, the plugin parses `'diffopt'`, re-runs `vim.text.diff`, and spends ~140 lines emulating Neovim's 3-way/4-way multi-buffer span merging and `changed` vs. `added` splitting.
3. **Additional visual features (81+ code lines):** Gutter `number_hl_group` extmarks and gap underlines (`decorations.lua`), optional `zlib` FFI compression (`zlib.lua`), and multi-level cache keys (`hunks_key`, `decorations_key`, `image_key`, `highlights_key`).
4. **External-plugin overhead:** Discovering Diffview windows from outside (`source.lua`) and wiring 11 autocmds, configuration, and `'diffopt'` restoration (`init.lua`, `config.lua`, `filler.lua`) duplicates lifecycle and option management that already exists inside `diffview-plus.nvim`.

## 3. How `diffbandit.nvim` Handles Compatibility

Inspecting `CoreyKaylor/diffbandit.nvim` shows what is required to make Kitty-graphics ribbons genuinely robust across environments: its `lua/diffbandit/kitty/` directory alone is **~2,850 lines of Lua**.

- **Neovim < 0.12 fallback:** `diffbandit.nvim` does **not** run Kitty graphics on Neovim 0.10 or 0.11. `kitty/detect.lua` explicitly checks `vim.api.nvim_ui_send ~= nil` and `ui.stdout_tty` (excluding GUIs and headless servers) and falls back to its cell-based renderer (`"cells"`) whenever `nvim_ui_send` is absent. Before Neovim 0.12, writing raw escape codes via `chansend(vim.v.stderr, ...)` or `/dev/tty` bypasses Neovim's TUI output buffer, races with redraws during scrolling, breaks in remote/RPC/GUI setups, and does not work on Windows.
- **In-band capability probing and runtime downgrade (`kitty/detect.lua`, 880 lines):** Instead of trusting environment variables, `"auto"` mode sends a Kitty graphics query (`a=q,U=1,t=d`) and a temp-file query (`a=q,U=1,t=t`) followed by a `DA1` sentinel (`\27[c`), listening on `TermResponse`:
  - Including `U=1` specifically verifies Unicode placeholder support (filtering out terminals/multiplexers such as Zellij that support Kitty graphics but reject virtual placements).
  - Sessions render immediately with `"cells"`, upgrade asynchronously to `"kitty"` if graphics `OK` arrives before `DA1`, and keep listening on `TermResponse` so runtime errors downgrade temp-file transmission to direct (`t=d`) or downgrade the renderer back to `"cells"`.
  - It re-probes on `UIEnter` and `OptionSet termguicolors`, and works around terminal quirks (e.g., Ghostty retains old virtual-placement dimensions if an image ID is re-transmitted with a new `c`/`r` grid, so `diffbandit.nvim` explicitly deletes the image whenever the grid size changes).
- **Tmux support (`kitty/tmux.lua`, 448 lines plus hooks in `detect.lua` and `init.lua`):**
  - Wraps each Kitty chunk in DCS passthrough (`\27Ptmux;<doubled ESC>\27\\`).
  - Because tmux (up to 3.8) swallows replies from the outer terminal, in-band probing cannot work. Instead, `diffbandit.nvim` queries `tmux display-message -p` asynchronously via `vim.system` to verify tmux 3.3+, `allow-passthrough` (`on`/`all`, auto-raising pane `on` to `all`), an outer terminal matching Kitty/Ghostty, the `RGB` terminal feature (without which tmux quantises the 24-bit image ID foreground colour to 256 colours), and `pane_tty` (to ignore stale inherited `$TMUX`).
  - Because tmux silently drops passthrough written while a pane is hidden or a client is detached, it hooks `FocusGained`, `VimResized`, and `vim.on_key` to track client changes, reattaches, and unconfirmed transmissions, re-sending images when needed.
- **Cell-size measurement and an important Kitty protocol constraint:**
  - `diffbandit.nvim` uses the same `TIOCGWINSZ` FFI `ioctl` on fds `0..2` then `/dev/tty`, caches the result until `VimResized`, falls back to tmux 3.4+'s `#{client_cell_width}`/`#{client_cell_height}`, and otherwise uses a `20x40` HiDPI estimate or user `cell_px` setting.
  - Crucially, Kitty and Ghostty scale Unicode placeholder images **while preserving aspect ratio**. If an image's pixel aspect ratio (`s / v`) does not match the terminal's actual cell aspect ratio (`(c * cell_w) / (r * cell_h)`), the terminal letterboxes or pillarboxes and centres the image inside the `c x r` rectangle, causing ribbons near the top and bottom to drift off their rows. Proportional downscaling works (as `diffbandit.nvim` does above 4M pixels), but the measured aspect ratio must still be preserved.
- **No `:diffthis` and no text occlusion:** `diffbandit.nvim` does not use Neovim's built-in `:diffthis`. It implements its own diff engine, scroll synchronisation, and a 5-to-7-window layout (document | number pane | connector pane | number pane | document, plus 1-column floats bridging the split separators). That avoids both text occlusion and global `'diffopt'` mutation, at the cost of being a full standalone diff plugin rather than an extension on top of `:diffthis`.

## 4. More Minimal and Compatible Approaches for `diffview-plus.nvim`

One constraint applies to every approach built on Neovim's `:diffthis`: **disabling `'diffopt'` `filler` is required** for ribbons to bend at all. With `filler` enabled, both sides are padded to identical visual heights, turning every connector into a flat horizontal bar.

Beyond that, two designs offer much better minimalism and compatibility.

### Option A (Most Compatible, Smallest): Pure-Character Sub-Cell Raster Ribbons (~150 to 250 Lines)

Render the same S-curve polygons onto a character grid using only standard Neovim 0.10+ APIs (`vim.diff`, `nvim_open_win`, `nvim_buf_set_lines`, `nvim_buf_set_extmark`, `nvim_win_text_height`, `nvim_set_hl`):

- **Universal default with half-blocks (`▀`, `▄`, `█`):**
  - Provides 2x vertical resolution per cell with two independent true colours (`fg` = top half, `bg` = bottom half).
  - Works on **Neovim 0.10+**, across **Linux, macOS, Windows, and BSD**, in **every terminal emulator, tmux/Zellij/screen, SSH session, and GUI** (Neovide, Goneovim, etc.).
  - Supports **transparent backgrounds** cleanly: top-half-only cells use `▀` with `fg = colour, bg = NONE`, and bottom-half-only cells use `▄` with `fg = colour, bg = NONE`, avoiding opaque `Normal.bg` masking.
  - Requires zero FFI, zero escape sequences, zero capability probing, zero cell-size `ioctl`, and zero double buffering.
- **Higher-resolution opt-in with sextants (`U+1FB00..U+1FB3B`, 2x3 sub-cells) or Legacy Computing diagonals (`U+1FB3C..U+1FB6F`):**
  - Still pure Unicode text (so it works on Neovim 0.10+, Windows, tmux, SSH, and GUIs without escape sequences), while producing smoother curves via a 64-entry lookup table.
  - Modern terminals (Kitty, Ghostty, WezTerm, Alacritty, Foot, iTerm2, Windows Terminal) natively render block, sextant, and diagonal glyphs at exact pixel boundaries; older terminals without Symbols for Legacy Computing fallback stay on the half-block default.
- **Why sub-cell rasterisation stays small:** Unlike `diffbandit.nvim`'s discrete box-drawing lane router (~2,500 lines for lane allocation, collision margins, and crossing rules), rasterising filled S-curves onto half-blocks or sextants paints hunks directly in order with no routing logic.

### Option B (Progressive Enhancement): Minimal In-Tree Kitty Backend (~250 to 350 Lines Core, ~500+ Lines Robust)

If pixel-smooth anti-aliased Bézier curves are desired on top of Option A, follow `diffbandit.nvim`'s split-renderer architecture:

1. **Reuse existing `diffview-plus.nvim` infrastructure:**
   - `Layout` subclasses already own their window pairs (`a`/`b`), null state (`is_nulled()`), and lifecycle (`create_post`, `use_entry`, `teardown_render`, `destroy`), removing `source.lua`, `config.lua`, and most of `init.lua`.
   - `lua/diffview/scene/view.lua` (`apply_diffopt` / `restore_diffopt`) already manages per-view `'diffopt'` overrides across `TabEnter`/`TabLeave`/close, replacing `diff/filler.lua`.
   - `lua/diffview/scene/layouts/diff_1_inline.lua` (`effective_diffopt`) already parses `'diffopt'` into `vim.diff` options, and `lua/diffview/scene/inline_diff.lua` already abstracts `vim.diff` and window-scoped namespaces for Neovim 0.10 to 0.12.
2. **Simplify the diff and curve pipeline:**
   - Scoping initial support to 2-way horizontal diffs uses `vim.diff(..., { result_type = "indices" })` directly (~150 lines saved from `hunks.lua`).
   - Replacing the 30-iteration binary-search Bézier inversion with a direct closed-form S-curve (e.g., smoothstep `t^2 * (3 - 2t)` or smootherstep `t^3 * (t * (6t - 15) + 10)`) trims ~30 lines with visually equivalent curves.
   - Keeping gutter extmarks (`decorations.lua`) optional saves ~160 lines.
3. **Gate Kitty cleanly for compatibility:**
   - Enable Kitty only when `vim.api.nvim_ui_send ~= nil` (Neovim 0.12+), `termguicolors` is enabled, a TTY UI is attached (`ui.stdout_tty`), and an in-band `a=q,U=1` + `DA1` probe succeeds; fall back to Option A everywhere else (Neovim 0.10/0.11, Windows, GUIs, unsupported terminals, and tmux unless tmux passthrough is explicitly added).
   - Cache `TIOCGWINSZ` until `VimResized` (with platform guards for macOS/BSD vs. Linux and a `cell_px` override), delete the image on `cols x rows` grid changes (for Ghostty), and downscale proportionally when needed while preserving the measured cell aspect ratio.

### Shared Layout and Neovim 0.10 Considerations

- **Avoiding text occlusion:** Either add a narrow non-focusable, non-diff divider split window (`width = 3..4`, `winfixwidth = true`) between `a` and `b` in horizontal layouts (cleanest visually, requires teaching layout focus/recovery helpers to skip the divider), or anchor a float rightward from the separator over the right window's gutter instead of encroaching into the left window's text.
- **Tab-scoped `'diffopt'`:** Toggle `filler = false` through `view.lua`'s existing `apply_diffopt` / `restore_diffopt` mechanism so other diff tabs are unaffected (noting that stacked panes in `diff3_mixed` and `diff4_mixed` still share the active tab's `'diffopt'`).
- **Neovim 0.10 API guards:** Use `vim.diff` rather than `vim.text.diff` (0.12+), and guard `mouse = false` in `nvim_open_win` (0.11+).

## 5. Recommendation

- **Do not adopt the 1,800-line Kitty implementation as-is in `diffview-plus.nvim`:** It breaks Neovim 0.10/0.11 compatibility, occludes buffer text, relies on terminal-specific escape sequences without probing, and duplicates existing `diffview-plus.nvim` infrastructure.
- **If adding connector ribbons in-tree:** Start with **Option A (pure-character half-block/sextant sub-cell rasterisation in ~150 to 250 lines)** for universal Neovim 0.10+, cross-platform, tmux, and GUI support, and optionally layer **Option B (a probed Kitty backend)** later as a Neovim 0.12+ progressive enhancement (or wait for native Neovim UI image protocol support).
- **If keeping ribbons out-of-tree:** Exposing a small, documented public API for reading the active layout's diff windows would remove the internal-API fragility flagged by the author of issue #383 without taking on Kitty-graphics maintenance inside `diffview-plus.nvim`.

## 6. Evaluation of Current Implementation (`383-connector_ribbons`)

Branch `383-connector_ribbons` implements **Option A** in-tree as an opt-in feature (`view.connector_ribbons`, disabled by default) in `lua/diffview/scene/connector_ribbons.lua`, integrated with `Layout`, `View`, `StandardView`, `actions.lua`, `plugin/diffview.lua`, and `config.lua`, and documented in `doc/diffview.txt`.

### 6.1 Implementation Size and Breakdown

Section 4 estimated the core pure-character rasteriser at ~150 to 250 lines. That estimate held for the rasteriser itself (253 code lines including the UTF-8/sextant lookup table), while full production hardening across multi-buffer diff parity, viewport/fold tracking, window-scoped gutter tinting, backing-split safety, and Neovim 0.10 to 0.12 edge cases brought `connector_ribbons.lua` to **2,643 total lines (2,054 executable code lines)**, plus 1,892 lines of functional tests (50 test cases in `connector_ribbons_spec.lua`).

Compared with the Issue #383 prototype (1,007 code lines / 1,809 total lines), the current implementation has more executable Lua, but the budget shifts away from Kitty RGBA/FFI/protocol plumbing toward universal compatibility, zero-occlusion split/overlay safety, 3-/4-way `linematch` parity, and window-scoped gutter tinting.

### 6.2 Feature Comparison: Current Implementation vs. Issue #383 vs. `diffbandit.nvim`

| Dimension | Current implementation (`383-connector_ribbons`) | Issue #383 (`local/diff-ribbon`) | `CoreyKaylor/diffbandit.nvim` |
|---|---|---|---|
| **Renderer** | Pure Unicode sub-cell S-curves (`halfblock` 1x2 default, `sextant` 2x3 opt-in, `ambiwidth = "double"` solid-cell fallback). | Pixel-smooth RGBA Bézier curves via Kitty graphics + Unicode placeholders (`a=T,U=1`). | Kitty graphics Bézier ribbons (v0.3.0+) with automatic Unicode cell-based fallback (`"cells"`). |
| **Neovim / terminal / GUI support** | Neovim 0.10+, all terminals, tmux, Zellij, SSH, Windows, BSD, and GUIs (Neovide, etc.). | Neovim 0.12+ (`nvim_ui_send`, `vim.text.diff`), Kitty/Ghostty with `termguicolors`, no tmux/GUI. | Neovim 0.12+ for Kitty (with `a=q,U=1` + `DA1` probing and tmux passthrough); `"cells"` fallback elsewhere. |
| **Text and gutter occlusion** | **Zero occlusion:** `width >= 3` (default `3`) uses a `(width - 2)` backing split + exact-span overlay; `width = 1` (and `2 -> 1`) stays on the single separator. | Overlaps 2 columns of left pane text and 2 columns of right pane gutter (`width = 5` centred float). | **Zero occlusion:** dedicated connector and number panes in its own 5-to-7-window layout. |
| **Supported layouts** | All 5 horizontal Diffview layouts (`diff2_horizontal`, `diff2_horizontal_pinned`, `diff3_horizontal`, `diff3_mixed`, `diff4_mixed`), skipping nulled panes. | Same 5 horizontal Diffview layouts, reading internal `diffview` fields externally. | Standalone 2-way diff and 3-way merge views (not layered on `:diffthis` or Diffview). |
| **3-/4-way `diff.c` and `linematch` parity** | Incremental `diff.c` merge + EOF clamping + 3-/4-way `linematch` DP (21/21 differential matches vs. Neovim 0.11.7) + `icase` + whitespace-ignore (`iwhite*`). | Incremental `diff.c` merge without multi-way `linematch` DP or `icase` normalisation. | Own standalone diff engine (independent of `:diffthis`). |
| **Viewport wrap, `skipcol`, and folds** | `nvim_win_text_height`, subtracts `smoothscroll` `skipcol` rows, shared `on_win` decoration provider for fold toggles. | `nvim_win_text_height`; misses `skipcol` wrapped-row offset. | Own scroll synchronisation and viewport mapping. |
| **Highlight and background handling** | Follows window-local `'winhighlight'` remaps (e.g., `enhanced_diff_hl`); preserves transparent backgrounds (`bg = nil` on partial cells). | Resolves `'winhighlight'` remaps; opaque `Normal.bg` masking breaks on transparent terminals. | Custom theme highlights and cell/Kitty compositing. |
| **Gutter bridging (`number_hl_group` / gap underlines)** | Window-scoped `number_hl_group` extmarks per ribbon instance (no leakage to other windows sharing a buffer); no insertion-point gap underlines. | `number_hl_group` extmarks and insertion-point underlines (needs custom `statuscolumn` for full gutter). | Dedicated number panes beside the connector pane. |
| **`'diffopt'` `filler` management** | Tab- and layout-scoped via `View` (`apply_diffopt` / `restore_diffopt` / `sync_diffopt`), preserving manual mid-session `:set diffopt` edits (via #391). | Global `'diffopt'` mutation restored on leave/close; does not track mid-session edits. | Does not use `:diffthis` or mutate `'diffopt'`. |
| **Runtime toggle** | Live per-view toggle via `:DiffviewToggleRibbons` and `actions.toggle_connector_ribbons` (syncs `filler` and preserves state across layout swaps without mutating global config). | Explicit runtime toggle bringing `filler` back immediately. | Dynamic renderer/mode switching. |

### 6.3 Strengths of the Current Implementation

- **Zero occlusion and defensive window geometry:** The `(width - 2)` backing split plus exact-span overlay eliminates the text/gutter occlusion of Issue #383 while keeping the default divider slim (3 columns total with a centred `│` separator on unchanged rows). Overlay floats explicitly clear inherited window-local `diff`, `scrollbind`, `cursorbind`, and `foldenable` options so scratch buffers never join native diff mode. Adjacency checks close the overlay if an intervening split is opened, and `'winminwidth'` checks fall back cleanly to separator-only mode instead of raising `E36`.
- **Universal compatibility with zero external or OS assumptions:** Works out of the box on Neovim 0.10 to 0.12 (preferring `vim.text.diff` when available), tmux, SSH, Windows, BSD, and GUIs, with automatic fallback under `'ambiwidth' = "double"` and clean transparency support.
- **High diff and viewport fidelity:** Excludes nulled panes from multi-buffer diff computation, matches Neovim's `diff.c` block boundaries and 3-/4-way `linematch` alignment, honours `icase` and `iwhite`/`iwhiteall`/`iwhiteeol`, handles `smoothscroll` (`skipcol`), and refreshes when folds open or close without changing `topline`.
- **Clean lifecycle, toggle, and gutter integration:** Supports live per-view toggling (`:DiffviewToggleRibbons` / `actions.toggle_connector_ribbons`), tints line-number gutters via window-scoped per-instance `number_hl_group` extmarks, reuses `View`'s per-view `'diffopt'` tracking (including `#391`'s preservation of manual mid-session `:set diffopt` edits), passes `make type-check` with zero LuaLS diagnostics, and unregisters the shared fold decoration provider when no ribbon instance remains.

### 6.4 Remaining Gaps and Known Boundaries

1. **Stair-stepped Unicode curves vs. anti-aliased Kitty curves (inherent to Option A):** Half-block and sextant ribbons are legible and portable, but cannot match sub-pixel RGBA smoothness on Kitty/Ghostty. See Sections 7 and 8 for curve alternatives and an incremental path to smooth rendering.
2. **No insertion-point gap underlines:** `number_hl_group` tints changed/added/deleted line numbers, while 0-line anchor positions (e.g., the left side of a pure addition) are intentionally not underlined to avoid colliding with LSP diagnostic undercurls, syntax underlines, and BOF asymmetry.
3. **Inherent `:diffthis` / performance boundaries (intentionally left as-is):**
   - Because `:diffthis` relies on global `'diffopt'`, stripping `filler` still affects unrelated diff windows in other tabpages or the stacked bottom pane in `diff3_mixed`/`diff4_mixed` while a ribbon tabpage is active.
   - Multi-buffer `linematch` DP caps state space at `LINEMATCH_MAX_STATES = 15000` to keep worst-case LuaJIT latency comfortably under one 16 ms frame (covering 100% of 3-way blocks up to `linematch:70` and 4-way blocks up to 10 lines per pane, falling back to unsplit blocks on larger 4-way hunks).
   - For 3- and 4-way diffs, Neovim's `diff.c` anchors incremental merging on whichever buffer entered diff mode first (`tp_diffbuf[0]`), whereas `build_multi_blocks` anchors on the first non-nulled layout window; in practice these coincide on standard layouts.

### 6.5 Overall Verdict

The current `383-connector_ribbons` branch delivers on the core goal of Issue #383 (including live toggling, gutter tinting, and multi-way diff fidelity) while avoiding the prototype's main blockers for upstream inclusion (Neovim 0.10/0.11 breakage, text/gutter occlusion, Kitty-only rendering, opaque background masking, and internal-API coupling). It is shippable as an opt-in feature as-is, and establishes the shared hunk, geometry, palette, and slot foundation needed for any future renderer backend.

## 7. Curve Geometry Options

Bézier curves are not the only way diff tools draw connector ribbons. Existing tools span four main geometry families:

- **Cubic Bézier / horizontal-tangent S-curves (`meld`, JetBrains IDEs, Kaleidoscope, `diffbandit.nvim` Kitty mode):**
  - `meld` (`meld/linkmap.py`) uses Cairo `curve_to` cubic Béziers with horizontal tangents at both pane edges (`P1 = (x_mid, y_left)`, `P2 = (x_mid, y_right)`), and JetBrains uses the same horizontal-tangent `CubicCurve2D`. Horizontal tangents let each band emerge smoothly from the line highlight without sharp corners.
  - Closed-form S-curves such as cubic smoothstep `t^2 * (3 - 2t)` (already used by `ease(t)` in `connector_ribbons.lua`), quintic smootherstep `t^3 * (t * (6t - 15) + 10)`, or cosine easing `0.5 - 0.5 * cos(pi * t)` produce virtually identical horizontal-tangent curves without needing per-column binary-search Bézier inversion, making them simpler and faster even in a pixel-level RGBA rasteriser.
- **Straight trapezoids / linear polygons (`Beyond Compare`, `Araxis Merge`, `kdiff3`, `WinMerge`):**
  - Connect `(0, left_top) -> (w, right_top)` and `(0, left_bottom) -> (w, right_bottom)` with straight diagonals (`y(t) = y_left + t * (y_right - y_left)`). They have sharper corners on steep height jumps, but stay crisp and readable on narrow dividers (`width = 3..5`).
- **Unicode Legacy Computing smooth wedges (`U+1FB3C..U+1FB6F` plus `◢`/`◣`/`◤`/`◥`):**
  - Unicode 13 provides 52 triangular and trapezoidal edge glyphs with 1/2 and 1/3 edge intercepts. Terminals with Legacy Computing support (Kitty, Ghostty, WezTerm, Alacritty, Foot, Windows Terminal) rasterise these natively as **anti-aliased vector polygons at display DPI**. Pairing them with linear trapezoids or piecewise-linear S-curves yields smooth angled edges in pure Unicode text across Neovim 0.10+, tmux, SSH, and GUIs with zero escape sequences.
- **Discrete box-drawing lanes (`diffbandit.nvim` `"cells"` fallback):**
  - Routes 1-cell `╭`, `╰`, `╮`, `╯`, `│`, `─` tracks in discrete vertical lanes (metro-map style). Clean on sparse hunks, but requires a full lane-allocation and crossing router (~2,500 lines in `diffbandit.nvim`) and gets crowded when many hunks cross.

## 8. Incremental Roadmap Toward Smooth Curves and a Kitty Backend

Smooth rendering does not need to be built in one shot. Because `connector_ribbons.lua` already separates hunk computation, viewport geometry, palette resolution, and slot lifecycle from rasterisation (`rasterize` + `write_divider`), future visual upgrades can ship in small, independent increments:

1. **Extract a thin renderer backend interface (~30 lines):** Decouple `ConnectorRibbons:render()` from `rasterize()`/`write_divider()` behind a `render_slot(slot, ribbons, width, height, palette, sep_char)` and `destroy_slot(slot)` contract so every backend reuses 100% of the diff, geometry, split, overlay, toggle, and gutter logic.
2. **Optional pure-Unicode smooth-edge style (Neovim 0.10+, zero protocol):** Add a `"diagonal"` / Legacy Computing wedge style (`U+1FB3C..U+1FB6F`) behind the same backend interface for smooth anti-aliased edges in Legacy Computing terminals without Kitty graphics.
3. **Minimal probed Kitty backend (Neovim 0.12+, direct TTY only, ~350 to 450 lines):**
   - Probe `vim.api.nvim_ui_send ~= nil`, `ui.stdout_tty`, `termguicolors`, and an in-band `a=q,U=1` + `DA1` query via `TermResponse`, automatically falling back to the Unicode renderer everywhere unsupported.
   - Cache `TIOCGWINSZ` cell pixel dimensions until `VimResized` (with a `cell_px` override).
   - Rasterise closed-form S-curves (smoothstep/cosine) or trapezoids into an anti-aliased RGBA buffer and transmit double-buffered Kitty Unicode placeholders (`a=T,U=1`), deleting image IDs whenever the `cols x rows` grid changes (for Ghostty).
4. **Optional later polish (only if demand warrants):** Add `zlib` FFI compression (for SSH/HiDPI bandwidth) and tmux DCS passthrough (`allow-passthrough` + focus/reattach hooks), or adopt Neovim's native UI image protocol once `neovim/neovim#39434` lands so GUIs like Neovide gain support as well.
