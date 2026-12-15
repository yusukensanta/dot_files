-- Installs lazy.nvim at the commit lazy-lock.json pins, before any plugin
-- code runs. lazy.nvim applies the lockfile to the other plugins itself,
-- but its own first clone happens here, so a moving branch (e.g. "stable")
-- would run whatever that branch points to at clone time.
local M = {}

M.repo = "https://github.com/folke/lazy.nvim.git"

---@param lockfile string path to lazy-lock.json
---@return string? commit, string? err
function M.locked_commit(lockfile)
  local fd = io.open(lockfile, "r")
  if not fd then
    return nil, "cannot read " .. lockfile
  end
  local text = fd:read("*a")
  fd:close()
  local ok, lock = pcall(vim.json.decode, text)
  if not ok or type(lock) ~= "table" then
    return nil, lockfile .. " is not valid JSON"
  end
  local commit = type(lock["lazy.nvim"]) == "table" and lock["lazy.nvim"].commit or nil
  -- A full hex SHA only: also keeps an option-like value away from git.
  if type(commit) ~= "string" or not commit:match("^%x+$") or #commit ~= 40 then
    return nil, lockfile .. " has no 40-hex commit for lazy.nvim"
  end
  return commit
end

---@param args string[]
---@return boolean ok, string output
local function git(args)
  local res = vim.system(vim.list_extend({ "git" }, args), { text = true }):wait()
  return res.code == 0, (res.stdout or "") .. (res.stderr or "")
end

--- Clones lazy.nvim at the locked commit into lazypath .. ".tmp", checks
--- the commit out and verifies it, and only then renames it to lazypath:
--- an interrupted or failed run never leaves a half-made clone at lazypath.
---@param lazypath string
---@param lockfile string
---@param repo? string defaults to M.repo
---@return boolean ok, string? err
function M.install(lazypath, lockfile, repo)
  local commit, err = M.locked_commit(lockfile)
  if not commit then
    return false, err
  end
  local tmp = lazypath .. ".tmp"
  vim.fn.delete(tmp, "rf") -- left over from an interrupted run
  local function fail(msg)
    vim.fn.delete(tmp, "rf")
    return false, msg
  end
  local ok, out = git({ "clone", "--filter=blob:none", "--no-checkout", repo or M.repo, tmp })
  if not ok then
    return fail("git clone failed: " .. out)
  end
  ok, out = git({ "-C", tmp, "checkout", "--quiet", "--detach", commit })
  if not ok then
    return fail("git checkout " .. commit .. " failed: " .. out)
  end
  local head
  ok, head = git({ "-C", tmp, "rev-parse", "HEAD" })
  if not ok or vim.trim(head) ~= commit then
    return fail("lazy.nvim HEAD is " .. vim.trim(head) .. ", expected " .. commit)
  end
  if not vim.uv.fs_stat(tmp .. "/lua/lazy/init.lua") then
    return fail("commit " .. commit .. " has no lua/lazy/init.lua")
  end
  local renamed, rerr = vim.uv.fs_rename(tmp, lazypath)
  if not renamed then
    return fail("cannot move " .. tmp .. " to " .. lazypath .. ": " .. tostring(rerr))
  end
  return true
end

--- lazypath ready to load: an existing install is kept as is (lazy.nvim's
--- restore pins it to the lockfile); one without lua/lazy/init.lua (e.g. a
--- clone interrupted by an older bootstrap) is removed and installed again.
---@param lazypath string
---@param lockfile string
---@param repo? string defaults to M.repo
---@return boolean ok, string? err
function M.ensure(lazypath, lockfile, repo)
  if vim.uv.fs_stat(lazypath .. "/lua/lazy/init.lua") then
    return true
  end
  if vim.uv.fs_stat(lazypath) then
    vim.fn.delete(lazypath, "rf")
    if vim.uv.fs_stat(lazypath) then
      return false, lazypath .. " is incomplete and could not be removed"
    end
  end
  return M.install(lazypath, lockfile, repo)
end

return M
