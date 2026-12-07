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
    end)
  end)

  describe("TermResponse parsing and U=1 verification", function()
    it("parses Kitty APC, XTVERSION, CSI 16t, and DA1 responses", function()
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

      local p_16t = kitty.parse_term_response("\027[6;24;12t")
      eq("csi16t", p_16t.kind)
      eq(12, p_16t.width)
      eq(24, p_16t.height)

      local p_da1 = kitty.parse_term_response("\027[?62;22c")
      eq("da1", p_da1.kind)
    end)

    it("accepts Kitty >= 0.28 and Ghostty, and rejects Konsole, WezTerm, and old Kitty", function()
      assert.is_true(kitty.supports_unicode_placeholders("kitty(0.28.0)"))
      assert.is_true(kitty.supports_unicode_placeholders("kitty(0.39.1)"))
      assert.is_true(kitty.supports_unicode_placeholders("ghostty 1.1.0"))

      assert.is_false(kitty.supports_unicode_placeholders("kitty(0.27.1)"))
      assert.is_false(kitty.supports_unicode_placeholders("Konsole 24.08.0"))
      assert.is_false(kitty.supports_unicode_placeholders("WezTerm 20240203"))

      -- Env fallback when XTVERSION is absent.
      assert.is_true(kitty.supports_unicode_placeholders(nil, { TERM = "xterm-kitty" }))
      assert.is_true(kitty.supports_unicode_placeholders(nil, { TERM_PROGRAM = "ghostty" }))
      assert.is_false(kitty.supports_unicode_placeholders(nil, { TERM = "xterm-256color" }))
    end)
  end)

  describe("in-band probe state machine", function()
    it("resolves supported on Kitty APC OK + XTVERSION + CSI 16t + DA1 and caches metrics", function()
      local sent = {}
      local results = {}
      local state = kitty.probe(function(ok, reason)
        results[#results + 1] = { ok = ok, reason = reason }
      end, {
        ui_send = function(data)
          sent[#sent + 1] = data
        end,
        termguicolors = true,
        env = { TERM = "xterm-kitty" },
        uis = { { stdout_tty = true } },
        neovide = false,
      })

      eq("probing", state)
      eq(1, #sent)
      assert.is_truthy(sent[1]:find("a=q", 1, true))
      assert.is_truthy(sent[1]:find("U=1", 1, true))
      assert.is_truthy(sent[1]:find("\027[16t", 1, true))
      assert.is_truthy(sent[1]:find("\027[c", 1, true))

      -- Second caller while in flight queues without re-sending.
      local state2 = kitty.probe(function(ok)
        results[#results + 1] = { ok = ok, second = true }
      end)
      eq("probing", state2)
      eq(1, #sent)

      kitty._handle_term_response(string.format("\027_Gi=%d;OK\027\\", kitty.PROBE_IMAGE_ID))
      kitty._handle_term_response("\027P>|ghostty 1.1.0\027\\")
      kitty._handle_term_response("\027[6;28;14t")
      kitty._handle_term_response("\027[?62;22c")

      eq("supported", kitty.get_probe_state())
      eq(2, #results)
      assert.is_true(results[1].ok)
      assert.is_nil(results[1].reason)
      assert.is_true(results[2].ok)
      assert.is_true(results[2].second)

      local px = kitty.get_cell_px()
      eq(14, px.width)
      eq(28, px.height)
      eq("csi16t", px.source)

      -- Cached probe resolves immediately without sending again.
      local cached_cb = false
      local state3 = kitty.probe(function(ok)
        cached_cb = ok
      end)
      eq("supported", state3)
      assert.is_true(cached_cb)
      eq(1, #sent)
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

    it("marks non-Kitty terminals unsupported immediately on DA1", function()
      local got_ok
      kitty.probe(function(ok)
        got_ok = ok
      end, {
        ui_send = function() end,
        termguicolors = true,
        env = { TERM = "alacritty" },
        uis = { { stdout_tty = true } },
        neovide = false,
      })

      kitty._handle_term_response("\027[?62;22c")
      eq("unsupported", kitty.get_probe_state())
      assert.is_false(got_ok)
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
