-- plantuml-previewer.vim — live PlantUML diagram preview in browser
-- Requires: java. Renders offline with a local plantuml.jar: the first of the
-- candidates below that exists becomes g:plantuml_previewer#plantuml_jar_path;
-- with none, the plugin falls back to the jar bundled in its own repo.
return {
  {
    "weirongxu/plantuml-previewer.vim",
    dependencies = {
      "tyru/open-browser.vim",
      "aklt/plantuml-syntax",
    },
    ft = { "plantuml" },
    init = function()
      local jar_candidates = {
        vim.fn.expand("~/.local/share/plantuml/plantuml.jar"),
        "/usr/share/plantuml/plantuml.jar",
        "/usr/local/share/plantuml/plantuml.jar",
        vim.fn.expand("~/plantuml.jar"),
      }
      for _, path in ipairs(jar_candidates) do
        if vim.fn.filereadable(path) == 1 then
          -- The "#" name the plugin's autoload reads (see :h
          -- g:plantuml_previewer#plantuml_jar_path); vim.g needs the [] form.
          vim.g["plantuml_previewer#plantuml_jar_path"] = path
          break
        end
      end
      if not vim.g["plantuml_previewer#plantuml_jar_path"] then
        -- Defer the notice to actually opening a plantuml buffer instead of
        -- firing on every Neovim startup (this init() always runs at
        -- startup regardless of the ft= lazy-load trigger).
        vim.api.nvim_create_autocmd("FileType", {
          pattern = "plantuml",
          once = true,
          callback = function()
            vim.notify(
              "plantuml.jar not found; using the plugin's bundled jar. Set g:plantuml_previewer#plantuml_jar_path to use another.",
              vim.log.levels.WARN
            )
          end,
        })
      end
    end,
  },
}
