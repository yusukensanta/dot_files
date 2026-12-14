-- snacks.nvim — bigfile protection + styled vim.notify + indent guides (folke)
-- bigfile: disables treesitter/LSP features above 1.5 MB to prevent freezes.
-- notifier: replaces bare echoarea vim.notify with floating toasts, and shows
-- LSP progress (rust-analyzer indexing, gopls analysis, metals compile) as one
-- updating toast — see the LspProgress autocmd below.
-- indent: replaces lukas-reineke/indent-blankline.nvim — snacks core is already
-- loaded eagerly (lazy=false) for bigfile/notifier, so enabling its indent
-- module is zero marginal plugin load vs running ibl as a second plugin doing
-- the same job. Default filter() already excludes any buftype ~= "" (help,
-- oil, Trouble, aerial, Mason, Lazy, notify float, etc all use non-"" buftype),
-- matching ibl's old filetype exclude list without needing one here.
-- words: highlights the LSP references of the symbol under the cursor
-- (textDocument/documentHighlight); ]u/[u jump between them. LSP buffers only.
-- scratch: persistent per-project scratch buffers; zen: distraction-free window.
-- gitbrowse: its keys live in git-ops.lua with the other git keys.
-- All other snack components explicitly disabled — existing plugins cover their roles.
return {
  {
    "folke/snacks.nvim",
    priority = 1000,
    lazy = false,
    opts = {
      bigfile = { enabled = true, size = 1.5 * 1024 * 1024 },
      notifier = { enabled = true, timeout = 3000 },
      scratch = { enabled = true },
      zen = { enabled = true },
      words = { enabled = true },
      indent = {
        enabled = true,
        indent = { char = "│" },
        scope = { enabled = true, underline = true },
      },
    },
    init = function()
      -- snacks' "Simple LSP Progress" recipe (docs/notifier.md): one toast,
      -- replaced in place (same id) on each progress update.
      local spinner = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
      vim.api.nvim_create_autocmd("LspProgress", {
        group = vim.api.nvim_create_augroup("SnacksLspProgress", { clear = true }),
        ---@param ev {data: {client_id: integer, params: lsp.ProgressParams}}
        callback = function(ev)
          vim.notify(vim.lsp.status(), vim.log.levels.INFO, {
            id = "lsp_progress",
            title = "LSP Progress",
            opts = function(notif)
              notif.icon = ev.data.params.value.kind == "end" and " "
                or spinner[math.floor(vim.uv.hrtime() / (1e6 * 80)) % #spinner + 1]
            end,
          })
        end,
      })
    end,
    keys = {
      -- ]u/[u (u for "usage"), the same ]x/[x shape as ]d, ]c and ]n. Not
      -- ]]/[[: the ftplugins of Python, Go, Rust, Java and Markdown map those
      -- buffer-locally, which wins over a global map. Not ]r/[r: Neovim's own
      -- spelling motion (rare words).
      { "]u", function() Snacks.words.jump(vim.v.count1) end,  desc = "Next reference" },
      { "[u", function() Snacks.words.jump(-vim.v.count1) end, desc = "Prev reference" },
      { "<leader>un", function() Snacks.notifier.show_history() end, desc = "Snacks: notification history" },
      { "<leader>uN", function() Snacks.notifier.hide() end,         desc = "Snacks: dismiss notifications" },
      { "<leader>us", function() Snacks.scratch() end,               desc = "Snacks: toggle scratch buffer" },
      { "<leader>uS", function() Snacks.scratch.select() end,        desc = "Snacks: select scratch buffer" },
      { "<leader>uz", function() Snacks.zen() end,                   desc = "Snacks: zen mode" },
    },
  },
}
