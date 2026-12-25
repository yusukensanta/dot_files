-- Folding with Neovim's own pieces: config/options.lua sets the options
-- (treesitter folds by default), helpers/lsp.lua switches a buffer to its
-- language server's fold ranges, and this file draws the closed fold.
local M = {}

-- The line as { text, highlight groups } chunks, coloured as in the open
-- buffer where treesitter highlights it.
local function line_chunks(buf, row)
  local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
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

  local tab = (" "):rep(vim.bo[buf].tabstop)
  local chunks = {}
  for i = 1, #cols - 1 do
    local from, to, hls = cols[i], cols[i + 1], {}
    for _, s in ipairs(spans) do
      if s.from <= from and to <= s.to then
        hls[#hls + 1] = s.hl
      end
    end
    -- A tab would show as ^I in fold text.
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
