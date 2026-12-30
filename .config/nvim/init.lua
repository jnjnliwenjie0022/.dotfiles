-- ref: https://www.youtube.com/watch?v=otRvw9neQkg&t=1111s
-- ref: https://www.youtube.com/watch?v=pyV3SEIWsKQ&t=113s
vim.cmd('source ' .. vim.fn.stdpath('config') .. '/lua/init.vim')
require('cursor')
require('osc52')
require('find')
require('grep')
require('harpoon')
require('ai_visual')
