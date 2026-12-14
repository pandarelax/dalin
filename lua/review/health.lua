-- `:checkhealth review` entry point.

local M = {}

local function store_root()
  local configured
  local ok, review = pcall(require, "review")
  if ok and review.is_configured and review.is_configured() then configured = review.config() end
  local root = configured and configured.storage and configured.storage.root
  if root then return root, "configured" end
  local result = vim.system({ "git", "rev-parse", "--git-common-dir" }, {
    cwd = vim.fn.getcwd(),
    text = true,
  }):wait()
  if result.code ~= 0 or not result.stdout or vim.trim(result.stdout) == "" then return nil end
  local common = vim.trim(result.stdout)
  if common:sub(1, 1) ~= "/" then common = vim.fn.fnamemodify(vim.fn.getcwd() .. "/" .. common, ":p") end
  return vim.fn.fnamemodify(common .. "/review", ":p"):gsub("/+$", ""), "repository"
end

function M.check()
  local h = vim.health
  h.start("efiew.nvim")
  if vim.fn.has("nvim-0.12") == 1 then
    h.ok("Neovim >= 0.12")
  else
    h.error("Neovim >= 0.12 is required", { "Upgrade Neovim" })
  end
  if vim.fn.executable("git") == 1 then
    h.ok("git is available")
  else
    h.error("git is not available", { "Install git" })
  end
  if vim.fn.executable("gh") == 1 then
    h.ok("gh is available (optional, for GitHub PR review)")
  else
    h.info("gh is not available (optional, only needed for PR review)")
  end
  if pcall(require, "snacks") then
    h.ok("snacks.nvim is available (optional picker)")
  else
    h.info("snacks.nvim is not installed (optional picker)")
  end
  local root, origin = store_root()
  if root then
    h.info(("store root [%s]: %s"):format(origin, root))
  else
    h.info("no active store root (not inside a git repository)")
  end
end

return M
