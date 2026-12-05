-- claudecode.nvim — connects the Claude Code CLI to the editor (MCP over a
-- local WebSocket): send a selection or buffer as context, review Claude's
-- edits as a diff inside nvim. Runs the CLI in snacks' terminal, which is
-- already loaded (plugins/snacks.lua).
--
-- Prefix <leader>C (capital): <leader>a is Aerial, and every free lowercase
-- letter is better kept for the plugin that owns the concept.
return {
  {
    "coder/claudecode.nvim",
    dependencies = { "folke/snacks.nvim" },
    opts = {},
    keys = {
      { "<leader>Cc", "<cmd>ClaudeCode<CR>",              desc = "Claude: toggle terminal" },
      { "<leader>Cf", "<cmd>ClaudeCodeFocus<CR>",         desc = "Claude: focus terminal" },
      { "<leader>Cr", "<cmd>ClaudeCode --resume<CR>",     desc = "Claude: resume a session" },
      { "<leader>CC", "<cmd>ClaudeCode --continue<CR>",   desc = "Claude: continue last session" },
      { "<leader>Cm", "<cmd>ClaudeCodeSelectModel<CR>",   desc = "Claude: select model" },
      { "<leader>Cb", "<cmd>ClaudeCodeAdd %<CR>",         desc = "Claude: add current buffer" },
      { "<leader>Cs", "<cmd>ClaudeCodeSend<CR>", mode = "v", desc = "Claude: send selection" },
      { "<leader>Ca", "<cmd>ClaudeCodeDiffAccept<CR>",    desc = "Claude: accept diff" },
      { "<leader>Cd", "<cmd>ClaudeCodeDiffDeny<CR>",      desc = "Claude: deny diff" },
    },
  },
}
