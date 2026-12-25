-- Driven by test_nvim_config.sh: opens $PROBE_FILE in headless Neovim,
-- waits until the language servers named in $PROBE_CLIENTS (comma list)
-- attach, saves the file (running format-on-save), and writes what it saw
-- as JSON to $PROBE_OUT.
local out = { notifications = {}, prompts = {} }
vim.notify = function(msg, level)
  table.insert(out.notifications, { level = level, msg = tostring(msg) })
end
-- Headless, the default picker waits on stdin forever (e.g. Metals asking
-- to import a build). Record the question and cancel it.
vim.ui.select = function(_, opts, on_choice)
  table.insert(out.prompts, tostring(opts and opts.prompt))
  on_choice(nil, nil)
end

vim.cmd.edit(os.getenv("PROBE_FILE"))
local buf = vim.api.nvim_get_current_buf()
-- Where the cursor landed on open (after the cursor-restore autocmd).
out.cursor_line = vim.api.nvim_win_get_cursor(0)[1]

-- With PROBE_HIDE=1 the buffer is not in any window while its servers attach.
if os.getenv("PROBE_HIDE") == "1" then
  vim.cmd("hide enew")
end

local function client_names()
  local names = {}
  for _, c in ipairs(vim.lsp.get_clients({ bufnr = buf })) do
    names[#names + 1] = c.name
  end
  table.sort(names)
  return names
end

local want = vim.split(os.getenv("PROBE_CLIENTS") or "", ",", { trimempty = true })
local wait_ms = tonumber(os.getenv("PROBE_WAIT_MS") or "20000")
vim.wait(wait_ms, function()
  local have = client_names()
  for _, name in ipairs(want) do
    if not vim.tbl_contains(have, name) then
      return false
    end
  end
  return true
end, 100)
-- Give the servers a moment to publish diagnostics.
vim.wait(tonumber(os.getenv("PROBE_SETTLE_MS") or "1500"), function()
  return false
end, 100)

if os.getenv("PROBE_HIDE") == "1" then
  vim.cmd.buffer(buf)
end
out.clients = client_names()
out.filetype = vim.bo[buf].filetype
out.shiftwidth = vim.bo[buf].shiftwidth
out.expandtab = vim.bo[buf].expandtab
out.colorcolumn = vim.wo.colorcolumn
out.spell = vim.wo.spell
out.format_timeout_ms = vim.b[buf].format_timeout_ms or vim.NIL
out.treesitter = vim.treesitter.highlighter.active[buf] ~= nil

local ok, conform = pcall(require, "conform")
out.formatters = {}
if ok then
  for _, f in ipairs(conform.list_formatters_to_run(buf)) do
    out.formatters[#out.formatters + 1] = f.name
  end
end

out.diagnostic_sources = {}
for _, d in ipairs(vim.diagnostic.get(buf)) do
  if d.source and not vim.tbl_contains(out.diagnostic_sources, d.source) then
    out.diagnostic_sources[#out.diagnostic_sources + 1] = d.source
  end
end

-- With PROBE_FOLD="line": wait for a fold there, close all folds with zM and
-- record that fold and its text; then open all with zR. Before the save, whose
-- formatter may move the lines.
local fold_line = tonumber(os.getenv("PROBE_FOLD") or "")
if fold_line then
  vim.wait(10000, function()
    return vim.fn.foldlevel(fold_line) > 0
  end, 100)
  out.fold = { method = vim.wo.foldmethod, expr = tostring(vim.wo.foldexpr) }
  out.fold.closed_on_open = vim.fn.foldclosed(fold_line)
  vim.cmd("normal! zM")
  out.fold.first, out.fold.last = vim.fn.foldclosed(fold_line), vim.fn.foldclosedend(fold_line)
  local started = vim.uv.hrtime()
  out.fold.text = vim.fn.foldtextresult(fold_line)
  out.fold.text_ms = (vim.uv.hrtime() - started) / 1e6
  vim.cmd("normal! zR")
  out.fold.after_zR = vim.fn.foldclosed(fold_line)
  -- Without its servers, the buffer folds with treesitter again.
  if #out.clients > 0 then
    for _, c in ipairs(vim.lsp.get_clients({ bufnr = buf })) do
      c:stop(true)
    end
    vim.wait(10000, function()
      return #client_names() == 0 and vim.wo.foldexpr:match("treesitter") and vim.fn.foldlevel(fold_line) > 0
    end, 50)
    out.fold.stopped = { expr = tostring(vim.wo.foldexpr), level = vim.fn.foldlevel(fold_line) }
  end
end

if os.getenv("PROBE_SAVE") == "1" then
  vim.cmd("silent write")
  vim.wait(300, function()
    return false
  end, 50)
end

-- Debug adapters registered so far (only once a language loaded nvim-dap).
out.dap_adapters = {}
if package.loaded["dap"] then
  out.dap_adapters = vim.tbl_keys(require("dap").adapters)
  table.sort(out.dap_adapters)
end

-- With PROBE_NEOTEST=1: load neotest (as its first keymap would) and list
-- the adapters it was set up with.
if os.getenv("PROBE_NEOTEST") == "1" then
  require("lazy").load({ plugins = { "neotest" } })
  out.neotest_adapters = {}
  for _, adapter in ipairs(require("neotest.config").adapters) do
    out.neotest_adapters[#out.neotest_adapters + 1] = adapter.name
  end
  table.sort(out.neotest_adapters)
  out.golang_runner = require("neotest-golang.options").get().runner
end

-- With PROBE_KEYMAPS: what each key in the list below is mapped to in this
-- buffer, after the VeryLazy plugins load ("" when it is not mapped).
-- Neovim's own default mappings report their own rhs/desc.
if os.getenv("PROBE_KEYMAPS") == "1" then
  vim.api.nvim_exec_autocmds("User", { pattern = "VeryLazy" })
  vim.wait(1000, function()
    return false
  end, 100)
  local keys = {
    { "s", "<" }, { "s", ">" }, { "s", "<Space>" },
    { "x", "<" }, { "x", "<Space>" },
    { "n", "<Esc>" }, { "n", "<C-T>" }, { "n", "<C-N>" }, { "n", "<C-P>" }, { "n", "L" },
    { "i", "<M-l>" },
    { "n", "]t" }, { "n", "[t" }, { "n", "]T" }, { "n", "[T" },
    { "n", "]n" }, { "n", "[n" }, { "n", "]b" }, { "n", "[b" },
    { "n", "]]" }, { "n", "[[" }, { "n", "]u" }, { "n", "[u" },
    { "n", "<Space>l" }, { "n", "<Space>L" }, { "n", "<Space>lf" }, { "n", "<Space>ds" }, { "n", "<Space>dd" }, { "n", "<Space>ux" },
    { "n", "<Space>ca" }, { "n", "<Space>hu" }, { "n", "<Space>q" }, { "n", "<Space>xs" },
    { "n", "<Space>gy" }, { "x", "<Space>gy" }, { "n", "<Space>gY" },
    { "x", "<Space>hs" }, { "x", "<Space>cf" }, { "x", "<Space>ca" },
    { "x", "S" }, { "x", "gs" }, { "x", "gS" },
    { "n", "<Space><Tab>" },
    { "n", "<Space>Cc" }, { "n", "<Space>CC" }, { "n", "<Space>Ca" }, { "v", "<Space>Cs" },
    { "n", "<Space>sr" }, { "x", "<Space>sr" }, { "n", "<Space>sw" },
    { "n", "<Space>ss" }, { "n", "<Space>sS" }, { "n", "<Space>sz" }, { "n", "<Space>sn" }, { "n", "<Space>sb" },
    { "n", "<Space>un" }, { "n", "<Space>uN" }, { "n", "<Space>us" }, { "n", "<Space>uS" }, { "n", "<Space>uz" },
    { "n", "<Space>ao" }, { "n", "<Space>uu" },
    { "n", "<Space>gg" }, { "n", "<Space>gs" }, { "n", "zK" },
  }
  out.maps = {}
  for _, k in ipairs(keys) do
    local m = vim.fn.maparg(k[2], k[1], false, true)
    out.maps[k[1] .. " " .. k[2]] = (m.desc or m.rhs or (m.callback and "<callback>") or "")
  end
  local tabs = #vim.api.nvim_list_tabpages()
  vim.api.nvim_feedkeys(vim.keycode("<Space><Tab>"), "x", false)
  out.tabs_opened = #vim.api.nvim_list_tabpages() - tabs
  vim.cmd("tabclose")

  -- <Esc> also drops the multicursors (0.13's default <C-l> does; that key
  -- is window navigation here).
  local mc_ns = vim.api.nvim_create_namespace("nvim.multicursor")
  vim.api.nvim_feedkeys("Q", "x", false)
  out.cursors_before_esc = #vim.api.nvim_buf_get_extmarks(buf, mc_ns, 0, -1, {})
  vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "x", false)
  out.cursors_after_esc = #vim.api.nvim_buf_get_extmarks(buf, mc_ns, 0, -1, {})

  -- <Space>ud asks for both paths; cancelling either opens nothing.
  local opened = {}
  package.loaded["difftool"] = { open = function(l, r) opened[#opened + 1] = { l, r } end }
  local input, answers = vim.ui.input, {}
  vim.ui.input = function(_, on_confirm) on_confirm(table.remove(answers, 1)) end
  answers = { "dir one", "dir two" }
  vim.api.nvim_feedkeys(vim.keycode("<Space>ud"), "x", false)
  answers = { "dir one" }
  vim.api.nvim_feedkeys(vim.keycode("<Space>ud"), "x", false)
  vim.ui.input = input
  out.difftool_opened = opened

  -- <Space>li opens the LSP health report.
  vim.api.nvim_feedkeys(vim.keycode("<Space>li"), "x", false)
  vim.wait(10000, function() -- The report is filled in asynchronously.
    return vim.bo.filetype == "checkhealth"
  end, 50)
  out.li_filetype = vim.bo.filetype
  vim.cmd("bwipeout!")
end

-- With PROBE_RELOAD="text": another process replaces the file's content;
-- the buffer, in the background, must follow with no focus change or
-- :checktime.
local reload = os.getenv("PROBE_RELOAD")
if reload then
  vim.cmd("hide enew")
  vim.system({ "sh", "-c", 'printf "%s\\n" "$1" > "$2"', "sh", reload, vim.api.nvim_buf_get_name(buf) }):wait()
  vim.wait(5000, function()
    return vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == reload
  end, 50)
  out.reloaded = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == reload
end

-- Yanking (the highlight autocmd) uses nothing Neovim has deprecated.
local deprecated, deprecate = {}, vim.deprecate
vim.deprecate = function(name)
  deprecated[#deprecated + 1] = name
end
vim.cmd("silent normal! yy")
vim.deprecate = deprecate
out.yank_deprecated = deprecated

-- With PROBE_REFJUMP="line,col": put the cursor there, let snacks.words
-- highlight the LSP references to the symbol under it, then press ]u and [u
-- and record the line each one lands on.
local refjump = os.getenv("PROBE_REFJUMP")
if refjump then
  local line, col = refjump:match("^(%d+),(%d+)$")
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_cursor(win, { tonumber(line), tonumber(col) })
  local words = require("snacks.words")
  -- Headless, there is no main loop to fire CursorMoved, so ask directly,
  -- once: each call restarts the plugin's debounce timer, so calling it
  -- again while waiting would never let it finish.
  words.update()
  vim.wait(5000, function()
    return #words.get() > 1
  end, 100)
  out.ref_count = #words.get()
  vim.api.nvim_feedkeys(vim.keycode("]u"), "x", false)
  out.after_next = vim.api.nvim_win_get_cursor(win)[1]
  vim.api.nvim_feedkeys(vim.keycode("[u"), "x", false)
  out.after_prev = vim.api.nvim_win_get_cursor(win)[1]
end

-- rust-analyzer's settings as rustaceanvim started it (only in trusted
-- roots: lua/plugins/lang/rust.lua).
local function rust_settings()
  for _, c in ipairs(vim.lsp.get_clients({ bufnr = buf, name = "rust-analyzer" })) do
    local ra = (c.config.settings or {})["rust-analyzer"] or {}
    return {
      id = c.id,
      build_scripts = vim.tbl_get(ra, "cargo", "buildScripts", "enable") == nil and "default"
        or vim.tbl_get(ra, "cargo", "buildScripts", "enable"),
      proc_macro = vim.tbl_get(ra, "procMacro", "enable") == nil and "default" or ra.procMacro.enable,
      check_on_save = ra.checkOnSave == nil and "default" or ra.checkOnSave,
      check_command = vim.tbl_get(ra, "check", "command") or "default",
    }
  end
end
out.rust = rust_settings() or vim.NIL

-- With PROBE_RUST_TRUST="prefix": trust that prefix the way the notice
-- says (vim.g.rust_trusted_roots, then :RustAnalyzer start) and record the
-- client that starts.
local trust = os.getenv("PROBE_RUST_TRUST")
if trust then
  vim.g.rust_trusted_roots = { trust }
  vim.cmd("RustAnalyzer start")
  vim.wait(20000, function()
    return rust_settings() ~= nil
  end, 100)
  out.rust_after_trust = rust_settings() or vim.NIL
  vim.wait(500, function()
    return false
  end, 100)
end

-- DAP configurations rustaceanvim added for its debuggables ("Cargo: ..."),
-- and whether rust.lua hooks tools.on_initialized (the second autoload).
out.dap_rust = {}
if package.loaded["dap"] then
  for _, c in ipairs(require("dap").configurations.rust or {}) do
    out.dap_rust[#out.dap_rust + 1] = c.name
  end
end
if package.loaded["rustaceanvim.config.internal"] then
  out.rust_on_initialized = type(require("rustaceanvim.config.internal").tools.on_initialized) == "function"
end

-- Mason's registry list, once something loaded mason (lspconfig does).
out.mason_registries = package.loaded["mason"] and require("mason.settings").current.registries or vim.NIL
out.plantuml_jar = vim.g["plantuml_previewer#plantuml_jar_path"] or vim.NIL

out.loaded = {}
for name, plugin in pairs(require("lazy.core.config").plugins) do
  if plugin._.loaded then
    out.loaded[#out.loaded + 1] = name
  end
end
table.sort(out.loaded)

-- With PROBE_CURSOR_TO: leave the buffer with the cursor on that line, so
-- the ShaDa file written on exit remembers it as the buffer's '" mark.
local cursor_to = tonumber(os.getenv("PROBE_CURSOR_TO") or "")
if cursor_to then
  vim.api.nvim_win_set_cursor(0, { cursor_to, 0 })
  vim.cmd("silent! enew!")
end

local f = assert(io.open(os.getenv("PROBE_OUT"), "w"))
f:write(vim.json.encode(out))
f:close()
vim.cmd("qa!")
