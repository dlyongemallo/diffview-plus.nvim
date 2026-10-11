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

    it("rejects terminal multiplexers (tmux, screen, zellij)", function()
      for _, env in ipairs({
        { TMUX = "/tmp/tmux-1000/default,1,0" },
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
        assert.is_truthy(reason and reason:match("multiplexer"))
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
      local p_ok = kitty.parse_term_response(
        string.format("\027_Gi=%d;OK\027\\", kitty.PROBE_IMAGE_ID)
      )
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

    it("accepts Kitty >= 0.28 and Ghostty, and rejects Konsole, WezTerm, old/unparseable Kitty", function()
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

      -- Missing `XTVERSION` fails closed instead of trusting inherited env vars.
      assert.is_false(kitty.supports_unicode_placeholders(nil))
      assert.is_false(kitty.supports_unicode_placeholders(""))
    end)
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

    it("ignores uncorrelated stray DA1, fails on Kitty rejection, and requires live XTVERSION", function()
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
      kitty._handle_term_response(string.format("\027_Gi=%d;ENOSUPPORT\027\\", kitty.PROBE_IMAGE_ID))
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
    end)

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

    it("notifies pending callbacks on session change and reset, and ignores stale scheduled timeouts", function()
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
    end)
  end)

  describe("cell pixel metrics", function()
    it("follows override -> cached -> ioctl -> fallback precedence and clamps bounds", function()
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

      -- Explicit override bypasses cache and clamps extreme values.
      local ov = kitty.get_cell_px({ cell_px = { width = 500, height = 2 } })
      eq(128, ov.width)
      eq(6, ov.height)
      eq("override", ov.source)

      -- Invalidating forces re-query.
      kitty.invalidate_cell_px()
      local m3 = kitty.get_cell_px({ ioctl_fn = ioctl_mock })
      eq(12, m3.width)
      eq(2, calls)
    end)
  end)
end)
