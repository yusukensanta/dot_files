-- Folding with Neovim's own pieces: config/options.lua sets the options
-- (treesitter folds by default); this file switches a buffer to its language
-- server's fold ranges and draws the closed fold.
local M = {}

local LSP_EXPR = "v:lua.vim.lsp.foldexpr()"

-- Fold the buffer, in every window showing it, with its language server where
-- one has fold ranges, else as options.lua says. leaving: the id of a client
-- that is detaching (still listed during LspDetach).
local function choose_source(buf, leaving)
  local has_lsp = vim.iter(vim.lsp.get_clients({ bufnr = buf, method = "textDocument/foldingRange" })):any(function(c)
    return c.id ~= leaving
  end)
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    -- [win][0]: for this buffer only, not for what the window shows next.
    local wo = vim.wo[win][0]
    if has_lsp then
      wo.foldexpr = LSP_EXPR
    elseif wo.foldexpr == LSP_EXPR then
      wo.foldexpr = vim.go.foldexpr
    end
  end
end

--- Registers the autocmds. Called once by the LSP core spec.
function M.setup()
  local group = vim.api.nvim_create_augroup("LspFolds", { clear = true })
  -- BufWinEnter: the server may attach while no window shows the buffer.
  vim.api.nvim_create_autocmd({ "LspAttach", "BufWinEnter" }, {
    group = group,
    callback = function(args)
      choose_source(args.buf)
    end,
  })
  vim.api.nvim_create_autocmd("LspDetach", {
    group = group,
    callback = function(args)
      choose_source(args.buf, args.data.client_id)
    end,
  })
end

-- Colouring takes time quadratic in the line's length, on every redraw.
local MAX_COLOURED = 1000

-- The line as { text, highlight groups } chunks, coloured as in the open
-- buffer where treesitter highlights it.
local function line_chunks(buf, row)
  local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
  local tab = (" "):rep(vim.bo[buf].tabstop) -- A tab would show as ^I in fold text.
  if #line > MAX_COLOURED then
    return { { (line:gsub("\t", tab)) } }
  end
  local spans, edges = {}, { [0] = true, [#line] = true }
  for _, c in ipairs(vim.treesitter.get_captures(buf, row)) do
    -- Names starting with "_" are internal to the query; spell is no colour.
    if not c.capture:match("^_") and not c.capture:match("spell$") then
      local from = c.row < row and 0 or c.col
      local to = c.end_row > row and #line or math.min(c.end_col, #line)
      if from < to then
        spans[#spans + 1] = { from = from, to = to, hl = ("@%s.%s"):format(c.capture, c.lang) }
        edges[from], edges[to] = true, true
      end
    end
  end
  local cols = vim.tbl_keys(edges)
  table.sort(cols)

  local chunks = {}
  for i = 1, #cols - 1 do
    local from, to, hls = cols[i], cols[i + 1], {}
    for _, s in ipairs(spans) do
      if s.from <= from and to <= s.to then
        hls[#hls + 1] = s.hl
      end
    end
    chunks[#chunks + 1] = { (line:sub(from + 1, to):gsub("\t", tab)), hls }
  end
  return chunks
end

--- 'foldtext': the fold's first line, then how many lines it hides.
function M.text()
  local chunks = line_chunks(vim.api.nvim_get_current_buf(), vim.v.foldstart - 1)
  local hidden = vim.v.foldend - vim.v.foldstart
  chunks[#chunks + 1] = { (" 󰁂 %d line%s"):format(hidden, hidden == 1 and "" or "s"), "MoreMsg" }
  return chunks
end

return M
