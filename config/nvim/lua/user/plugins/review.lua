-- Local checkout so changes to the plugin are picked up without reinstalling.
local path = vim.fn.expand("~/Developer/review.nvim")
if vim.uv.fs_stat(path) then vim.opt.runtimepath:append(path) end

local ok, review = pcall(require, "review")
if ok then
  review.setup({
    tour = {
      model = "anthropic/claude-opus-5-5",
      thinking = "low",
    },
  })
end
