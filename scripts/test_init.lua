local M = {}

function M.root(root)
  local f = debug.getinfo(1, "S").source:sub(2)
  return vim.fn.fnamemodify(f, ":p:h:h") .. "/" .. (root or "")
end

---@param plugin string
---@param rev? string Commit SHA to pin to. When given, fetches only that
---                   commit instead of cloning the default branch.
function M.load(plugin, rev)
  local name = plugin:match(".*/(.*)")
  local package_root = M.root(".tests/site/pack/deps/start/")
  local target = package_root .. name
  if vim.loop.fs_stat(target) then
    return
  end
  print("Installing " .. plugin .. (rev and (" @ " .. rev) or ""))
  vim.fn.mkdir(package_root, "p")
  local url = "https://github.com/" .. plugin .. ".git"
  if rev then
    -- Mirror the pinned-fetch pattern used by the `.dev/lua/plenary`
    -- target in the Makefile: init, add remote, fetch just the pinned
    -- SHA, check it out.
    vim.fn.system({ "git", "init", "-q", target })
    vim.fn.system({ "git", "-C", target, "remote", "add", "origin", url })
    vim.fn.system({
      "git",
      "-C",
      target,
      "-c",
      "advice.detachedHead=false",
      "fetch",
      "--depth=1",
      "--filter=blob:none",
      "origin",
      rev,
    })
    vim.fn.system({
      "git",
      "-C",
      target,
      "-c",
      "advice.detachedHead=false",
      "checkout",
      "FETCH_HEAD",
    })
  else
    vim.fn.system({ "git", "clone", "--depth=1", url, target })
  end
end

---Read the pinned plenary SHA from `scripts/plenary.rev`. The same file
---is read by the Makefile so the LuaLS vendor and the test-time clone
---stay in lockstep.
local function plenary_rev()
  local f = io.open(M.root("scripts/plenary.rev"), "r")
  if not f then
    return nil
  end
  local rev = f:read("*l")
  f:close()
  return rev and rev:match("^%s*(%S+)")
end

function M.setup()
  vim.g.loaded_netrw = 1
  vim.g.loaded_netrwPlugin = 1
  vim.cmd([[set runtimepath=$VIMRUNTIME]])
  -- Swap files serve no purpose in the headless test runner and force
  -- Neovim to lazily create the swap directory under `XDG_STATE_HOME`,
  -- which can intermittently fail with E303 when that mkdir races other
  -- state writes. Disable them so tests can create named buffers freely.
  vim.opt.swapfile = false
  vim.opt.shadafile = "NONE"
  vim.opt.runtimepath:append(M.root())
  vim.opt.packpath = { M.root(".tests/site") }
  M.load("nvim-lua/plenary.nvim", plenary_rev())
  -- Give each parallel test worker its own `XDG_*` root inside Neovim's
  -- per-process temp dir (cleaned up automatically on exit) so workers
  -- cannot race on `mkdir` or clobber shared state/cache files.
  local xdg_root = vim.fn.fnamemodify(vim.fn.tempname(), ":h") .. "/xdg"
  vim.env.XDG_CONFIG_HOME = xdg_root .. "/config"
  vim.env.XDG_DATA_HOME = xdg_root .. "/data"
  vim.env.XDG_STATE_HOME = xdg_root .. "/state"
  vim.env.XDG_CACHE_HOME = xdg_root .. "/cache"
  require("diffview.tests.init")
end

M.setup()
