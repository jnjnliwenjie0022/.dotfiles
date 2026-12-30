-- ref: https://www.youtube.com/watch?v=otRvw9neQkg&t=1111s
-- ref: https://www.youtube.com/watch?v=pyV3SEIWsKQ&t=113s
vim.cmd('source ' .. vim.fn.stdpath('config') .. '/lua/init.vim')
require('cursor')
require('osc52')
require('find')
require('grep')
require('harpoon')
local ok, ai = pcall(require, "ai_visual")
if ok then
  ai.setup({
    cmd = { "claude", "-p", "--tools=Read,Grep,Glob", "--strict-mcp-config" },  -- 依你的 CLI 調整
    keymap = "<leader>av",
  })
end
