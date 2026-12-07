local M = {}

function M.root(root)
  local f = debug.getinfo(1, "S").source:sub(2)
  return vim.fn.fnamemodify(f, ":p:h:h") .. "/" .. (root or "")
end

---@param plugin string
function M.load(plugin)
  local name = plugin:match(".*/(.*)")
  local package_root = M.root(".tests/site/pack/deps/start/")
  if not vim.loop.fs_stat(package_root .. name) then
    print("Installing " .. plugin)
    vim.fn.mkdir(package_root, "p")
    vim.fn.system({
      "git",
      "clone",
      "--depth=1",
      "https://github.com/" .. plugin .. ".git",
      package_root .. "/" .. name,
    })
  end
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
  M.load("nvim-lua/plenary.nvim")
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
