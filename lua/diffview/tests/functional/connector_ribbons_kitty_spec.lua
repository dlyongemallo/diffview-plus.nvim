local helpers = require("diffview.tests.helpers")
local kitty = require("diffview.scene.connector_ribbons_kitty")

local eq = helpers.eq

describe("diffview.scene.connector_ribbons_kitty", function()
  before_each(function()
    kitty.reset()
  end)

  after_each(function()
    kitty.reset()
  end)

  describe("can_probe eligibility gate", function()
    local tty_uis = { { stdout_tty = true } }
    local noop_send = function() end

    it("accepts a direct TTY with nvim_ui_send and termguicolors", function()
      local ok, reason = kitty.can_probe({
        ui_send = noop_send,
        termguicolors = true,
        env = { TERM = "xterm-kitty", KITTY_WINDOW_ID = "1" },
        uis = tty_uis,
        neovide = false,
      })
      assert.is_true(ok)
      assert.is_nil(reason)
    end)

    it("rejects environments without nvim_ui_send (Neovim 0.10/0.11)", function()
      local ok, reason = kitty.can_probe({
        ui_send = false,
        termguicolors = true,
        env = { TERM = "xterm-kitty" },
        uis = tty_uis,
        neovide = false,
      })
      assert.is_false(ok)
      assert.is_truthy(reason and reason:match("0%.12"))
    end)

    it("rejects when termguicolors is disabled", function()
      local ok, reason = kitty.can_probe({
        ui_send = noop_send,
        termguicolors = false,
        env = { TERM = "xterm-kitty" },
        uis = tty_uis,
        neovide = false,
      })
      assert.is_false(ok)
      assert.is_truthy(reason and reason:match("termguicolors"))
    end)

    it("accepts tmux (for DCS passthrough) and rejects screen and zellij", function()
      local ok_tmux, reason_tmux = kitty.can_probe({
        ui_send = noop_send,
        termguicolors = true,
        env = { TMUX = "/tmp/tmux-1000/default,1,0" },
        uis = tty_uis,
        neovide = false,
      })
      assert.is_true(ok_tmux)
      assert.is_nil(reason_tmux)

      for _, env in ipairs({
        { STY = "1234.pts-0.host" },
        { ZELLIJ = "0" },
      }) do
        local ok, reason = kitty.can_probe({
          ui_send = noop_send,
          termguicolors = true,
          env = env,
          uis = tty_uis,
          neovide = false,
        })
        assert.is_false(ok)
        assert.is_truthy(reason and reason:match("screen and zellij"))
      end
    end)

    it("rejects GUIs and headless sessions without a TTY UI", function()
      local ok_gui = kitty.can_probe({
        ui_send = noop_send,
        termguicolors = true,
        env = {},
        uis = { { stdout_tty = false } },
        neovide = false,
      })
      assert.is_false(ok_gui)

      local ok_neovide = kitty.can_probe({
        ui_send = noop_send,
        termguicolors = true,
        env = {},
        uis = tty_uis,
        neovide = true,
      })
      assert.is_false(ok_neovide)

      local ok_headless = kitty.can_probe({
        ui_send = noop_send,
        termguicolors = true,
        env = {},
        uis = {},
        neovide = false,
      })
      assert.is_false(ok_headless)

      -- Multiple attached UIs cannot be correlated across `nvim_ui_send`.
      local ok_multi, reason_multi = kitty.can_probe({
        ui_send = noop_send,
        termguicolors = true,
        env = {},
        uis = { { stdout_tty = true }, { stdout_tty = true } },
        neovide = false,
      })
      assert.is_false(ok_multi)
      assert.is_truthy(reason_multi and reason_multi:match("multiple"))
    end)
  end)

  describe("TermResponse parsing and U=1 verification", function()
    it("parses Kitty APC, XTVERSION, and DA1 responses", function()
      local p_ok =
        kitty.parse_term_response(string.format("\027_Gi=%d;OK\027\\", kitty.PROBE_IMAGE_ID))
      eq("kitty", p_ok.kind)
      eq(kitty.PROBE_IMAGE_ID, p_ok.id)
      assert.is_true(p_ok.ok)

      local p_err = kitty.parse_term_response("\027_Gi=42;EINVAL:bad\027\\")
      eq("kitty", p_err.kind)
      eq(42, p_err.id)
      assert.is_false(p_err.ok)

      local p_xt = kitty.parse_term_response("\027P>|kitty(0.36.4)\027\\")
      eq("xtversion", p_xt.kind)
      eq("kitty(0.36.4)", p_xt.value)

      local p_da1 = kitty.parse_term_response("\027[?62;22c")
      eq("da1", p_da1.kind)
    end)

    it(
      "accepts Kitty >= 0.28 and Ghostty, and rejects Konsole, WezTerm, old/unparseable Kitty",
      function()
        assert.is_true(kitty.supports_unicode_placeholders("kitty(0.28.0)"))
        assert.is_true(kitty.supports_unicode_placeholders("kitty(0.39.1)"))
        assert.is_true(kitty.supports_unicode_placeholders("ghostty 1.1.0"))

        assert.is_false(kitty.supports_unicode_placeholders("kitty(0.27.1)"))
        assert.is_false(kitty.supports_unicode_placeholders("kitty/0.27.1"))
        assert.is_false(kitty.supports_unicode_placeholders("kitty(unknown)"))
        assert.is_false(kitty.supports_unicode_placeholders("fakekitty 1.0"))
        assert.is_false(kitty.supports_unicode_placeholders("ghosttyemu 1.0"))
        assert.is_false(kitty.supports_unicode_placeholders("Konsole 24.08.0"))
        assert.is_false(kitty.supports_unicode_placeholders("WezTerm 20240203"))

        -- Missing `XTVERSION` fails closed unless a live multiplexer client TERM
        -- (e.g., tmux `#{client_termname}`) explicitly identifies Kitty/Ghostty.
        assert.is_false(kitty.supports_unicode_placeholders(nil))
        assert.is_true(kitty.supports_unicode_placeholders(nil, "xterm-kitty"))
        assert.is_true(kitty.supports_unicode_placeholders(nil, "xterm-ghostty"))
        assert.is_false(kitty.supports_unicode_placeholders(nil, "xterm-256color"))
      end
    )
  end)

  describe("in-band probe state machine", function()
    it("resolves supported on Kitty APC OK + XTVERSION + DA1 and rechecks eligibility", function()
      local sent = {}
      local results = {}
      local probe_opts = {
        ui_send = function(data)
          sent[#sent + 1] = data
        end,
        termguicolors = true,
        env = { TERM = "xterm-kitty" },
        uis = { { stdout_tty = true } },
        neovide = false,
      }

      -- Transient eligibility failure (no UI attached yet) does not lock out a
      -- subsequent probe once a TTY attaches.
      local init_state = kitty.probe(nil, {
        ui_send = probe_opts.ui_send,
        termguicolors = true,
        env = probe_opts.env,
        uis = {},
        neovide = false,
      })
      eq("unsupported", init_state)
      eq(0, #sent)

      local state = kitty.probe(function(ok, reason)
        results[#results + 1] = { ok = ok, reason = reason }
      end, probe_opts)

      eq("probing", state)
      eq(1, #sent)
      assert.is_truthy(sent[1]:find("a=q", 1, true))
      assert.is_truthy(sent[1]:find("U=1", 1, true))
      assert.is_nil(sent[1]:find("\027[16t", 1, true))
      assert.is_truthy(sent[1]:find("\027[c", 1, true))

      -- Second caller while in flight queues without re-sending.
      local state2 = kitty.probe(function(ok)
        results[#results + 1] = { ok = ok, second = true }
      end, probe_opts)
      eq("probing", state2)
      eq(1, #sent)

      kitty._handle_term_response(string.format("\027_Gi=%d;OK\027\\", kitty.PROBE_IMAGE_ID))
      kitty._handle_term_response("\027P>|ghostty 1.1.0\027\\")
      kitty._handle_term_response("\027[?62;22c")

      eq("supported", kitty.get_probe_state())
      eq(2, #results)
      assert.is_true(results[1].ok)
      assert.is_nil(results[1].reason)
      assert.is_true(results[2].ok)
      assert.is_true(results[2].second)

      -- Cached probe resolves immediately without sending again while eligible.
      local cached_cb = false
      local state3 = kitty.probe(function(ok)
        cached_cb = ok
      end, probe_opts)
      eq("supported", state3)
      assert.is_true(cached_cb)
      eq(1, #sent)

      -- Disabling `termguicolors` invalidates cached support instead of returning stale `supported`.
      local downgraded_cb = true
      local state4, reason4 = kitty.probe(function(ok)
        downgraded_cb = ok
      end, {
        ui_send = probe_opts.ui_send,
        termguicolors = false,
        env = probe_opts.env,
        uis = probe_opts.uis,
        neovide = false,
      })
      eq("unsupported", state4)
      assert.is_false(downgraded_cb)
      assert.is_truthy(reason4 and reason4:match("termguicolors"))
    end)

    it("marks Konsole unsupported even when a=q replies OK", function()
      local got_ok, got_reason
      kitty.probe(function(ok, reason)
        got_ok = ok
        got_reason = reason
      end, {
        ui_send = function() end,
        termguicolors = true,
        env = { KONSOLE_VERSION = "240800" },
        uis = { { stdout_tty = true } },
        neovide = false,
      })

      kitty._handle_term_response(string.format("\027_Gi=%d;OK\027\\", kitty.PROBE_IMAGE_ID))
      kitty._handle_term_response("\027P>|Konsole 24.08.0\027\\")
      kitty._handle_term_response("\027[?62;22c")

      eq("unsupported", kitty.get_probe_state())
      assert.is_false(got_ok)
      assert.is_truthy(got_reason and got_reason:match("Konsole"))
    end)

    it(
      "ignores uncorrelated stray DA1, fails on Kitty rejection, and requires live XTVERSION",
      function()
        -- A stray DA1 arriving before our probe's `a=q` reply (e.g., from Neovim's
        -- startup probe) must not prematurely mark a Kitty terminal unsupported.
        local stray_ok
        kitty.probe(function(ok)
          stray_ok = ok
        end, {
          ui_send = function() end,
          termguicolors = true,
          env = {},
          uis = { { stdout_tty = true } },
          neovide = false,
        })
        kitty._handle_term_response("\027[?62;22c")
        eq("probing", kitty.get_probe_state())
        kitty._handle_term_response(string.format("\027_Gi=%d;OK\027\\", kitty.PROBE_IMAGE_ID))
        kitty._handle_term_response("\027P>|kitty(0.39.0)\027\\")
        kitty._handle_term_response("\027[?62;22c")
        eq("supported", kitty.get_probe_state())
        assert.is_true(stray_ok)

        -- Explicit Kitty error reply resolves unsupported immediately on DA1 with status.
        kitty.reset()
        local rej_ok, rej_reason
        kitty.probe(function(ok, reason)
          rej_ok = ok
          rej_reason = reason
        end, {
          ui_send = function() end,
          termguicolors = true,
          env = {},
          uis = { { stdout_tty = true } },
          neovide = false,
        })
        kitty._handle_term_response(
          string.format("\027_Gi=%d;ENOSUPPORT\027\\", kitty.PROBE_IMAGE_ID)
        )
        kitty._handle_term_response("\027[?62;22c")
        eq("unsupported", kitty.get_probe_state())
        assert.is_false(rej_ok)
        assert.is_truthy(rej_reason and rej_reason:match("ENOSUPPORT"))

        -- Inherited server env vars (`KITTY_WINDOW_ID` / `TERM=xterm-kitty`) must
        -- not bypass live `XTVERSION` verification when a remote UI omits XTVERSION.
        kitty.reset()
        local no_xt_ok
        kitty.probe(function(ok)
          no_xt_ok = ok
        end, {
          ui_send = function() end,
          termguicolors = true,
          env = { KITTY_WINDOW_ID = "1", TERM = "xterm-kitty" },
          uis = { { stdout_tty = true } },
          neovide = false,
        })
        kitty._handle_term_response(string.format("\027_Gi=%d;OK\027\\", kitty.PROBE_IMAGE_ID))
        kitty._handle_term_response("\027[?62;22c")
        eq("unsupported", kitty.get_probe_state())
        assert.is_false(no_xt_ok)

        -- Non-Kitty terminals emitting only DA1 settle to unsupported on timeout.
        kitty.reset()
        local nk_ok
        kitty.probe(function(ok)
          nk_ok = ok
        end, {
          ui_send = function() end,
          termguicolors = true,
          env = { TERM = "alacritty" },
          uis = { { stdout_tty = true } },
          neovide = false,
          timeout_ms = 20,
        })
        kitty._handle_term_response("\027[?62;22c")
        vim.wait(120, function()
          return kitty.get_probe_state() ~= "probing"
        end)
        eq("unsupported", kitty.get_probe_state())
        assert.is_false(nk_ok)
      end
    )

    it("falls back to unsupported on probe timeout when no DA1 arrives", function()
      local got_ok, got_reason
      kitty.probe(function(ok, reason)
        got_ok = ok
        got_reason = reason
      end, {
        ui_send = function() end,
        termguicolors = true,
        env = { TERM = "xterm-kitty" },
        uis = { { stdout_tty = true } },
        neovide = false,
        timeout_ms = 20,
      })

      vim.wait(120, function()
        return kitty.get_probe_state() ~= "probing"
      end)
      eq("unsupported", kitty.get_probe_state())
      assert.is_false(got_ok)
      assert.is_truthy(got_reason and got_reason:match("timed out"))
    end)

    it(
      "notifies pending callbacks on session change and reset, and ignores stale scheduled timeouts",
      function()
        local cancelled_ok, cancelled_reason
        local base_opts = {
          ui_send = function() end,
          termguicolors = true,
          env = { TERM = "xterm-kitty" },
          uis = { { stdout_tty = true } },
          neovide = false,
        }

        -- Capture the first probe's timeout closure deterministically so the test
        -- exercises the stale-generation race without depending on wall-clock sleep.
        local orig_sw = vim.schedule_wrap
        local captured_timeouts = {}
        vim.schedule_wrap = function(fn)
          captured_timeouts[#captured_timeouts + 1] = fn
          return orig_sw(fn)
        end

        local ok_test, err_test = pcall(function()
          local st1 = kitty.probe(function(ok, reason)
            cancelled_ok = ok
            cancelled_reason = reason
          end, vim.tbl_extend("force", base_opts, { timeout_ms = 5000 }))
          eq("probing", st1)
          eq(1, #captured_timeouts)

          vim.api.nvim_exec_autocmds("OptionSet", { pattern = "termguicolors" })
          eq("idle", kitty.get_probe_state())
          assert.is_false(cancelled_ok)
          assert.is_truthy(cancelled_reason and cancelled_reason:match("cancelled"))

          local second_called = false
          local st2 = kitty.probe(function()
            second_called = true
          end, vim.tbl_extend("force", base_opts, { timeout_ms = 5000 }))
          eq("probing", st2)

          -- Invoke the stale first timeout directly: generation guard must ignore it.
          captured_timeouts[1]()
          eq("probing", kitty.get_probe_state())
          assert.is_false(second_called)

          -- `kitty.reset()` must also notify any pending probe callbacks.
          kitty.reset()
          assert.is_true(second_called)
        end)

        vim.schedule_wrap = orig_sw
        assert.is_true(ok_test, err_test)
      end
    )
  end)

  describe("cell pixel metrics", function()
    it(
      "follows override -> cached -> ioctl -> fallback precedence and rejects out-of-range values",
      function()
        -- Fallback when ioctl reports nothing.
        local fb = kitty.get_cell_px({
          ioctl_fn = function()
            return nil, nil
          end,
        })
        eq(kitty.DEFAULT_CELL_W, fb.width)
        eq(kitty.DEFAULT_CELL_H, fb.height)
        eq("fallback", fb.source)

        -- Ioctl value is cached until invalidated.
        local calls = 0
        local ioctl_mock = function()
          calls = calls + 1
          return 12, 26
        end
        local m1 = kitty.get_cell_px({ ioctl_fn = ioctl_mock })
        eq(12, m1.width)
        eq(26, m1.height)
        eq("ioctl", m1.source)
        eq(1, calls)

        local m2 = kitty.get_cell_px({ ioctl_fn = ioctl_mock })
        eq(12, m2.width)
        eq(1, calls)

        -- Out-of-range override is rejected (not clamped) and falls through to
        -- the next source so the renderer never draws with a wrong-but-in-range
        -- measurement; here it lands on the cached ioctl value.
        local ov = kitty.get_cell_px({ cell_px = { width = 500, height = 2 } })
        eq(12, ov.width)
        eq(26, ov.height)
        eq("ioctl", ov.source)

        -- An in-range override takes precedence over the cached ioctl value.
        local ov2 = kitty.get_cell_px({ cell_px = { width = 16, height = 32 } })
        eq(16, ov2.width)
        eq(32, ov2.height)
        eq("override", ov2.source)

        -- Invalidating forces re-query.
        kitty.invalidate_cell_px()
        local m3 = kitty.get_cell_px({ ioctl_fn = ioctl_mock })
        eq(12, m3.width)
        eq(2, calls)

        -- Large-font / high-DPI cell metrics (well past the old 48x96 cap) are
        -- accepted both as `ioctl` readings and as explicit overrides, and the
        -- same measurement reported by tmux is also preserved.
        kitty.invalidate_cell_px()
        local big_ioctl = kitty.get_cell_px({
          ioctl_fn = function()
            return 50, 100
          end,
        })
        eq(50, big_ioctl.width)
        eq(100, big_ioctl.height)
        eq("ioctl", big_ioctl.source)

        kitty.invalidate_cell_px()
        local big_ov = kitty.get_cell_px({ cell_px = { width = 50, height = 100 } })
        eq(50, big_ov.width)
        eq(100, big_ov.height)
        eq("override", big_ov.source)

        local ok_big, _, big_px = kitty.parse_tmux_info(
          "3.4|on|kitty(0.51.1)|xterm-256color|RGB|50|100|/dev/pts/1|%0|1|1|0"
        )
        assert.is_true(ok_big)
        eq(50, big_px.width)
        eq(100, big_px.height)
      end
    )
  end)

  describe("cubic Bézier RGBA rasteriser", function()
    local palette = {
      add = { gui = 0x20a040 },
      delete = { gui = 0xc03030 },
      change = { gui = 0x3060c0 },
    }

    local function rgba_at(res, px, py)
      local off = (py * res.px_w + px) * 4 + 1
      return res.rgba:byte(off, off + 3)
    end

    it("evaluates a symmetric horizontal-tangent cubic Bézier matching meld", function()
      eq(0, kitty.cubic_bezier_y(0))
      eq(1, kitty.cubic_bezier_y(1))
      assert.is_true(math.abs(kitty.cubic_bezier_y(0.5) - 0.5) < 1e-9)

      -- Odd symmetry around (0.5, 0.5) and strict monotonicity.
      local prev = 0
      for i = 1, 19 do
        local x = i / 20
        local y = kitty.cubic_bezier_y(x)
        local ym = kitty.cubic_bezier_y(1 - x)
        assert.is_true(y > prev)
        assert.is_true(math.abs((y + ym) - 1) < 1e-9)
        prev = y
      end

      -- Horizontal tangent at endpoints and midpoint slope ~2.0 (meld P1=(0.5,0), P2=(0.5,1)).
      assert.is_true(kitty.cubic_bezier_y(0.01) < 0.001)
      local slope_mid = (kitty.cubic_bezier_y(0.501) - kitty.cubic_bezier_y(0.499)) / 0.002
      assert.is_true(math.abs(slope_mid - 2.0) < 0.01)
    end)

    it(
      "returns an empty transparent buffer when there are no ribbons or frame exceeds raster budget",
      function()
        local res = kitty.rasterize_rgba({}, 4, 3, 10, 20, palette)
        eq(40, res.px_w)
        eq(60, res.px_h)
        eq(40 * 60 * 4, #res.rgba)
        assert.is_false(res.has_pixels)
        assert.is_nil(next(res.occupied))

        -- Oversized frame (`200 * 128 * 200 * 256 * 4` > 16 MiB) fails safely without allocating.
        local huge = kitty.rasterize_rgba(
          { { kind = "add", left_top = 0, left_bottom = 1, right_top = 0, right_bottom = 1 } },
          200,
          200,
          128,
          256,
          palette
        )
        assert.is_false(huge.has_pixels)
        eq("", huge.rgba)
      end
    )

    it("fills a flat ribbon with exact RGB, full alpha, and tight cell occupancy", function()
      local ribbons = {
        { kind = "change", left_top = 1, left_bottom = 2, right_top = 1, right_bottom = 2 },
      }
      local res = kitty.rasterize_rgba(ribbons, 3, 3, 8, 10, palette)
      assert.is_true(res.has_pixels)

      -- Row 0 (py=0..9) and row 2 (py=20..29) are completely transparent.
      local _, _, _, a_top = rgba_at(res, 12, 5)
      local _, _, _, a_bot = rgba_at(res, 12, 25)
      eq(0, a_top)
      eq(0, a_bot)

      -- Row 1 (py=10..19) is solid change colour (#3060c0, alpha=255).
      local r, g, b, a = rgba_at(res, 12, 15)
      eq(0x30, r)
      eq(0x60, g)
      eq(0xc0, b)
      eq(255, a)

      -- Only row 1 cells (indices 3, 4, 5) are occupied.
      assert.is_nil(res.occupied[0])
      assert.is_true(res.occupied[3])
      assert.is_true(res.occupied[4])
      assert.is_true(res.occupied[5])
      assert.is_nil(res.occupied[6])
    end)

    it("produces anti-aliased edges along sloped cubic Bézier curves", function()
      local ribbons = {
        { kind = "add", left_top = 0, left_bottom = 1, right_top = 2, right_bottom = 3 },
      }
      local res = kitty.rasterize_rgba(ribbons, 4, 4, 10, 20, palette)
      assert.is_true(res.has_pixels)

      -- Left edge starts inside row 0; right edge ends inside row 2.
      local _, _, _, a_left_in = rgba_at(res, 0, 10)
      local _, _, _, a_left_out = rgba_at(res, 0, 50)
      local _, _, _, a_right_in = rgba_at(res, 39, 50)
      local _, _, _, a_right_out = rgba_at(res, 39, 10)
      eq(255, a_left_in)
      eq(0, a_left_out)
      eq(255, a_right_in)
      eq(0, a_right_out)

      -- Sloped interior columns have partial-alpha anti-aliased edge pixels.
      local partial_count = 0
      for py = 0, res.px_h - 1 do
        local _, _, _, a = rgba_at(res, 20, py)
        if a > 0 and a < 255 then
          partial_count = partial_count + 1
        end
      end
      assert.is_true(partial_count >= 2, "expected anti-aliased edge pixels on sloped Bézier")
    end)

    it("blends touching sloped ribbons seamlessly with zero translucent seam", function()
      local ribbons = {
        { kind = "change", left_top = 0, left_bottom = 1, right_top = 1, right_bottom = 2 },
        { kind = "add", left_top = 1, left_bottom = 2, right_top = 2, right_bottom = 3 },
      }
      local res = kitty.rasterize_rgba(ribbons, 4, 4, 10, 20, palette)

      -- Along the middle column (px=20), every pixel strictly between the outer
      -- top and bottom edges of the combined band must stay fully opaque (255),
      -- including pixels crossed by the shared diagonal seam.
      local blended_seam_pixels = 0
      for py = 15, 45 do
        local r, g, b, a = rgba_at(res, 20, py)
        eq(255, a)
        if
          not (r == 0x30 and g == 0x60 and b == 0xc0)
          and not (r == 0x20 and g == 0xa0 and b == 0x40)
        then
          blended_seam_pixels = blended_seam_pixels + 1
        end
      end
      assert.is_true(blended_seam_pixels >= 1, "expected smooth blended RGB along shared boundary")
    end)

    it("handles BOF 0-line tips visibly and preserves negative off-screen gap slopes", function()
      local bof = kitty.rasterize_rgba(
        { { kind = "add", left_top = 0, left_bottom = 0, right_top = 0, right_bottom = 2 } },
        4,
        3,
        10,
        20,
        palette
      )
      local _, _, _, a_bof = rgba_at(bof, 0, 1)
      eq(255, a_bof)

      -- Non-BOF 0-line tip at row 1 (`y = 20`, `cell_h = 20`) is 4px tall and
      -- sits flush against the cell-row boundary (`[16, 20)`) so its bottom
      -- edge coincides with the next cell's top.
      local non_bof = kitty.rasterize_rgba(
        { { kind = "add", left_top = 1, left_bottom = 1, right_top = 1, right_bottom = 2 } },
        4,
        3,
        10,
        20,
        palette
      )
      local _, _, _, a_above_tip = rgba_at(non_bof, 0, 15)
      local _, _, _, a_tip_top = rgba_at(non_bof, 0, 16)
      local _, _, _, a_tip_bot = rgba_at(non_bof, 0, 19)
      eq(0, a_above_tip)
      eq(255, a_tip_top)
      eq(255, a_tip_bot)

      local offscreen = kitty.rasterize_rgba(
        { { kind = "add", left_top = -3, left_bottom = -3, right_top = 1, right_bottom = 2 } },
        4,
        3,
        10,
        20,
        palette
      )
      -- Left edge is off-screen above row 0 so px=0 at py=0 must stay transparent.
      local _, _, _, a_left_top = rgba_at(offscreen, 0, 0)
      eq(0, a_left_top)
      -- Right edge at row 1 (py=30) must be opaque.
      local _, _, _, a_right = rgba_at(offscreen, 39, 30)
      eq(255, a_right)
    end)

    it(
      "computes exact subsample union coverage for overlapping ribbons and exact non-zero occupancy",
      function()
        -- Adjacent change + add where the add's expanded 0-line left tip overlaps
        -- the change ribbon: pixel (1, 6) must receive exact union alpha (75),
        -- never double-counted additive alpha (112).
        local ov = kitty.rasterize_rgba({
          { kind = "change", left_top = 0, left_bottom = 1, right_top = 1, right_bottom = 2 },
          { kind = "add", left_top = 1, left_bottom = 1, right_top = 2, right_bottom = 3 },
        }, 3, 8, 4, 6, palette)
        local _, _, _, a_ov = rgba_at(ov, 1, 6)
        eq(75, a_ov)

        -- Every cell marked occupied must contain at least one pixel with alpha > 0,
        -- even when tiny sub-threshold coverages round to alpha 0.
        local grazing = kitty.rasterize_rgba({
          { kind = "add", left_top = -40, left_bottom = -39, right_top = 0, right_bottom = 1 },
        }, 8, 3, 4, 6, palette)
        for row = 0, 2 do
          for col = 0, 7 do
            local has_nz = false
            for dy = 0, 5 do
              for dx = 0, 3 do
                local _, _, _, a = rgba_at(grazing, col * 4 + dx, row * 6 + dy)
                if a > 0 then
                  has_nz = true
                  break
                end
              end
              if has_nz then
                break
              end
            end
            eq(has_nz, grazing.occupied[row * 8 + col] == true)
          end
        end
      end
    )

    it("draws a contiguous semi-visible divider stroke through occupied centre cells", function()
      local sep_color = 0x808080
      -- Ribbon occupies the bottom half of row 0 in the centre column (cols=3 -> sep_col=1).
      local ribbons = {
        { kind = "change", left_top = 0.5, left_bottom = 1.5, right_top = 0.5, right_bottom = 1.5 },
      }
      local res = kitty.rasterize_rgba(ribbons, 3, 2, 10, 20, palette, sep_color)
      -- `sep_col = 1`, `cell_w = 10`, `stroke_w = 1` -> `sep_px = 10 + 4 = 14`.
      local sep_px = 14

      -- Above the ribbon inside occupied centre cell (row 0, py=2): 100% opaque `sep_color`.
      local r_out, g_out, b_out, a_out = rgba_at(res, sep_px, 2)
      eq(0x80, r_out)
      eq(0x80, g_out)
      eq(0x80, b_out)
      eq(255, a_out)

      -- Adjacent pixel off the stroke in empty space stays transparent.
      local _, _, _, a_adj = rgba_at(res, sep_px - 1, 2)
      eq(0, a_adj)

      -- Inside the solid ribbon along the stroke (py=15): semi-visible blend of
      -- `#3060c0` (65%) and `#808080` (35%), opaque (`alpha = 255`).
      local r_in, g_in, b_in, a_in = rgba_at(res, sep_px, 15)
      local alpha = kitty.SEP_RIBBON_ALPHA
      eq(math.floor(0x30 * (1 - alpha) + 0x80 * alpha + 0.5), r_in)
      eq(math.floor(0x60 * (1 - alpha) + 0x80 * alpha + 0.5), g_in)
      eq(math.floor(0xc0 * (1 - alpha) + 0x80 * alpha + 0.5), b_in)
      eq(255, a_in)

      -- Solid ribbon pixel off the centre stroke keeps untouched ribbon RGB.
      local r_off, g_off, b_off, a_off = rgba_at(res, 2, 15)
      eq(0x30, r_off)
      eq(0x60, g_off)
      eq(0xc0, b_off)
      eq(255, a_off)

      -- Inverted `WinSeparator` bar (e.g., `pablo` `bg=#ffffff, fg=#000000`):
      -- fills the centre column bar semi-visibly with `bg` and centre stroke with `fg`.
      local res_inv = kitty.rasterize_rgba(ribbons, 3, 2, 10, 20, palette, {
        fg = 0x000000,
        bg = 0xffffff,
      })
      local r_bar_empty, g_bar_empty, b_bar_empty, a_bar_empty = rgba_at(res_inv, 11, 2)
      eq(0xff, r_bar_empty)
      eq(0xff, g_bar_empty)
      eq(0xff, b_bar_empty)
      eq(255, a_bar_empty)

      local r_bar_in, g_bar_in, b_bar_in, a_bar_in = rgba_at(res_inv, 11, 15)
      eq(math.floor(0x30 * (1 - alpha) + 0xff * alpha + 0.5), r_bar_in)
      eq(math.floor(0x60 * (1 - alpha) + 0xff * alpha + 0.5), g_bar_in)
      eq(math.floor(0xc0 * (1 - alpha) + 0xff * alpha + 0.5), b_bar_in)
      eq(255, a_bar_in)

      local r_str_in, _, _, a_str_in = rgba_at(res_inv, sep_px, 15)
      eq(math.floor(0x30 * (1 - alpha) + 0x00 * alpha + 0.5), r_str_in)
      eq(255, a_str_in)
    end)
  end)

  describe("Kitty U=1 transport and KITTY_RENDERER backend", function()
    local api = vim.api
    local async = require("diffview.async")
    local config = require("diffview.config")
    local connector_ribbons = require("diffview.scene.connector_ribbons")
    local Diff2Hor = require("diffview.scene.layouts.diff_2_hor").Diff2Hor
    local rt = connector_ribbons._test
    local noop_async = async.wrap(function(_, cb)
      cb()
    end)

    it("encodes chunked a=T,f=32,U=1,C=1,q=2 transmissions and d=I deletions", function()
      local small = kitty.encode_transmit(0x445601, "1234", 1, 1, 1, 1)
      assert.is_truthy(small:find("a=T,f=32,s=1,v=1,c=1,r=1,U=1,C=1,q=2,i=4478465,m=0;", 1, true))
      assert.is_truthy(small:find("MTIzNA==\027\\", 1, true))

      -- Raw payload > 4096 base64 bytes splits into m=1 ... m=0 chunks.
      local big_rgba = string.rep("\255", 4000) -- 5336 base64 bytes -> 2 chunks
      local big = kitty.encode_transmit(0x445602, big_rgba, 20, 50, 2, 2, { compress = false })
      assert.is_truthy(big:find("m=1;", 1, true))
      assert.is_truthy(big:find("\027_Gm=0;", 1, true))

      local del = kitty.encode_delete(0x445601)
      eq("\027_Ga=d,d=I,i=4478465,q=2\027\\", del)
    end)

    it("compresses repetitive RGBA frames with zlib FFI (`o=z`) when smaller than raw", function()
      local raw = string.rep("\x30\x60\xc0\xff", 2000) -- 8000 bytes
      local comp, did_comp = kitty.zlib_compress(raw)
      if did_comp then
        assert.is_true(#comp < #raw / 10, "expected strong zlib compression on solid RGBA")
        local tx = kitty.encode_transmit(0x445603, raw, 20, 100, 2, 5)
        assert.is_truthy(
          tx:find("a=T,f=32,o=z,s=20,v=100,c=2,r=5,U=1,C=1,q=2,i=4478467,m=0;", 1, true)
        )
        assert.is_true(#tx < 500, "expected compressed frame to fit in a single tiny chunk")
      else
        -- Graceful raw fallback if system libz is unavailable.
        eq(raw, comp)
      end
    end)

    it("wraps each Kitty chunk in tmux DCS passthrough and probes tmux client metadata", function()
      local wrapped_del = kitty.encode_delete(0x445601, { tmux = true })
      eq("\027Ptmux;\027\027_Ga=d,d=I,i=4478465,q=2\027\027\\\027\\", wrapped_del)

      -- Multi-chunk transmit wraps each APC chunk in its own DCS envelope.
      local big_rgba = string.rep("\255", 4000)
      local wrapped_tx = kitty.encode_transmit(0x445602, big_rgba, 20, 50, 2, 2, {
        compress = false,
        tmux = true,
      })
      local dcs_count = 0
      for _ in wrapped_tx:gmatch("\027Ptmux;") do
        dcs_count = dcs_count + 1
      end
      eq(2, dcs_count)

      -- `parse_tmux_info` validates version, allow-passthrough (including tmux 3.3
      -- numeric flag `1`), focus-events, single attached client, RGB, and outer terminal.
      local ok_g, reason_g, px_g = kitty.parse_tmux_info(
        "3.4|on|ghostty 1.1.0|xterm-ghostty|RGB,extkeys|12|26|/dev/pts/3|%0|1|1|0\n"
      )
      assert.is_true(ok_g)
      assert.is_nil(reason_g)
      eq(12, px_g.width)
      eq(26, px_g.height)

      -- tmux 3.3a reports `allow-passthrough` as numeric `1`.
      local ok_33, reason_33 =
        kitty.parse_tmux_info("3.3a|1|kitty(0.35.0)|xterm-kitty|RGB|10|20|/dev/pts/1|%0|1|1|0")
      assert.is_true(ok_33)
      assert.is_nil(reason_33)

      local ok_old, r_old =
        kitty.parse_tmux_info("3.2a|on|kitty(0.35.0)|xterm-kitty|RGB|10|20|/dev/pts/1|%0|1|1|0")
      assert.is_false(ok_old)
      assert.is_truthy(r_old and r_old:match("3%.3"))

      local ok_off, r_off =
        kitty.parse_tmux_info("3.4|off|kitty(0.35.0)|xterm-kitty|RGB|10|20|/dev/pts/1|%0|1|1|0")
      assert.is_false(ok_off)
      assert.is_truthy(r_off and r_off:match("allow%-passthrough"))

      local ok_nofocus, r_nofocus =
        kitty.parse_tmux_info("3.4|on|kitty(0.35.0)|xterm-kitty|RGB|10|20|/dev/pts/1|%0|0|1|0")
      assert.is_false(ok_nofocus)
      assert.is_truthy(r_nofocus and r_nofocus:match("focus%-events"))

      local ok_multi, r_multi =
        kitty.parse_tmux_info("3.4|on|kitty(0.35.0)|xterm-kitty|RGB|10|20|/dev/pts/1|%0|1|2|0")
      assert.is_false(ok_multi)
      assert.is_truthy(r_multi and r_multi:match("multiple tmux clients"))

      local ok_noattach, r_noattach =
        kitty.parse_tmux_info("3.4|on|kitty(0.35.0)|xterm-kitty|RGB|10|20|/dev/pts/1|%0|1||0")
      assert.is_false(ok_noattach)
      assert.is_truthy(r_noattach and r_noattach:match("no tmux client"))

      local ok_linked, r_linked =
        kitty.parse_tmux_info("3.4|on|kitty(0.35.0)|xterm-kitty|RGB|10|20|/dev/pts/1|%0|1|1|1")
      assert.is_false(ok_linked)
      assert.is_truthy(r_linked and r_linked:match("linked"))

      local ok_norgb, r_norgb =
        kitty.parse_tmux_info("3.4|all|kitty(0.35.0)|xterm-kitty|extkeys|10|20|/dev/pts/1|%0|1|1|0")
      assert.is_false(ok_norgb)
      assert.is_truthy(r_norgb and r_norgb:match("RGB"))

      local ok_kon, r_kon =
        kitty.parse_tmux_info("3.4|on|Konsole 24.08|xterm-256color|RGB|10|20|/dev/pts/1|%0|1|1|0")
      assert.is_false(ok_kon)
      assert.is_truthy(r_kon and r_kon:match("Konsole"))

      -- Missing, zero, or out-of-range client cell pixel dimensions (e.g., when
      -- an intermediate container PTY drops `ws_xpixel`/`ws_ypixel`) must fail
      -- the tmux probe rather than letting `get_cell_px` accept tmux's synthetic
      -- `16x32` pane PTY default.
      for _, bad_px in ipairs({
        "3.4|on|kitty(0.51.1)|xterm-256color|RGB|126|0|/dev/pts/1|%0|1|1|0",
        "3.4|on|kitty(0.51.1)|xterm-256color|RGB|0|0|/dev/pts/1|%0|1|1|0",
        "3.4|on|kitty(0.51.1)|xterm-256color|RGB|||/dev/pts/1|%0|1|1|0",
        "3.4|on|kitty(0.51.1)|xterm-256color|RGB|133|32|/dev/pts/1|%0|1|1|0",
      }) do
        local ok_bad, r_bad, px_bad = kitty.parse_tmux_info(bad_px)
        assert.is_false(ok_bad)
        assert.is_nil(px_bad)
        assert.is_truthy(r_bad and r_bad:match("cell pixel dimensions"))
      end

      -- Full async tmux probe (targeting `TMUX_PANE` via `-t`) + FocusGained
      -- full capability re-validation (upgrade & downgrade) + DCS cleanup after
      -- session invalidation + tmux probe timeout + sibling process ID isolation.
      local sys_calls = {}
      local sent = {}
      local refreshed = 0
      kitty.set_refresh_callback(function()
        refreshed = refreshed + 1
      end)

      local probe_done = false
      local tmux_reply =
        "3.4|all|kitty(0.39.0)|xterm-kitty|RGB,hyperlinks|14|28|/dev/pts/2|%7|1|1|0\n"
      kitty.probe(function(ok)
        probe_done = ok
      end, {
        ui_send = function(data)
          sent[#sent + 1] = data
        end,
        termguicolors = true,
        env = { TMUX = "/tmp/tmux-1000/default,1,0", TMUX_PANE = "%7" },
        uis = { { stdout_tty = true } },
        neovide = false,
        system_fn = function(cmd, _, on_exit)
          sys_calls[#sys_calls + 1] = cmd
          on_exit({ code = 0, stdout = tmux_reply })
        end,
      })

      vim.wait(200, function()
        return kitty.get_probe_state() ~= "probing"
      end)
      assert.is_true(probe_done)
      eq("supported", kitty.get_probe_state())
      assert.is_true(kitty.is_tmux_passthrough())
      -- Explicitly targets `-t %7` so focus shifts cannot read another pane's setting.
      eq("-t", sys_calls[1][3])
      eq("%7", sys_calls[1][4])
      local px = kitty.get_cell_px()
      eq(14, px.width)
      eq(28, px.height)
      eq("tmux", px.source)

      -- Rejects metadata from a mismatched pane ID.
      local ok_mismatch, r_mismatch =
        kitty.parse_tmux_info("3.4|all|kitty(0.39.0)|xterm-kitty|RGB|14|28|/dev/pts/2|%9\n", "%7")
      assert.is_false(ok_mismatch)
      assert.is_truthy(r_mismatch and r_mismatch:match("mismatch"))

      -- Render a frame through `create_renderer` and verify DCS wrapping.
      local renderer = kitty.create_renderer({
        ui_send = function(data)
          sent[#sent + 1] = data
        end,
        write_divider = function() end,
        close_slot_float = function() end,
        build_render_key = function(tag)
          return tag
        end,
      })
      local slot = { buf = 1, float_win = 1 }
      renderer.render_slot({
        slot = slot,
        ribbons = {
          { kind = "add", left_top = 0, left_bottom = 1, right_top = 0, right_bottom = 1 },
        },
        width = 3,
        height = 2,
        palette = { add = { gui = 0x20a040 } },
        style = "kitty",
        sep_char = "│",
        is_empty = false,
      })
      eq(1, #sent)
      assert.is_truthy(sent[1]:sub(1, 7) == "\027Ptmux;")

      -- Trigger `FocusGained` with updated cell size: re-queries `-t %7` and updates metrics.
      tmux_reply = "3.4|all|kitty(0.39.0)|xterm-kitty|RGB,hyperlinks|16|32|/dev/pts/2|%7|1|1|0\n"
      api.nvim_exec_autocmds("FocusGained", {})
      vim.wait(200, function()
        return refreshed >= 1
      end)
      eq(1, refreshed)
      eq("-t", sys_calls[2][3])
      eq("%7", sys_calls[2][4])
      local px_after = kitty.get_cell_px()
      eq(16, px_after.width)
      eq(32, px_after.height)
      eq("tmux", px_after.source)

      -- Reattaching via an unsupported client (Konsole) downgrades `probe_state` to `unsupported`.
      tmux_reply = "3.4|all|Konsole 24.08|xterm-256color|RGB|10|20|/dev/pts/2|%7|1|1|0\n"
      api.nvim_exec_autocmds("FocusGained", {})
      vim.wait(200, function()
        return refreshed >= 2
      end)
      eq("unsupported", kitty.get_probe_state())
      assert.is_false(kitty.is_tmux_passthrough())

      -- Destroying the previously transmitted slot STILL emits DCS-wrapped delete
      -- using its stored `st.tmux` transport even after `using_tmux` became false.
      renderer.destroy_slot(slot)
      eq(2, #sent)
      assert.is_truthy(sent[2]:sub(1, 7) == "\027Ptmux;")

      -- Reattaching back to Kitty retries and recovers `supported` on `FocusGained`.
      tmux_reply = "3.4|all|kitty(0.39.0)|xterm-kitty|RGB|14|28|/dev/pts/2|%7|1|1|0\n"
      api.nvim_exec_autocmds("FocusGained", {})
      vim.wait(200, function()
        return kitty.get_probe_state() == "supported"
      end)
      eq("supported", kitty.get_probe_state())
      assert.is_true(kitty.is_tmux_passthrough())

      -- Session invalidation (`OptionSet termguicolors`) clears `using_tmux`, yet
      -- slot cleanup triggered during downgrade still wraps its delete in DCS.
      local slot_inv = { buf = 1, float_win = 1 }
      renderer.render_slot({
        slot = slot_inv,
        ribbons = {
          { kind = "add", left_top = 0, left_bottom = 1, right_top = 0, right_bottom = 1 },
        },
        width = 3,
        height = 2,
        palette = { add = { gui = 0x20a040 } },
        style = "kitty",
        sep_char = "│",
        is_empty = false,
      })
      api.nvim_exec_autocmds("OptionSet", { pattern = "termguicolors" })
      assert.is_false(kitty.is_tmux_passthrough())
      renderer.destroy_slot(slot_inv)
      assert.is_truthy(sent[#sent]:sub(1, 7) == "\027Ptmux;")

      -- Hanging tmux subprocess times out cleanly and kills the handle.
      kitty.reset()
      local killed = false
      local timeout_ok, timeout_reason
      kitty.probe(function(ok, reason)
        timeout_ok = ok
        timeout_reason = reason
      end, {
        ui_send = function() end,
        termguicolors = true,
        env = { TMUX = "/tmp/tmux-1000/default,1,0", TMUX_PANE = "%7" },
        uis = { { stdout_tty = true } },
        neovide = false,
        timeout_ms = 25,
        system_fn = function()
          return {
            kill = function()
              killed = true
            end,
          }
        end,
      })
      vim.wait(150, function()
        return kitty.get_probe_state() ~= "probing"
      end)
      eq("unsupported", kitty.get_probe_state())
      assert.is_false(timeout_ok)
      assert.is_truthy(timeout_reason and timeout_reason:match("timed out"))
      assert.is_true(killed)

      -- Trigger `FocusGained` while a refresh is already in flight: the second
      -- event must coalesce into a trailing refresh rather than being dropped.
      kitty.reset()
      local pending_cbs = {}
      local coalesce_refreshed = 0
      kitty.set_refresh_callback(function()
        coalesce_refreshed = coalesce_refreshed + 1
      end)
      kitty.probe(nil, {
        ui_send = function() end,
        termguicolors = true,
        env = { TMUX = "/tmp/tmux-1000/default,1,0", TMUX_PANE = "%7" },
        uis = { { stdout_tty = true } },
        neovide = false,
        system_fn = function(_, _, on_exit)
          if #pending_cbs == 0 then
            pending_cbs[1] = "initial"
            on_exit({
              code = 0,
              stdout = "3.4|all|kitty(0.39.0)|xterm-kitty|RGB|14|28|/dev/pts/2|%7|1|1|0\n",
            })
          else
            pending_cbs[#pending_cbs + 1] = on_exit
          end
        end,
      })
      vim.wait(100, function()
        return kitty.get_probe_state() == "supported"
      end)
      eq("supported", kitty.get_probe_state())
      api.nvim_exec_autocmds("FocusGained", {})
      api.nvim_exec_autocmds("FocusGained", {})
      eq(2, #pending_cbs) -- first refresh in flight; second queued as trailing
      -- First refresh reports Konsole; trailing refresh reports Kitty with new cell size.
      pending_cbs[2]({
        code = 0,
        stdout = "3.4|all|Konsole 24.08|xterm-256color|RGB|10|20|/dev/pts/2|%7|1|1|0\n",
      })
      vim.wait(100, function()
        return #pending_cbs == 3
      end)
      eq(3, #pending_cbs)
      pending_cbs[3]({
        code = 0,
        stdout = "3.4|all|kitty(0.39.0)|xterm-kitty|RGB|18|36|/dev/pts/2|%7|1|1|0\n",
      })
      vim.wait(100, function()
        return coalesce_refreshed >= 2 and kitty.get_probe_state() == "supported"
      end)
      eq("supported", kitty.get_probe_state())
      eq(18, kitty.get_cell_px().width)
      eq(36, kitty.get_cell_px().height)

      -- Inside tmux, `get_cell_px()` must never fall back to `query_tiocgwinsz()`
      -- (which reads tmux's synthetic `16x32` pane PTY default), and `VimResized`
      -- keeps cached tmux metrics while the async refresh is in flight before
      -- downgrading cleanly if client cell dimensions disappear.
      kitty.reset()
      local ioctl_called = 0
      local orig_ioctl = kitty.query_tiocgwinsz
      kitty.query_tiocgwinsz = function()
        ioctl_called = ioctl_called + 1
        return 16, 32
      end

      local ok_tmux_px, err_tmux_px = pcall(function()
        local resize_cbs = {}
        local reply = "3.4|on|kitty(0.51.1)|xterm-256color|RGB|126|0|/dev/pts/1|%7|1|1|0\n"
        local bad_ok, bad_reason
        kitty.probe(function(ok, reason)
          bad_ok = ok
          bad_reason = reason
        end, {
          ui_send = function() end,
          termguicolors = true,
          env = { TMUX = "/tmp/tmux-0/default,36,1", TMUX_PANE = "%7" },
          uis = { { stdout_tty = true } },
          neovide = false,
          system_fn = function(_, _, on_exit)
            if reply == "defer" then
              resize_cbs[#resize_cbs + 1] = on_exit
            else
              on_exit({ code = 0, stdout = reply })
            end
          end,
        })
        vim.wait(100, function()
          return kitty.get_probe_state() ~= "probing"
        end)
        assert.is_false(bad_ok)
        eq("unsupported", kitty.get_probe_state())
        assert.is_false(kitty.is_tmux_passthrough())
        assert.is_truthy(bad_reason and bad_reason:match("cell pixel dimensions"))

        -- Pane-PTY `ioctl` must be skipped inside tmux; returns unverified fallback.
        local fb_px = kitty.get_cell_px()
        eq("fallback", fb_px.source)
        eq(0, ioctl_called)

        -- Explicit `cell_px` override still works inside tmux.
        local ov_px = kitty.get_cell_px({ cell_px = { width = 14, height = 29 } })
        eq("override", ov_px.source)
        eq(14, ov_px.width)
        eq(29, ov_px.height)

        -- Recovering valid client cell metrics on `FocusGained` upgrades to supported.
        reply = "3.4|on|kitty(0.51.1)|xterm-256color|RGB|14|29|/dev/pts/1|%7|1|1|0\n"
        api.nvim_exec_autocmds("FocusGained", {})
        vim.wait(100, function()
          return kitty.get_probe_state() == "supported"
        end)
        eq("supported", kitty.get_probe_state())
        eq(14, kitty.get_cell_px().width)
        eq(29, kitty.get_cell_px().height)
        eq("tmux", kitty.get_cell_px().source)

        -- On `VimResized` inside tmux, previous verified metrics stay cached while
        -- the async refresh is in flight (no bogus pane-PTY `ioctl` or flash).
        reply = "defer"
        api.nvim_exec_autocmds("VimResized", {})
        eq(1, #resize_cbs)
        eq(14, kitty.get_cell_px().width)
        eq(29, kitty.get_cell_px().height)
        eq("tmux", kitty.get_cell_px().source)
        eq(0, ioctl_called)

        -- If the resize wipes client cell metrics to `0x0`, the refresh downgrades
        -- to unsupported and `get_cell_px()` returns fallback without calling ioctl.
        resize_cbs[1]({
          code = 0,
          stdout = "3.4|on|kitty(0.51.1)|xterm-256color|RGB|0|0|/dev/pts/1|%7|1|1|0\n",
        })
        vim.wait(100, function()
          return kitty.get_probe_state() == "unsupported"
        end)
        eq("unsupported", kitty.get_probe_state())
        assert.is_false(kitty.is_tmux_passthrough())
        eq("fallback", kitty.get_cell_px().source)
        eq(0, ioctl_called)
      end)

      kitty.query_tiocgwinsz = orig_ioctl
      assert.is_true(ok_tmux_px, err_tmux_px)

      -- Sibling Neovim processes (distinct PIDs, including `pid` and `pid + 3072`)
      -- allocate disjoint image IDs across the 24-bit pool.
      kitty._set_id_pool_seed(1001)
      local slot_p1 = { buf = 1, float_win = 1 }
      local r_p1 = kitty.create_renderer({
        ui_send = function() end,
        write_divider = function() end,
        close_slot_float = function() end,
        build_render_key = function(tag)
          return tag
        end,
        cell_px_opts = { cell_px = { width = 10, height = 20 } },
      })
      r_p1.render_slot({
        slot = slot_p1,
        ribbons = {
          { kind = "add", left_top = 0, left_bottom = 1, right_top = 0, right_bottom = 1 },
        },
        width = 3,
        height = 2,
        palette = { add = { gui = 0x20a040 } },
        style = "kitty",
        sep_char = "│",
        is_empty = false,
      })
      local p1_id1, p1_id2 = slot_p1.backend_state.ids[1], slot_p1.backend_state.ids[2]
      assert.is_true(p1_id1 >= 0x450000 and p1_id2 <= 0xFFFFFF)

      kitty._set_id_pool_seed(1001 + 3072)
      local slot_p2 = { buf = 1, float_win = 1 }
      r_p1.render_slot({
        slot = slot_p2,
        ribbons = {
          { kind = "add", left_top = 0, left_bottom = 1, right_top = 0, right_bottom = 1 },
        },
        width = 3,
        height = 2,
        palette = { add = { gui = 0x20a040 } },
        style = "kitty",
        sep_char = "│",
        is_empty = false,
      })
      local p2_id1, p2_id2 = slot_p2.backend_state.ids[1], slot_p2.backend_state.ids[2]
      assert.is_true(p2_id1 >= 0x450000 and p2_id2 <= 0xFFFFFF)
      assert.are_not.equal(p1_id1, p2_id1)
      assert.are_not.equal(p1_id1, p2_id2)
      assert.are_not.equal(p1_id2, p2_id1)
      assert.are_not.equal(p1_id2, p2_id2)

      -- Retaining > 32 live slots exhausts the 64-ID bucket without reusing any
      -- live slot's IDs, falling back to Unicode until slots are destroyed.
      kitty.reset()
      local fb_exhaust = 0
      local r_ex = kitty.create_renderer({
        ui_send = function() end,
        write_divider = function() end,
        close_slot_float = function() end,
        build_render_key = function(tag)
          return tag
        end,
        fallback_render_slot = function()
          fb_exhaust = fb_exhaust + 1
        end,
        cell_px_opts = { cell_px = { width = 10, height = 20 } },
      })
      local live_slots = {}
      local seen_ids = {}
      for i = 1, 32 do
        local s = { buf = 1, float_win = 1 }
        r_ex.render_slot({
          slot = s,
          ribbons = {
            { kind = "add", left_top = 0, left_bottom = 1, right_top = 0, right_bottom = 1 },
          },
          width = 3,
          height = 2,
          palette = { add = { gui = 0x20a040 } },
          style = "kitty",
          sep_char = "│",
          is_empty = false,
        })
        assert.is_not_nil(s.backend_state)
        for _, id in ipairs(s.backend_state.ids) do
          assert.is_nil(seen_ids[id], "duplicate live image ID allocated at slot " .. i)
          seen_ids[id] = true
        end
        live_slots[i] = s
      end
      -- 33rd live slot cannot collide with any live ID; falls back cleanly to Unicode.
      local s33 = { buf = 1, float_win = 1 }
      r_ex.render_slot({
        slot = s33,
        ribbons = {
          { kind = "add", left_top = 0, left_bottom = 1, right_top = 0, right_bottom = 1 },
        },
        width = 3,
        height = 2,
        palette = { add = { gui = 0x20a040 } },
        style = "kitty",
        sep_char = "│",
        is_empty = false,
      })
      eq(1, fb_exhaust)
      assert.is_nil(s33.backend_state)
      -- Destroying one slot frees its IDs so the 33rd slot succeeds on the next render.
      r_ex.destroy_slot(live_slots[1])
      r_ex.render_slot({
        slot = s33,
        ribbons = {
          { kind = "add", left_top = 0, left_bottom = 1, right_top = 0, right_bottom = 1 },
        },
        width = 3,
        height = 2,
        palette = { add = { gui = 0x20a040 } },
        style = "kitty",
        sep_char = "│",
        is_empty = false,
      })
      assert.is_not_nil(s33.backend_state)
      eq(1, fb_exhaust)

      kitty.set_refresh_callback(nil)
    end)

    it("builds sparse U+10EEEE placeholder grids preserving WinSeparator on empty cells", function()
      local occupied = { [3] = true, [4] = true } -- row 1, cols 0 and 1 (width = 3)
      local lines, hls = kitty.build_placeholder_grid(0x445601, 3, 2, occupied, "│")
      eq(2, #lines)
      -- Row 0 has no occupied cells: native `WinSeparator` at centre col 1.
      eq(" │ ", lines[1])
      -- Row 1 has placeholders on cols 0..1 and space on col 2.
      local expected_c0 = kitty.PLACEHOLDER_CHAR .. kitty.DIACRITICS[1] .. kitty.DIACRITICS[0]
      local expected_c1 = kitty.PLACEHOLDER_CHAR .. kitty.DIACRITICS[1] .. kitty.DIACRITICS[1]
      eq(expected_c0 .. expected_c1 .. " ", lines[2])

      -- Image ID highlight carries exact 24-bit foreground colour.
      local id_hl = api.nvim_get_hl(0, { name = "DiffviewRibbonKitty_445601" })
      eq(0x445601, id_hl.fg)
      eq("WinSeparator", hls[1][4])
      eq("DiffviewRibbonKitty_445601", hls[2][4])
    end)

    it(
      "double-buffers frames, deletes both IDs on Ghostty grid resize, and frees IDs on destroy",
      function()
        local sent = {}
        local written_lines = {}
        local closed = false
        local renderer = kitty.create_renderer({
          ui_send = function(data)
            sent[#sent + 1] = data
          end,
          cell_px_opts = { cell_px = { width = 8, height = 16 } },
          write_divider = function(_, _, lines)
            written_lines[#written_lines + 1] = lines
          end,
          close_slot_float = function(slot)
            closed = true
            slot.backend_state = nil
          end,
          build_render_key = function(style_tag, ctx)
            local parts = { style_tag, ctx.width .. "x" .. ctx.height }
            for _, r in ipairs(ctx.ribbons) do
              parts[#parts + 1] = string.format("%s:%.1f,%.1f", r.kind, r.left_top, r.right_top)
            end
            return table.concat(parts, "|")
          end,
        })

        local palette = { add = { gui = 0x20a040 } }
        local slot = { buf = 1, float_win = 1 }
        local ctx1 = {
          slot = slot,
          ribbons = {
            { kind = "add", left_top = 0, left_bottom = 1, right_top = 0, right_bottom = 1 },
          },
          width = 3,
          height = 3,
          palette = palette,
          style = "kitty",
          sep_char = "│",
          is_empty = false,
        }

        -- Frame 1: transmits first buffered ID (`kitty.ID_POOL_START`).
        local id1 = kitty.ID_POOL_START
        local id2 = id1 + 1
        renderer.render_slot(ctx1)
        eq(1, #sent)
        assert.is_truthy(sent[1]:find("i=" .. id1 .. ",", 1, true))
        assert.is_truthy(written_lines[1][1]:find(kitty.PLACEHOLDER_CHAR, 1, true))

        -- Identical frame is a cache hit (zero extra sends).
        renderer.render_slot(ctx1)
        eq(1, #sent)

        -- Frame 2 (same grid, moved ribbon): transmits second ID without
        -- synchronously deleting the first ID so the previous frame stays visible
        -- until Neovim's TUI flushes the updated placeholder cells (no flicker).
        local ctx2 = vim.tbl_extend("force", ctx1, {
          ribbons = {
            { kind = "add", left_top = 1, left_bottom = 2, right_top = 1, right_bottom = 2 },
          },
        })
        renderer.render_slot(ctx2)
        eq(2, #sent)
        assert.is_truthy(sent[2]:find("i=" .. id2 .. ",", 1, true))

        -- Frame 3 (resized grid): deletes BOTH uploaded buffered IDs first
        -- (Ghostty requirement), then transmits.
        local ctx3 = vim.tbl_extend("force", ctx2, { height = 4 })
        renderer.render_slot(ctx3)
        eq(5, #sent)
        eq(kitty.encode_delete(id1), sent[3])
        eq(kitty.encode_delete(id2), sent[4])
        assert.is_truthy(sent[5]:find("r=4,U=1", 1, true))

        -- Destroy deletes the uploaded image ID and closes the float.
        renderer.destroy_slot(slot)
        eq(6, #sent)
        eq(kitty.encode_delete(id1), sent[6])
        assert.is_true(closed)
      end
    )

    it(
      "integrates with ConnectorRibbons: auto upgrades after probe, kitty warns once when unsupported",
      function()
        -- Config accepts `style = "kitty"`.
        config.setup({
          view = { connector_ribbons = { enabled = true, style = "kitty", width = 3 } },
        })
        eq("kitty", config.get_config().view.connector_ribbons.style)

        -- When probe resolves supported, both `"kitty"` and `"auto"` resolve to `RENDERERS.kitty`.
        local sent = {}
        kitty.probe(nil, {
          ui_send = function(data)
            sent[#sent + 1] = data
          end,
          termguicolors = true,
          env = { TERM = "xterm-kitty" },
          uis = { { stdout_tty = true } },
          neovide = false,
        })
        kitty._handle_term_response(string.format("\027_Gi=%d;OK\027\\", kitty.PROBE_IMAGE_ID))
        kitty._handle_term_response("\027P>|kitty(0.39.0)\027\\")
        kitty._handle_term_response("\027[?62;22c")
        eq("supported", kitty.get_probe_state())
        eq("kitty", rt.resolve_renderer("kitty").name)
        eq("kitty", rt.resolve_renderer("auto").name)

        -- Under `ambiwidth=double`, `U+10EEEE` placeholders become double-width,
        -- so resolver falls back safely to Unicode.
        local orig_ambi = vim.o.ambiwidth
        local ok_ambi, err_ambi = pcall(function()
          vim.o.ambiwidth = "double"
          assert.is_false(kitty.placeholder_is_single_width())
          eq("unicode", rt.resolve_renderer("kitty").name)
          eq("unicode", rt.resolve_renderer("auto").name)
        end)
        vim.o.ambiwidth = orig_ambi
        assert.is_true(ok_ambi, err_ambi)

        -- Re-establish supported probe + verified cell metrics after the `OptionSet ambiwidth` reset above.
        kitty.probe(nil, {
          ui_send = function() end,
          termguicolors = true,
          env = { TERM = "xterm-kitty" },
          uis = { { stdout_tty = true } },
          neovide = false,
        })
        kitty._handle_term_response(string.format("\027_Gi=%d;OK\027\\", kitty.PROBE_IMAGE_ID))
        kitty._handle_term_response("\027P>|kitty(0.39.0)\027\\")
        kitty._handle_term_response("\027[?62;22c")
        eq("supported", kitty.get_probe_state())
        kitty.get_cell_px({
          ioctl_fn = function()
            return 10, 20
          end,
        })

        -- Render a real Diff2Hor layout with `style = "auto"` and verify U+10EEEE placeholders are written.
        local orig_tab = api.nvim_get_current_tabpage()
        vim.cmd("tabnew")
        local tab = api.nvim_get_current_tabpage()
        local pivot = api.nvim_get_current_win()
        local buf_a = api.nvim_create_buf(false, true)
        local buf_b = api.nvim_create_buf(false, true)
        api.nvim_buf_set_lines(buf_a, 0, -1, false, { "same", "old" })
        api.nvim_buf_set_lines(buf_b, 0, -1, false, { "same", "new1", "new2" })

        config.setup({
          view = { connector_ribbons = { enabled = true, style = "auto", width = 4 } },
        })
        local layout = Diff2Hor({
          a = {
            is_valid = function()
              return false
            end,
          },
          b = {
            is_valid = function()
              return false
            end,
          },
        })
        layout.open_files = noop_async
        layout:create(pivot)
        api.nvim_win_set_buf(layout.a.id, buf_a)
        api.nvim_win_set_buf(layout.b.id, buf_b)
        layout.a.is_nulled = function()
          return false
        end
        layout.b.is_nulled = function()
          return false
        end
        api.nvim_set_hl(0, "DiffChange", { bg = 0x1f2f4a })
        api.nvim_set_hl(0, "DiffAdd", { bg = 0x1f3a1f })

        -- Non-zero `winblend` on the overlay float must be reset to 0 and placeholder
        -- highlights must specify `blend = 0` so image-ID RGB values are never altered.
        layout.ribbons:invalidate()
        layout.ribbons:render()
        eq("kitty", layout.ribbons._renderer.name)
        local slot = layout.ribbons.slots[1]
        api.nvim_set_option_value("winblend", 20, { win = slot.float_win })
        layout.ribbons:invalidate()
        layout.ribbons:render()
        eq(0, api.nvim_get_option_value("winblend", { win = slot.float_win }))
        local lines = api.nvim_buf_get_lines(slot.buf, 0, -1, false)
        local found_placeholder = false
        for _, line in ipairs(lines) do
          if line:find(kitty.PLACEHOLDER_CHAR, 1, true) then
            found_placeholder = true
            break
          end
        end
        assert.is_true(
          found_placeholder,
          "expected Kitty U+10EEEE placeholder cells in overlay buffer"
        )

        -- Placeholder highlight carries `blend = 0`.
        local kitty_hl = api.nvim_get_hl(0, {
          name = string.format(
            "DiffviewRibbonKitty_%06x",
            slot.backend_state.ids[slot.backend_state.active_idx]
          ),
        })
        eq(0, kitty_hl.blend)

        -- Session eligibility change (`OptionSet termguicolors`) immediately downgrades
        -- active Kitty ribbon instances back to Unicode via the refresh callback.
        api.nvim_exec_autocmds("OptionSet", { pattern = "termguicolors" })
        vim.wait(100, function()
          return layout.ribbons._renderer.name == "unicode"
        end)
        eq("unicode", layout.ribbons._renderer.name)

        layout:destroy()
        pcall(api.nvim_set_current_tabpage, tab)
        pcall(vim.cmd, "tabclose!")
        if api.nvim_tabpage_is_valid(orig_tab) then
          pcall(api.nvim_set_current_tabpage, orig_tab)
        end

        -- When unsupported, `style = "kitty"` warns once and falls back to Unicode.
        kitty.reset()
        local warnings = {}
        local orig_notify = vim.notify
        vim.notify = function(msg, level)
          if level == vim.log.levels.WARN then
            warnings[#warnings + 1] = msg
          end
        end

        local ok, err = pcall(function()
          kitty.probe(nil, {
            ui_send = false,
            termguicolors = true,
            env = {},
            uis = { { stdout_tty = true } },
            neovide = false,
          })
          eq("unsupported", kitty.get_probe_state())
          eq("unicode", rt.resolve_renderer("kitty").name)
          eq("unicode", rt.resolve_renderer("auto").name)

          local cr = connector_ribbons.ConnectorRibbons({ windows = {} })
          cr:_check_kitty_warning("kitty")
          eq(1, #warnings)
          assert.is_truthy(warnings[1]:match("kitty"))
          -- Idempotent on repeated renders.
          cr:_check_kitty_warning("kitty")
          eq(1, #warnings)
          -- Silent for `style = "auto"`.
          cr:_check_kitty_warning("auto")
          eq(1, #warnings)
        end)

        vim.notify = orig_notify
        config.setup({})
        assert.is_true(ok, err)
      end
    )

    it(
      "recycles image IDs on destroy and falls back to Unicode on fallback metrics or tall dividers",
      function()
        local sent = {}
        local fallback_calls = 0
        local renderer = kitty.create_renderer({
          write_divider = function() end,
          close_slot_float = function() end,
          build_render_key = function(prefix, ctx)
            return prefix .. ":" .. #ctx.ribbons
          end,
          fallback_render_slot = function()
            fallback_calls = fallback_calls + 1
          end,
          ui_send = function(data)
            sent[#sent + 1] = data
          end,
          cell_px_opts = { cell_px = { width = 10, height = 20 } },
        })

        local palette = { change = { gui = 0x3060c0 } }
        local ribbons =
          { { kind = "change", left_top = 0, left_bottom = 1, right_top = 0, right_bottom = 1 } }

        -- Create and destroy a slot twice: recycled IDs match the first pair.
        local slot1 = { buf = 1, float_win = 1 }
        renderer.render_slot({
          slot = slot1,
          ribbons = ribbons,
          width = 3,
          height = 4,
          palette = palette,
          style = "kitty",
          sep_char = "│",
          is_empty = false,
        })
        local first_ids = { slot1.backend_state.ids[1], slot1.backend_state.ids[2] }
        renderer.destroy_slot(slot1)
        assert.is_nil(slot1.backend_state)

        local slot2 = { buf = 1, float_win = 1 }
        renderer.render_slot({
          slot = slot2,
          ribbons = ribbons,
          width = 3,
          height = 4,
          palette = palette,
          style = "kitty",
          sep_char = "│",
          is_empty = false,
        })
        eq(first_ids[1], slot2.backend_state.ids[1])
        eq(first_ids[2], slot2.backend_state.ids[2])

        -- Tall divider (> 297 rows) delegates to `fallback_render_slot` instead of truncating.
        local sent_before_tall = #sent
        renderer.render_slot({
          slot = slot2,
          ribbons = ribbons,
          width = 3,
          height = kitty.MAX_PLACEHOLDER_ROWS + 1,
          palette = palette,
          style = "kitty",
          sep_char = "│",
          is_empty = false,
        })
        eq(1, fallback_calls)
        -- Active image deleted, no new `a=T` transmitted.
        assert.is_nil(sent[#sent]:find("a=T", 1, true))
        assert.is_true(#sent >= sent_before_tall)

        -- Unknown cell metrics (`source = "fallback"`) delegates to `fallback_render_slot`.
        local fb_renderer = kitty.create_renderer({
          write_divider = function() end,
          close_slot_float = function() end,
          build_render_key = function(prefix)
            return prefix
          end,
          fallback_render_slot = function()
            fallback_calls = fallback_calls + 1
          end,
          ui_send = function(data)
            sent[#sent + 1] = data
          end,
          cell_px_opts = {
            ioctl_fn = function()
              return nil, nil
            end,
          },
        })
        kitty.invalidate_cell_px()
        local sent_before_fb = #sent
        fb_renderer.render_slot({
          slot = { buf = 1, float_win = 1 },
          ribbons = ribbons,
          width = 3,
          height = 4,
          palette = palette,
          style = "kitty",
          sep_char = "│",
          is_empty = false,
        })
        eq(2, fallback_calls)
        eq(sent_before_fb, #sent)
      end
    )
  end)

  describe("protocol primitives", function()
    it("wraps a Kitty APC sequence in DCS passthrough by doubling embedded ESCs", function()
      -- Inner ESCs become `ESC ESC` and the envelope closes with `ESC \`.
      local inner = "\027_Ga=d,d=I,i=4478465,q=2\027\\"
      local wrapped = kitty.wrap_tmux_passthrough(inner)
      eq("\027Ptmux;\027\027_Ga=d,d=I,i=4478465,q=2\027\027\\\027\\", wrapped)
      -- Payloads without ESC still get the envelope and no escape doubling.
      eq("\027Ptmux;hello\027\\", kitty.wrap_tmux_passthrough("hello"))
    end)

    it("builds a probe sequence covering Kitty APC, XTVERSION, and DA1", function()
      local seq = kitty.build_probe_sequence()
      -- Kitty APC query with `U=1` using the dedicated probe image ID.
      assert.is_truthy(seq:find("\027_Ga=q,", 1, true))
      assert.is_truthy(seq:find(string.format("i=%d,", kitty.PROBE_IMAGE_ID), 1, true))
      assert.is_truthy(seq:find(",U=1;AAAA\027\\", 1, true))
      -- Followed by `XTVERSION` secondary DA and DA1 completion sentinel.
      assert.is_truthy(seq:find("\027[>q", 1, true))
      assert.is_truthy(seq:find("\027[c", 1, true))
      -- Order: APC, then XTVERSION, then DA1.
      local apc_end = seq:find("\027\\", 1, true)
      local xtversion = seq:find("\027[>q", 1, true)
      local da1 = seq:find("\027[c", 1, true)
      assert.is_true(apc_end < xtversion)
      assert.is_true(xtversion < da1)
    end)

    it("base64-encodes binary data, padding with `=` up to a 4-byte multiple", function()
      -- RFC 4648 test vectors.
      eq("", kitty.base64_encode(""))
      eq("Zg==", kitty.base64_encode("f"))
      eq("Zm8=", kitty.base64_encode("fo"))
      eq("Zm9v", kitty.base64_encode("foo"))
      eq("Zm9vYg==", kitty.base64_encode("foob"))
      eq("Zm9vYmE=", kitty.base64_encode("fooba"))
      eq("Zm9vYmFy", kitty.base64_encode("foobar"))
      -- All 256 byte values round-trip (length doubles by 4/3 ratio).
      local all_bytes = {}
      for i = 0, 255 do
        all_bytes[#all_bytes + 1] = string.char(i)
      end
      local raw = table.concat(all_bytes)
      local encoded = kitty.base64_encode(raw)
      eq(math.ceil(#raw / 3) * 4, #encoded)
      -- Decoded via `vim.base64.decode` when available matches original.
      if vim.base64 and vim.base64.decode then
        eq(raw, vim.base64.decode(encoded))
      end
    end)

    it(
      "partitions Kitty image IDs per-process so concurrent Neovim instances never collide",
      function()
        -- `_set_id_pool_seed` deterministically derives each instance's `ID_POOL_START`
        -- bucket inside the `0x450000..0xFFFFFF` namespace.
        kitty._set_id_pool_seed(0x1234)
        local start_a = kitty.ID_POOL_START
        kitty._set_id_pool_seed(0x5678)
        local start_b = kitty.ID_POOL_START
        assert.is_true(start_a ~= start_b)
        -- Each start sits on a 64-ID boundary (`ID_BUCKET_SIZE`) inside the namespace.
        assert.is_true(start_a >= 0x450000 and start_a <= 0xFFFFFF)
        assert.is_true(start_b >= 0x450000 and start_b <= 0xFFFFFF)
        eq(0, (start_a - 0x450000) % 64)
        eq(0, (start_b - 0x450000) % 64)
        -- The same seed is deterministic.
        kitty._set_id_pool_seed(0x1234)
        eq(start_a, kitty.ID_POOL_START)
      end
    )

    it(
      "clears the placeholder foreground-colour highlight cache without touching probe state",
      function()
        -- Transmit one frame so the backend populates its hl cache via `build_placeholder_grid`.
        local sent = {}
        local renderer = kitty.create_renderer({
          ui_send = function(data)
            sent[#sent + 1] = data
          end,
          cell_px_opts = { cell_px = { width = 8, height = 16 } },
          write_divider = function() end,
          close_slot_float = function() end,
          build_render_key = function(tag, ctx)
            return tag .. ":" .. ctx.width .. "x" .. ctx.height
          end,
        })
        renderer.render_slot({
          slot = { buf = 1, float_win = 1 },
          ribbons = {
            { kind = "add", left_top = 0, left_bottom = 1, right_top = 0, right_bottom = 1 },
          },
          width = 3,
          height = 2,
          palette = { add = { gui = 0x20a040 } },
          style = "kitty",
          sep_char = "│",
          is_empty = false,
        })
        -- `clear_hl_cache` is idempotent, must not throw, and preserves any
        -- cached probe state (the next render still uses the same `ID_POOL_START` bucket).
        local before_start = kitty.ID_POOL_START
        assert.has_no.errors(function()
          kitty.clear_hl_cache()
          kitty.clear_hl_cache()
        end)
        eq(before_start, kitty.ID_POOL_START)
      end
    )
  end)
end)
