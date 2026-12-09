-- Lazy startup entry point. This file only registers the `:Review` command
-- through setup(); it never creates UI, storage, processes, or network calls.

if vim.g.loaded_efiew_review then
  return
end
vim.g.loaded_efiew_review = 1

require("review").setup()
