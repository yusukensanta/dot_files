-- Rust: rustaceanvim (rust-analyzer with clippy on save, trusted roots only), rustfmt, codelldb,
-- cargo test via neotest. Buffer options: after/ftplugin/rust.lua.
--
-- rust-analyzer comes from the project's own toolchain (rustup component),
-- never from Mason: the server then always matches the compiler, std
-- sources (rust-src) and proc-macro ABI the project pins in
-- rust-toolchain.toml. mise must read that file for this to hold — see the
-- `idiomatic_version_file_enable_tools` setting in scripts/install_libraries.sh.
-- It is not in lsp.lua's server list either, so only rustaceanvim starts it.
--
-- Trusted roots: rust-analyzer runs project code (cargo metadata with the
-- project's .cargo/config.toml and rust-toolchain.toml, build scripts,
-- proc macros, clippy on save, and the project's rust-analyzer.toml can
-- override most of that), and rustaceanvim's DAP autoload runs
-- `cargo build`. So rust-analyzer starts on its own only for a project under
-- one of the path prefixes in vim.g.rust_trusted_roots (default: none), set
-- per machine in the untracked lua/local/init.lua, e.g.
--   vim.g.rust_trusted_roots = { "~/work", "~/src/github.com/me" }
-- The project is judged by the topmost directory above the file that has a
-- Cargo.toml (cargo looks upward for a workspace, so this covers any root it
-- could pick), or the file's own directory when there is none. Elsewhere
-- there is no rust-analyzer (rustfmt, treesitter still work) and one notice
-- per project says how to trust it; after trusting, reopen the file or run
-- :RustAnalyzer start. A manual :RustAnalyzer start in an untrusted project
-- starts it fully: that is an explicit choice.
-- DAP autoload is off globally and run from on_attach and
-- tools.on_initialized for trusted roots only, so a manually started
-- client in an untrusted project builds nothing. rustfmt in an untrusted
-- project runs with the user's default toolchain, not the project's
-- rust-toolchain.toml.
--
-- Debugging: rustaceanvim finds Mason's codelldb on its own, so no adapter
-- is configured here.
local warned_missing_ra = false

-- Projects already told they are untrusted: the notice shows once each.
local untrusted_notified = {}

--- An absolute path, ~ expanded, symlinks resolved, without a trailing
--- slash ("/" becomes ""); nil for anything else (an empty or relative
--- entry must not turn into a prefix of every path).
---@param path any
---@return string?
local function real(path)
  if type(path) ~= "string" then
    return nil
  end
  path = vim.fs.normalize(vim.fn.expand(path))
  if path:sub(1, 1) ~= "/" then
    return nil
  end
  local resolved = (vim.uv.fs_realpath(path) or path):gsub("/+$", "")
  return resolved
end

---@param root string|nil
---@return boolean
local function is_trusted(root)
  root = real(root)
  if not root then
    return false
  end
  for _, prefix in ipairs(vim.g.rust_trusted_roots or {}) do
    local p = real(prefix)
    -- p == "" only for a literal "/": everything is under it.
    if p and (root == p or root:sub(1, #p + 1) == p .. "/") then
      return true
    end
  end
  return false
end

--- The project a file belongs to, found without running anything: the
--- topmost ancestor directory with a Cargo.toml, else the file's directory.
---@param path string
---@return string
local function project_of(path)
  local dir = vim.fs.dirname(path)
  local found = vim.fs.find("Cargo.toml", { path = dir, upward = true, limit = math.huge })
  return #found > 0 and vim.fs.dirname(found[#found]) or dir
end

--- What rustaceanvim's dap.autoload_configurations does (build every
--- debuggable, build.rs included), for a buffer in a trusted project only.
---@param bufnr integer?
local function load_dap_configs(bufnr)
  if bufnr and is_trusted(project_of(vim.api.nvim_buf_get_name(bufnr))) then
    pcall(require("rustaceanvim.commands.debuggables").add_dap_debuggables)
  end
end

-- rustfmt in an untrusted project: the rustup proxy would pick the
-- toolchain from the project's rust-toolchain.toml, which may name a
-- `path` toolchain (any binary). RUSTUP_TOOLCHAIN set to the user's
-- default toolchain wins over that file. Resolved once; false when rustup
-- has none, and rustfmt is then skipped there.
local default_toolchain_cache
local function default_toolchain()
  if default_toolchain_cache == nil then
    default_toolchain_cache = false
    if vim.fn.executable("rustup") == 1 then
      local ok, res = pcall(function()
        return vim.system({ "rustup", "default" }, { text = true, cwd = "/" }):wait()
      end)
      local name = ok and res.code == 0 and res.stdout:match("^(%S+)") or nil
      if name and not name:find("/", 1, true) then
        default_toolchain_cache = name
      end
    end
  end
  return default_toolchain_cache or nil
end

local rustfmt_skip_notified = false

--- rustaceanvim's server.auto_attach: start rust-analyzer only for a real
--- file in a trusted project.
---@param bufnr integer
---@return boolean
local function auto_attach(bufnr)
  local path = vim.api.nvim_buf_get_name(bufnr)
  if vim.bo[bufnr].buftype ~= "" or path == "" or path:match("^%a[%w+.-]*://") then
    return false
  end
  local project = project_of(path)
  if is_trusted(project) then
    return true
  end
  if not untrusted_notified[project] then
    untrusted_notified[project] = true
    local msg = table.concat({
      "rust-analyzer not started: " .. project .. " is not a trusted Rust project.",
      "To trust it, add it (or a parent) to vim.g.rust_trusted_roots in "
        .. vim.fn.stdpath("config")
        .. "/lua/local/init.lua, then reopen the file or run :RustAnalyzer start",
    }, "\n")
    vim.schedule(function()
      vim.notify(msg, vim.log.levels.WARN)
    end)
  end
  return false
end

return {
  {
    "mrcjkb/rustaceanvim",
    version = "^9", -- v9 requires Neovim 0.12+
    -- vim.g.rustaceanvim must exist before rustaceanvim's ftplugin runs;
    -- lazy.nvim runs config() first, then re-fires FileType for the plugin.
    ft = "rust",
    config = function()
      vim.g.rustaceanvim = {
        tools = {
          -- Inlay hints are configured via rust-analyzer settings below

          -- Once rust-analyzer has loaded the project, the debuggables are
          -- complete: rustaceanvim's autoload runs a second time here, so
          -- this does too (on_attach alone retries only once, after 2 s).
          on_initialized = function(_, client_id)
            local client = vim.lsp.get_client_by_id(client_id)
            load_dap_configs(client and next(client.attached_buffers) or nil)
          end,
        },

        -- Builds every debuggable on attach and on initialized; on_attach
        -- and tools.on_initialized do that for trusted roots only (see
        -- "Trusted roots" at the top).
        dap = { autoload_configurations = false },

        server = {
          -- Same command rustaceanvim would run, plus an actionable message
          -- when the active toolchain has no rust-analyzer: rustup's proxy
          -- otherwise fails with a bare "unavailable for the active
          -- toolchain" that only shows up in the LSP log. rustaceanvim may
          -- call this more than once per start, hence the once-only flag.
          cmd = function()
            if not warned_missing_ra and vim.fn.executable("rustup") == 1 then
              local res = vim.system({ "rustup", "which", "rust-analyzer" }, { text = true }):wait()
              if res.code ~= 0 then
                warned_missing_ra = true
                vim.notify(
                  "rust-analyzer is not installed for this toolchain. Run:\n"
                    .. "  rustup component add rust-analyzer rust-src",
                  vim.log.levels.ERROR
                )
              end
            end
            return { "rust-analyzer" }
          end,

          on_attach = function(client, bufnr)
            -- DAP autoload, trusted projects only (see load_dap_configs).
            load_dap_configs(bufnr)

            -- Common LSP keymaps come from the shared LspAttach handler
            -- (helpers/lsp.lua); code actions stay on its <leader>ca / gra.
            local map = require("helpers.keys").buffer_map

            map("n", "K", function()
              vim.cmd.RustLsp({ "hover", "actions" })
            end, "Rust hover actions", bufnr)

            map("n", "<leader>rr", function()
              vim.cmd.RustLsp("runnables")
            end, "Rust runnables", bufnr)

            map("n", "<leader>rd", function()
              vim.cmd.RustLsp("debuggables")
            end, "Rust debuggables", bufnr)

            map("n", "<leader>re", function()
              vim.cmd.RustLsp("expandMacro")
            end, "Rust expand macro", bufnr)

            map("n", "<leader>rc", function()
              vim.cmd.RustLsp("openCargo")
            end, "Open Cargo.toml", bufnr)

            map("n", "<leader>rp", function()
              vim.cmd.RustLsp("parentModule")
            end, "Go to parent module", bufnr)

            map("n", "J", function()
              vim.cmd.RustLsp("joinLines")
            end, "Join lines", bufnr)
          end,

          -- Only in trusted projects; see "Trusted roots" at the top.
          auto_attach = auto_attach,

          default_settings = {
            ["rust-analyzer"] = {
              cargo = {
                features = "all",
                -- Build into target/rust-analyzer instead of target/, so the
                -- check on save never waits on (or invalidates the cache of)
                -- a `cargo build`/`cargo test` running in a terminal.
                targetDir = true,
              },

              -- The check on save runs what CI runs:
              -- `cargo clippy --workspace --all-targets --all-features`
              -- (features come from cargo.features above). Lint levels come
              -- from the project's [lints] tables only, so the editor and CI
              -- agree on what is a warning.
              check = {
                command = "clippy",
                allTargets = true,
              },

              inlayHints = {
                bindingModeHints = {
                  enable = true,
                },
                chainingHints = {
                  enable = true,
                },
                closingBraceHints = {
                  enable = true,
                  minLines = 25,
                },
                closureReturnTypeHints = {
                  enable = "always",
                },
                lifetimeElisionHints = {
                  enable = "always",
                  useParameterNames = true,
                },
                parameterHints = {
                  enable = true,
                },
                typeHints = {
                  enable = true,
                },
              },

              diagnostics = {
                enable = true,
                experimental = {
                  enable = true,
                },
              },

              -- No rustfmt.rangeFormatting: it needs a nightly rustfmt, and
              -- the toolchains here are stable.

              lens = {
                enable = true,
                references = {
                  adt = { enable = true },
                  enumVariant = { enable = true },
                  method = { enable = true },
                  trait = { enable = true },
                },
                implementations = {
                  enable = true,
                },
              },
            },
          },
        },
      }
    end,
  },
  {
    "WhoIsSethDaniel/mason-tool-installer.nvim",
    opts = { ensure_installed = { "codelldb" } },
  },
  {
    "stevearc/conform.nvim",
    -- The toolchain's rustfmt (rustup proxy), with the edition read from
    -- Cargo.toml (workspace-inherited editions included) — the same
    -- result as `cargo fmt`. In an untrusted project, the user's default
    -- toolchain instead of the project's (see default_toolchain).
    opts = {
      formatters_by_ft = { rust = { "rustfmt" } },
      formatters = {
        rustfmt = {
          condition = function(_, ctx)
            if is_trusted(project_of(ctx.filename)) or default_toolchain() then
              return true
            end
            if not rustfmt_skip_notified then
              rustfmt_skip_notified = true
              vim.notify(
                "rustfmt skipped: untrusted Rust project and no rustup default toolchain to run it with",
                vim.log.levels.WARN
              )
            end
            return false
          end,
          env = function(_, ctx)
            if is_trusted(project_of(ctx.filename)) then
              return {}
            end
            return { RUSTUP_TOOLCHAIN = default_toolchain() }
          end,
        },
      },
    },
  },
  {
    "nvim-treesitter/nvim-treesitter",
    opts = { ensure_installed = { "rust" } },
  },
  {
    "nvim-neotest/neotest",
    optional = true,
    dependencies = { "mrcjkb/rustaceanvim" },
    -- rustaceanvim's adapter runs tests the way rust-analyzer's runnables
    -- do (cargo test, or cargo-nextest when installed).
    opts = { adapters = { ["rustaceanvim.neotest"] = {} } },
  },
}
