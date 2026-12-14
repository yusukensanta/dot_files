-- No forced `Gitsigns refresh` on BufEnter/FocusGained: gitsigns watches the
-- git dir itself and updates its signs on write.

-- Next/prev hunk navigation with diff-mode fallback lives on `]c`/`[c` in the
-- gitsigns plugin spec below (its `keys` table sets expr = true).

return {
  {
    "NeogitOrg/neogit",
    cmd = "Neogit",
    dependencies = {
      "nvim-lua/plenary.nvim",
      "dlyongemallo/diffview-plus.nvim",
      "ibhagwan/fzf-lua",
    },
    config = function()
      require("neogit").setup({
        graph_style = "unicode", -- "ascii", "unicode"
        integrations = {
          telescope = false,
          diffview = true,
          fzf_lua = true,
        },
      })
    end,
    keys = {
      { "<leader>gg",  "<cmd>Neogit<cr>",        desc = "Neogit - Open" },
      { "<leader>gcm", "<cmd>Neogit commit<cr>", desc = "Neogit - Commit" },
      { "<leader>gp",  "<cmd>Neogit push<cr>",   desc = "Neogit - Push" },
      { "<leader>gl",  "<cmd>Neogit log<cr>",    desc = "Neogit - Log" },
      { "<leader>gbr", "<cmd>Neogit branch<cr>", desc = "Neogit - Branch" },
      { "<leader>gs",  "<cmd>Neogit<cr>",        desc = "Neogit - Status" },
    },
  },
  {
    "lewis6991/gitsigns.nvim",
    event = { "BufReadPre", "BufNewFile" },
    opts = {
      diff_opts = {
        algorithm = "patience",
        internal = true,
      },
    },
    keys = {
      -- n and x: in Visual mode the command gets the selected lines as its
      -- range, staging/resetting only those. stage_hunk on a staged hunk
      -- unstages it (replaces the deprecated undo_stage_hunk).
      { "<leader>hs", ":Gitsigns stage_hunk<CR>", mode = { "n", "x" }, desc = "Gitsigns - Stage/unstage hunk" },
      { "<leader>hr", ":Gitsigns reset_hunk<CR>", mode = { "n", "x" }, desc = "Gitsigns - Reset hunk" },
      { "<leader>hS", ":Gitsigns stage_buffer<CR>",                     desc = "Gitsigns - Stage buffer" },
      { "<leader>hR", ":Gitsigns reset_buffer<CR>",                     desc = "Gitsigns - Reset buffer" },
      { "<leader>hp", ":Gitsigns preview_hunk<CR>",                     desc = "Gitsigns - Preview hunk" },
      { "<leader>hb", ":Gitsigns blame_line<CR>",                       desc = "Gitsigns - Blame line" },
      { "<leader>ht", ":Gitsigns diffthis<CR>",                         desc = "Gitsigns - Diff this" },
      { "<leader>hD", function() require("gitsigns").diffthis("~") end, desc = "Gitsigns - Diff this ~" },
      { "<leader>hd", ":Gitsigns preview_hunk_inline<CR>",              desc = "Gitsigns - Preview hunk inline" },
      {
        "]c",
        function()
          if vim.wo.diff then return "]c" end
          vim.schedule(function() require("gitsigns").nav_hunk("next") end)
          return "<Ignore>"
        end,
        expr = true,
        desc = "Next hunk"
      },
      {
        "[c",
        function()
          if vim.wo.diff then return "[c" end
          vim.schedule(function() require("gitsigns").nav_hunk("prev") end)
          return "<Ignore>"
        end,
        expr = true,
        desc = "Prev hunk"
      },
      { "<leader>gbt", function() require("gitsigns").blame() end, desc = "Gitsigns: full buffer blame" },
    },
  },
  {
    -- Maintained fork of sindrets/diffview.nvim (unchanged since 2024-08):
    -- same require("diffview") module and :Diffview* commands. Merge
    -- conflicts are resolved in its merge_tool view below, which Neogit opens
    -- for a conflicted file (no separate conflict-marker plugin).
    "dlyongemallo/diffview-plus.nvim",
    cmd = { "DiffviewOpen", "DiffviewClose", "DiffviewToggleFiles", "DiffviewFocusFiles", "DiffviewRefresh", "DiffviewFileHistory" },
    config = function()
      require("diffview").setup({
        enhanced_diff_hl = true, -- Enable better diff highlighting
        use_icons = true,
        show_help_hints = true,
        view = {
          default = {
            layout = "diff2_horizontal",
            winbar_info = true, -- Show file info in winbar
          },
          merge_tool = {
            layout = "diff3_horizontal",
            disable_diagnostics = true,
            winbar_info = true,
          },
          file_history = {
            layout = "diff2_horizontal",
            winbar_info = true,
          },
        },
      })
    end,
    keys = {
      { "<leader>gd", "<cmd>DiffviewOpen<cr>",          desc = "Diffview - Open" },
      { "<leader>gD", "<cmd>DiffviewClose<cr>",         desc = "Diffview - Close" },
      { "<leader>gF", "<cmd>DiffviewFileHistory<cr>",   desc = "Diffview - File" },
      { "<leader>gH", "<cmd>DiffviewFileHistory %<cr>", desc = "Diffview - Current File History" },
    },
  },
  {
    -- Git links via snacks.gitbrowse (snacks is already loaded). "permalink"
    -- pins the URL to the current commit; in Visual mode it covers the
    -- selected lines.
    "folke/snacks.nvim",
    keys = {
      {
        "<leader>gy",
        function()
          Snacks.gitbrowse({
            what = "permalink",
            notify = false,
            open = function(url)
              vim.fn.setreg("+", url)
              vim.notify("Copied " .. url)
            end,
          })
        end,
        mode = { "n", "x" },
        desc = "Git - Yank permalink",
      },
      { "<leader>gY", function() Snacks.gitbrowse({ what = "permalink" }) end, mode = { "n", "x" }, desc = "Git - Open permalink" },
    },
  },
}
