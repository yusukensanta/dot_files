-- A literal space, not "<space>": that notation is not expanded in Lua strings.
-- Set before the bootstrap, so config.keymaps still gets its leader when the
-- bootstrap fails and no plugin loads.
require("helpers.keys").set_leader(" ", "\\")

local lazypath = vim.fn.stdpath("data") .. "/lazy/lazy.nvim"
if not vim.uv.fs_stat(lazypath .. "/lua/lazy/init.lua") then
  -- Missing or incomplete: installed at lazy-lock.json's commit
  -- (helpers/lazy_bootstrap.lua). Without a pin, plugins are not loaded at
  -- all rather than run unpinned code.
  local ok, err = require("helpers.lazy_bootstrap").ensure(lazypath, vim.fn.stdpath("config") .. "/lazy-lock.json")
  if not ok then
    vim.api.nvim_echo({
      { "lazy.nvim not installed, plugins not loaded: " .. tostring(err), "ErrorMsg" },
    }, true, { err = true })
    return
  end
end

vim.opt.rtp:prepend(lazypath)

local ok, lazy = pcall(require, "lazy")
if not ok then
  vim.api.nvim_echo({ { "Failed to load lazy.nvim: " .. tostring(lazy), "ErrorMsg" } }, true, { err = true })
  return
end

-- `local.plugins` (lua/local/plugins/*.lua) is gitignored, host-specific,
-- and not synced — drop specs there to add or override (e.g. enabled = false)
-- plugins on one machine. lazy merges specs by plugin name. Imported only
-- when the directory exists: lazy raises "No specs found" for an empty or
-- missing module, which is the normal state on a fresh machine.
-- plugins/ holds the shared plugins (LSP, formatting, treesitter, DAP,
-- tests, editing, UI); plugins/lang/ one file per language, which adds that
-- language's servers, formatters, parsers and tools to the shared plugins.
local spec = { { import = "plugins" }, { import = "plugins.lang" } }
if vim.uv.fs_stat(vim.fn.stdpath("config") .. "/lua/local/plugins") then
  table.insert(spec, { import = "local.plugins" })
end

lazy.setup(spec, {
  rocks = { enabled = false },
})

-- <leader>L, not <leader>l: <leader>l is the prefix of <leader>lr/<leader>li
-- (lsp.lua), and a key that is both a mapping and a prefix only fires after
-- 'timeoutlen'.
require("helpers.keys").map("n", "<leader>L", lazy.show, "Show lazy.nvim menu")
