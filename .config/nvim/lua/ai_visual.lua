-- ai_visual.lua
-- 選取程式碼 -> 輸入指令 -> 呼叫外部 AI CLI -> 用結果取代選取範圍
-- 需要 nvim >= 0.10 (vim.system)

local M = {}

M.config = {
  -- 所有快捷鍵, 設為 false 可停用
  keymaps = {
    run = "<leader>av", -- visual mode: 改寫選取範圍
    submit = "<CR>", -- 輸入視窗 normal mode: 送出 (:w 也可以)
    close = "q", -- 輸入視窗 normal mode: 取消輸入
  },
  -- 要執行的指令。請依你使用的 CLI 調整
  -- 只開放讀取類工具, 也不載入 MCP, 所以 AI 能讀檔但不能改檔或執行指令
  cmd = { "claude", "-p", "--tools=Read,Grep,Glob", "--strict-mcp-config" },
  -- "stdin": prompt 從 stdin 傳入; "arg": prompt 附加成最後一個參數
  input = "stdin",
  timeout = 120000, -- ms
  context_lines = 100, -- 附上選取範圍前後各幾行, 0 為不附
  status = "Implementing", -- 處理中顯示在選取範圍上下的文字, 設為 false 可關閉
}

local ns = vim.api.nvim_create_namespace("ai_visual")
local jobs = {} -- 執行中的工作 (set), 每個為 { handle, buf, mark, cancelled }

local function get_selection()
  local buf = vim.api.nvim_get_current_buf()
  local s = vim.fn.getpos("'<")
  local e = vim.fn.getpos("'>")
  local vmode = vim.fn.visualmode()
  local sr, er = s[2] - 1, e[2] - 1
  local sc, ec

  if vmode == "v" then
    sc = s[3] - 1
    local line = vim.api.nvim_buf_get_lines(buf, er, er + 1, false)[1] or ""
    local last = math.min(e[3], #line)
    if last > 0 then
      last = last + vim.str_utf_end(line, last) -- 補足多位元組字元
    end
    ec = last
  else
    -- V / <C-v> 一律當成整行處理
    sc = 0
    local line = vim.api.nvim_buf_get_lines(buf, er, er + 1, false)[1] or ""
    ec = #line
  end

  local lines = vim.api.nvim_buf_get_text(buf, sr, sc, er, ec, {})
  return { buf = buf, sr = sr, sc = sc, er = er, ec = ec, text = table.concat(lines, "\n") }
end

local function strip_fences(s)
  s = s:gsub("^%s*```[^\n]*\n", "")
  s = s:gsub("\n```%s*$", "")
  s = s:gsub("%s+$", "")
  return s
end

-- 選取範圍前後各 n 行, 取自 buffer, 所以包含還沒存檔的修改
local function get_context(sel, n)
  if n <= 0 then
    return "", ""
  end
  local first = math.max(sel.sr - n, 0)
  local last = math.min(sel.er + n, vim.api.nvim_buf_line_count(sel.buf) - 1)
  local last_line = vim.api.nvim_buf_get_lines(sel.buf, last, last + 1, false)[1] or ""
  local before = vim.api.nvim_buf_get_text(sel.buf, first, 0, sel.sr, sel.sc, {})
  local after = vim.api.nvim_buf_get_text(sel.buf, sel.er, sel.ec, last, #last_line, {})
  return table.concat(before, "\n"), table.concat(after, "\n")
end

-- 一般檔案才有路徑, 未命名或特殊 buffer 回傳 nil
local function get_path(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" or vim.bo[buf].buftype ~= "" then
    return nil
  end
  return vim.fs.normalize(vim.fn.fnamemodify(name, ":p"))
end

-- CLI 只能讀工作目錄內的檔案: 檔案在 nvim 的 cwd 內就用 cwd, 否則用該檔案的專案根目錄
local function get_cwd(path)
  local cwd = vim.fs.normalize(vim.fn.getcwd())
  if not path or vim.startswith(path, cwd == "/" and cwd or cwd .. "/") then
    return cwd
  end
  local dir = vim.fs.root(path, ".git") or vim.fs.dirname(path)
  return vim.fn.isdirectory(dir) == 1 and dir or cwd
end

local function build_prompt(sel, instruction, path)
  local ft = vim.bo[sel.buf].filetype
  local before, after = get_context(sel, M.config.context_lines)
  local out = {
    "You are a code editing assistant.",
    "Rewrite the code in <selection> according to <instruction>.",
    "Your reply replaces <selection> verbatim, so reply with ONLY the replacement code:",
    "no explanations, no markdown fences, and nothing from <before> or <after>.",
    "Preserve the indentation of the selection.",
    "<before> and <after> are the surrounding code, for reference only.",
    "If you need more context, read the file or other project files with your tools.",
    "The file on disk may be older than the code shown here; trust the code shown here.",
    "",
    "Filetype: " .. (ft ~= "" and ft or "unknown"),
  }
  if path then
    table.insert(out, ("File: %s (selection: lines %d-%d)"):format(path, sel.sr + 1, sel.er + 1))
  end
  vim.list_extend(out, {
    "",
    "<before>",
    before,
    "</before>",
    "<selection>",
    sel.text,
    "</selection>",
    "<after>",
    after,
    "</after>",
    "",
    "<instruction>",
    instruction,
    "</instruction>",
  })
  return table.concat(out, "\n")
end

-- 多行輸入視窗: :w 或 keymaps.submit 送出, keymaps.close 取消
-- cb 只會呼叫一次, 取消時傳入 nil
local function open_input(cb)
  local keys = M.config.keymaps
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "acwrite" -- 讓 :w 觸發 BufWriteCmd
  vim.bo[buf].bufhidden = "wipe"
  vim.api.nvim_buf_set_name(buf, "ai_visual://prompt/" .. buf)

  -- 佔滿整個編輯器, 扣掉邊框 (上下左右各 1) 與命令列
  local function full_size()
    return {
      relative = "editor",
      width = math.max(vim.o.columns - 2, 1),
      height = math.max(vim.o.lines - vim.o.cmdheight - 2, 1),
      row = 0,
      col = 0,
    }
  end
  local win = vim.api.nvim_open_win(buf, true, vim.tbl_extend("force", full_size(), {
    style = "minimal",
    border = "rounded",
    title = " Prompt",
    footer = (" :w%s 送出, %s 取消 "):format(keys.submit and " / " .. keys.submit or "", keys.close or ":q!"),
  }))
  vim.wo[win].wrap = true

  -- 終端機大小改變時跟著調整, 視窗關閉後自動移除
  vim.api.nvim_create_autocmd("VimResized", {
    callback = function()
      if not vim.api.nvim_win_is_valid(win) then
        return true
      end
      vim.api.nvim_win_set_config(win, full_size())
    end,
  })

  local finished = false
  local function finish(text)
    if finished then
      return
    end
    finished = true
    vim.bo[buf].modified = false
    -- 延後關閉, 這樣 :wq 的 q 關掉的是輸入視窗, 不是原本的視窗
    vim.schedule(function()
      if vim.api.nvim_win_is_valid(win) then
        vim.api.nvim_win_close(win, true)
      end
      cb(text)
    end)
  end
  local function submit()
    finish(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
  end

  vim.api.nvim_create_autocmd("BufWriteCmd", { buffer = buf, callback = submit })
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    callback = function()
      if not finished then
        finished = true
        vim.schedule(cb)
      end
    end,
  })
  if keys.submit then
    vim.keymap.set("n", keys.submit, submit, { buffer = buf })
  end
  if keys.close then
    vim.keymap.set("n", keys.close, function() finish(nil) end, { buffer = buf, nowait = true })
  end
  vim.cmd.startinsert()
end

local function clear_mark(buf, mark)
  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_del_extmark(buf, ns, mark)
  end
end

-- 在選取範圍上下顯示動態標示 (參考 ThePrimeagen/99), 回傳停止函式
-- 使用 virtual text, 不會寫入檔案內容
local spinner = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local function start_status(buf, mark)
  if not M.config.status then
    return function() end
  end

  local top, bottom, timer
  local index = 0
  local stopped = false

  local function stop()
    if stopped then
      return
    end
    stopped = true
    if timer then
      timer:stop()
      timer:close()
    end
    for _, id in pairs({ top = top, bottom = bottom }) do
      clear_mark(buf, id)
    end
  end

  local function draw()
    if stopped then
      return
    end
    if not vim.api.nvim_buf_is_valid(buf) then
      return stop()
    end
    -- 每次都從選取範圍的 mark 重新取得位置, 編輯其他行時標示會跟著移動
    local m = vim.api.nvim_buf_get_extmark_by_id(buf, ns, mark, { details = true })
    if #m == 0 then
      return stop()
    end
    index = index % #spinner + 1
    local chunk = { { spinner[index] .. " " .. M.config.status, "Comment" } }
    local top_opts = { id = top }
    if m[1] == 0 then
      -- 第一行上方的 virt_lines 不會顯示, 改放在行尾
      top_opts.virt_text = chunk
    else
      top_opts.virt_lines = { chunk }
      top_opts.virt_lines_above = true
    end
    top = vim.api.nvim_buf_set_extmark(buf, ns, m[1], 0, top_opts)
    bottom = vim.api.nvim_buf_set_extmark(buf, ns, m[3].end_row, 0, {
      id = bottom,
      virt_lines = { chunk },
    })
  end

  draw()
  timer = vim.uv.new_timer()
  timer:start(250, 250, vim.schedule_wrap(draw))
  return stop
end

local function apply(sel, mark, text)
  if not vim.api.nvim_buf_is_valid(sel.buf) then
    return
  end
  local m = vim.api.nvim_buf_get_extmark_by_id(sel.buf, ns, mark, { details = true })
  vim.api.nvim_buf_del_extmark(sel.buf, ns, mark)
  if not m or #m == 0 then
    return
  end
  local sr, sc, d = m[1], m[2], m[3]
  local lines = vim.split(text, "\n", { plain = true })
  vim.api.nvim_buf_set_text(sel.buf, sr, sc, d.end_row, d.end_col, lines)
end

function M.run()
  local sel = get_selection()
  if sel.text == "" then
    vim.notify("ai_visual: 沒有選取內容", vim.log.levels.WARN)
    return
  end

  -- 用 extmark 追蹤範圍, 輸入指令或等待期間編輯也不會錯位
  local mark = vim.api.nvim_buf_set_extmark(sel.buf, ns, sel.sr, sel.sc, {
    end_row = sel.er,
    end_col = sel.ec,
    hl_group = "DiffChange",
    strict = false,
  })

  open_input(function(instruction)
    if not instruction or vim.trim(instruction) == "" then
      return clear_mark(sel.buf, mark)
    end
    if not vim.api.nvim_buf_is_valid(sel.buf) then
      return
    end

    -- 輸入期間內容可能改變, 送出前重新取得
    local m = vim.api.nvim_buf_get_extmark_by_id(sel.buf, ns, mark, { details = true })
    if #m == 0 then
      return
    end
    sel.sr, sel.sc, sel.er, sel.ec = m[1], m[2], m[3].end_row, m[3].end_col
    sel.text = table.concat(vim.api.nvim_buf_get_text(sel.buf, sel.sr, sel.sc, sel.er, sel.ec, {}), "\n")

    local path = get_path(sel.buf)
    local prompt = build_prompt(sel, instruction, path)
    local cmd = vim.deepcopy(M.config.cmd)
    local opts = { text = true, timeout = M.config.timeout, cwd = get_cwd(path) }
    if M.config.input == "arg" then
      table.insert(cmd, prompt)
    else
      opts.stdin = prompt
    end

    local job = { buf = sel.buf, mark = mark }
    local function fail(err)
      if job.stop_status then
        job.stop_status()
      end
      clear_mark(sel.buf, mark)
      vim.notify("ai_visual 失敗: " .. err, vim.log.levels.ERROR)
    end

    local ok, handle = pcall(vim.system, cmd, opts, function(res)
      vim.schedule(function()
        jobs[job] = nil
        if job.cancelled then
          return
        end
        -- 被 signal 終止時 code 可能是 0, 所以 signal 也要檢查
        if res.code ~= 0 or res.signal ~= 0 then
          local err = vim.trim(res.stderr or "")
          if err == "" then
            err = vim.trim(res.stdout or "")
          end
          if err == "" then
            err = ("exit code %d, signal %d"):format(res.code, res.signal)
          end
          return fail(err)
        end
        local text = strip_fences(res.stdout or "")
        if text == "" then
          return fail("AI 回傳空白, 保留原內容")
        end
        job.stop_status()
        apply(sel, mark, text)
        vim.notify("ai_visual: 完成 (u 可復原)")
      end)
    end)
    if not ok then
      return fail(tostring(handle))
    end
    job.handle = handle
    jobs[job] = true
    job.stop_status = start_status(sel.buf, mark)
    vim.notify("ai_visual: 處理中...")
  end)
end

-- 取消所有執行中的工作
function M.cancel()
  if next(jobs) == nil then
    return
  end
  for job in pairs(jobs) do
    job.cancelled = true
    job.handle:kill(15)
    job.stop_status()
    clear_mark(job.buf, job.mark)
  end
  jobs = {}
  vim.notify("ai_visual: 已取消")
end

vim.api.nvim_create_user_command("AIVisualCancel", M.cancel, {})
if M.config.keymaps.run then
  -- ":<C-u>" 會先離開 visual mode, 讓 '< '> 標記生效
  vim.keymap.set("x", M.config.keymaps.run, ":<C-u>lua require('ai_visual').run()<CR>", {
    silent = true,
    desc = "AI rewrite visual selection",
  })
end

return M
