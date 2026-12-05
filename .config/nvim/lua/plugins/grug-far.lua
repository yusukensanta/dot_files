-- grug-far.nvim — project-wide find and replace in an editable buffer
-- (ripgrep underneath, which is already installed). Keys sit in the <leader>s
-- group next to the other Snacks / search helpers.
return {
  {
    "MagicDuck/grug-far.nvim",
    cmd = "GrugFar",
    opts = {},
    keys = {
      { "<leader>sr", function() require("grug-far").open() end, desc = "Search and replace (project)" },
      {
        "<leader>sw",
        function() require("grug-far").open({ prefills = { search = vim.fn.expand("<cword>") } }) end,
        desc = "Search and replace: word under cursor",
      },
      {
        "<leader>sr",
        function() require("grug-far").with_visual_selection() end,
        mode = "x",
        desc = "Search and replace: selection",
      },
    },
  },
}
