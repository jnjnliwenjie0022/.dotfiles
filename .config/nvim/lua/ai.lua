-- ai.lua
-- rewrite:  選取程式碼 -> 輸入指令 -> 呼叫外部 AI CLI -> 用結果取代選取範圍
-- tutorial: (可先選取程式碼) -> 輸入主題 -> 呼叫外部 AI CLI -> 在分割視窗顯示 Markdown 教學
-- 需要 nvim >= 0.10 (vim.system)

local M = {}

M.config = {
    -- 所有快捷鍵, 設為 false 可停用
    keymaps = {
        rewrite = "<leader>av", -- V (整行選取): 改寫選取範圍
        tutorial = "<leader>at", -- normal mode / V: 產生教學, V 會附上選取內容
        close = "q", -- 教學視窗 normal mode: 關閉視窗
    },
    -- 要執行的指令。請依你使用的 CLI 調整
    -- 只開放讀取類工具, 也不載入 MCP, 所以 AI 能讀檔但不能改檔或執行指令
    cmd = { "claude", "-p", "--tools=Read,Grep,Glob", "--strict-mcp-config" },
    -- "stdin": prompt 從 stdin 傳入; "arg": prompt 附加成最後一個參數
    input = "stdin",
    timeout = 120000, -- ms
    tutorial_timeout = 300000, -- ms, 教學要讀較多檔案, 所以給較長的時間
    context_lines = 100, -- 附上選取範圍前後各幾行, 0 為不附
    status = "Implementing", -- 處理中顯示在選取範圍上下的文字, 設為 false 可關閉
}

local ns = vim.api.nvim_create_namespace("ai")
local jobs = {} -- 執行中的工作 (set), 每個為 { handle, cancelled, cleanup, on_cancel }

--#{{{ get path
local function get_path(buf)
    local name = vim.api.nvim_buf_get_name(buf)
    if name == "" or vim.bo[buf].buftype ~= "" then
        return nil
    end
    return vim.fs.normalize(vim.fn.fnamemodify(name, ":p"))
end
--#}}}
--#{{{ get selection
local function get_selection()
    local buf = vim.api.nvim_get_current_buf()
    -- 只支援 V (整行選取), 一律取整行, 不必處理欄位與多位元組字元
    -- '< 與 '> 是最近一次 visual 選取的起點與終點, 且 '< 一定在 '> 之前, 不必處理反向選取
    -- 注意: 這兩個標記在離開 visual mode 後才會更新, 所以要先離開 visual mode 再呼叫此函式
    local start_line, end_line = vim.fn.line("'<"), vim.fn.line("'>")
    local lines = vim.api.nvim_buf_get_lines(buf, start_line - 1, end_line, false)

    -- 提供給 nvim_buf_get_text / extmark 使用
    return {
        buf = buf,
        sr = start_line - 1,
        sc = 0,
        er = end_line - 1,
        ec = #lines[#lines], -- 最後一行的行尾
        text = table.concat(lines, "\n"),
    }
end
--#}}}
--#{{{ get before and after context
-- 選取範圍前後各 n 行, 取自 buffer, 所以包含還沒存檔的修改
--   只回傳選取範圍「以外」的上下文, 不包含選取範圍本身 (選取內容在 sel.text, 由 build_prompt 另外放進 <selection>)
--   before: 從前 n 行的開頭, 到選取範圍起點 (sr, sc) 為止
--   after:  從選取範圍終點 (er, ec) 開始, 到後 n 行的行尾為止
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
--#}}}
--#{{{ get target context and build prompt
local function build_prompt(sel, instruction, path)
    local ft = vim.bo[sel.buf].filetype
    local before, after = get_context(sel, M.config.context_lines)
    local out = {
        "You are a code editing assistant.",
        "Rewrite the code in <selection> according to <instruction>.",
        "Your reply replaces <selection> verbatim, so reply with ONLY the replacement code:",
        "no explanations, no markdown fences, and nothing from <before> or <after>.",
        "Indentation rule: use 4 spaces per indentation level, never tabs (unless the filetype requires tabs, e.g. Makefile).",
        "Apply this rule even if the selection or surrounding code uses a different indentation width.",
        "Keep the first line of the replacement at the same starting column as the first line of the selection.",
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
--#}}}
--#{{{ get cwd
-- 決定執行 CLI 時的工作目錄: 專案根目錄 -> nvim 的 cwd -> 檔案所在的目錄
local function get_cwd(path)
    local cwd = vim.fs.normalize(vim.fn.getcwd())

    -- 優先用含有 .git 的專案根目錄, 讓 AI 能讀到整個專案, 不受 nvim 在哪裡開啟影響
    local root = vim.fs.root(path or cwd, ".git")
    -- 排除 $HOME: 它是 dotfiles repo, 範圍太大且含有私人檔案
    if root and root ~= vim.fs.normalize("~") then
        return root
    end

    -- 補上結尾的 "/" 再比對, 避免 /foo/bar 誤判為包含 /foo/bar2/a.lua
    -- cwd 是根目錄 "/" 時已經有結尾的 "/", 不必再補
    local prefix = cwd == "/" and cwd or cwd .. "/"

    -- 沒有檔案, 或檔案在 nvim 的 cwd 底下: 用 cwd
    if not path or vim.startswith(path, prefix) then
        return cwd
    end

    -- 目錄可能還不存在 (例如新檔案還沒存檔), 這時退回 cwd, 避免 CLI 啟動失敗
    local dir = vim.fs.dirname(path)
    return vim.fn.isdirectory(dir) == 1 and dir or cwd
end
--#}}}
--#{{{ get prompt 
local function get_prompt(title)
    vim.cmd.redraw()

    -- 按 <Esc> 會得到空字串, 按 <C-c> 會拋出錯誤, 兩者都視為取消
    local ok, text = pcall(vim.fn.input, { prompt = title .. ": " })

    vim.cmd.redraw()

    if not ok or vim.trim(text) == "" then
        return nil
    end
    return text
end
--#}}}

local function clear_mark(buf, mark)
    if vim.api.nvim_buf_is_valid(buf) then
        vim.api.nvim_buf_del_extmark(buf, ns, mark)
    end
end

-- 取得 extmark 目前的範圍: 起始行, 起始欄, 結束行, 結束欄
-- buffer 或 extmark 已經不存在時回傳 nil
local function get_mark_range(buf, mark)
    if not vim.api.nvim_buf_is_valid(buf) then
        return nil
    end
    local m = vim.api.nvim_buf_get_extmark_by_id(buf, ns, mark, { details = true })
    if #m == 0 then
        return nil
    end
    return m[1], m[2], m[3].end_row, m[3].end_col
end

-- 從 extmark 重新取得選取範圍的位置與內容, 更新到 sel, 回傳是否成功
local function refresh_selection(sel, mark)
    local sr, sc, er, ec = get_mark_range(sel.buf, mark)
    if not sr then
        return false
    end
    sel.sr, sel.sc, sel.er, sel.ec = sr, sc, er, ec
    sel.text = table.concat(vim.api.nvim_buf_get_text(sel.buf, sr, sc, er, ec, {}), "\n")
    return true
end

-- 在選取範圍上下顯示動態標示 (參考 ThePrimeagen/99), 回傳停止函式
-- 使用 virtual text, 不會寫入檔案內容
local spinner = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local function start_status(buf, mark)
    if not M.config.status then
        return function() end
    end

    local timer = vim.uv.new_timer()
    local top, bottom -- 上下兩個標示的 extmark id
    local index = 0

    local function stop()
        if timer:is_closing() then
            return
        end
        timer:stop()
        timer:close()
        if top then
            clear_mark(buf, top)
        end
        if bottom then
            clear_mark(buf, bottom)
        end
    end

    local function draw()
        -- 停止後可能還有一次已排程的 draw, 直接忽略
        if timer:is_closing() then
            return
        end

        -- 每次都重新取得位置, 編輯其他行時標示會跟著移動
        local start_row, _, end_row = get_mark_range(buf, mark)
        if not start_row then
            return stop()
        end

        index = index % #spinner + 1
        local chunk = { { spinner[index] .. " " .. M.config.status, "Comment" } }

        local top_opts = { id = top }
        if start_row == 0 then
            -- 第一行上方的 virt_lines 不會顯示, 改放在行尾
            top_opts.virt_text = chunk
        else
            top_opts.virt_lines = { chunk }
            top_opts.virt_lines_above = true
        end
        top = vim.api.nvim_buf_set_extmark(buf, ns, start_row, 0, top_opts)
        bottom = vim.api.nvim_buf_set_extmark(buf, ns, end_row, 0, { id = bottom, virt_lines = { chunk } })
    end

    -- 立刻畫第一次, 之後每 250ms 更新
    timer:start(0, 250, vim.schedule_wrap(draw))
    return stop
end

-- 用 text 取代選取範圍
local function apply(sel, mark, text)
    -- 等待期間可能編輯過其他行, 所以先更新位置
    if not refresh_selection(sel, mark) then
        return
    end
    clear_mark(sel.buf, mark)
    local lines = vim.split(text, "\n", { plain = true })
    vim.api.nvim_buf_set_text(sel.buf, sel.sr, sel.sc, sel.er, sel.ec, lines)
end

-- 從 CLI 的執行結果取出 AI 的回覆, 回傳 text 或 nil, err
local function parse_result(res)
    local stdout, stderr = res.stdout or "", res.stderr or ""

    -- 被 signal 終止時 code 可能是 0, 所以 signal 也要檢查
    if res.code ~= 0 or res.signal ~= 0 then
        for _, output in ipairs({ stderr, stdout }) do
            if vim.trim(output) ~= "" then
                return nil, vim.trim(output)
            end
        end
        return nil, ("exit code %d, signal %d"):format(res.code, res.signal)
    end

    if vim.trim(stdout) == "" then
        return nil, "AI 回傳空白"
    end

    -- 只去掉結尾的一個換行, 避免取代後多出空行
    local text = stdout:gsub("\n$", "")
    return text
end

-- 在背景執行 AI CLI, 回傳是否成功啟動
-- 工作結束時會呼叫一次 on_finish(text, err):
--   成功: text 是 AI 的回覆
--   失敗: text 是 nil, err 是錯誤訊息
--   取消: 兩者都是 nil (由 M.cancel 呼叫)
local function run_cli(prompt, path, timeout, on_finish)
    local cmd = vim.deepcopy(M.config.cmd)
    local opts = { text = true, timeout = timeout, cwd = get_cwd(path) }
    if M.config.input == "arg" then
        table.insert(cmd, prompt)
    else
        opts.stdin = prompt
    end

    local job = { on_finish = on_finish }
    local ok, handle = pcall(vim.system, cmd, opts, function(res)
        vim.schedule(function()
            jobs[job] = nil
            if not job.cancelled then
                on_finish(parse_result(res))
            end
        end)
    end)
    if not ok then
        on_finish(nil, tostring(handle))
        return false
    end

    job.handle = handle
    jobs[job] = true
    return true
end

-- 把選取範圍和指令送給 AI, 完成後用結果取代選取範圍
local function rewrite_selection(sel, mark, instruction)
    local path = get_path(sel.buf)
    local prompt = build_prompt(sel, instruction, path)
    local stop_status = start_status(sel.buf, mark)

    local started = run_cli(prompt, path, M.config.timeout, function(text, err)
        stop_status()
        if text then
            apply(sel, mark, text)
            vim.notify("AI Rewrite: Done (u: recovery)")
            return
        end
        clear_mark(sel.buf, mark)
        if err then
            vim.notify("AI Rewrite: " .. err, vim.log.levels.ERROR)
        end
    end)
    if started then
        vim.notify("AI Rewrite: Run")
    end
end

function M.rewrite()
    local sel = get_selection()

    -- 用 extmark 追蹤範圍, 輸入指令或等待期間內容改變也不會錯位
    local mark = vim.api.nvim_buf_set_extmark(sel.buf, ns, sel.sr, sel.sc, {
        end_row = sel.er,
        end_col = sel.ec,
        hl_group = "DiffChange",
        strict = false,
    })

    local instruction = get_prompt("Prompt")
    if not instruction then
        clear_mark(sel.buf, mark)
        return
    end

    -- 輸入期間內容可能改變 (例如另一個工作剛完成), 送出前重新取得
    if refresh_selection(sel, mark) then
        rewrite_selection(sel, mark, instruction)
    end
end

--#{{{ tutorial
--   sel: 選取範圍, 沒有選取時為 nil
local function build_tutorial_prompt(topic, sel, path)
    local out = {
        "You are a patient, precise programming teacher.",
        "Write a tutorial about <topic>. Your reply is shown as-is in a Markdown buffer.",
        "Reply with ONLY the tutorial, in valid Markdown. The first line must be the title, as a '# ' heading.",
        "Write in the same language as <topic>.",
        "Explain the idea first, then show small concrete examples, then common pitfalls.",
        "If the topic concerns this project, read the relevant files with your tools and cite them as path:line.",
        "Do not guess: if you cannot open a link or verify something, say so in the tutorial.",
    }
    if path then
        vim.list_extend(out, { "", "Current file: " .. path })
    end
    if sel then
        local ft = vim.bo[sel.buf].filetype
        local before, after = get_context(sel, M.config.context_lines)
        vim.list_extend(out, {
            "The tutorial is about the code in <selection>; <before> and <after> are the surrounding code.",
            "The file on disk may be older than the code shown here; trust the code shown here.",
            ("Filetype: %s, selection: lines %d-%d"):format(ft ~= "" and ft or "unknown", sel.sr + 1, sel.er + 1),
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
        })
    end
    vim.list_extend(out, { "", "<topic>", topic, "</topic>" })
    return table.concat(out, "\n")
end

local function show_tutorial(text)
    local lines = vim.split(text, "\n", { plain = true })
    local buf = vim.api.nvim_create_buf(true, true)
    vim.bo[buf].bufhidden = "hide"
    local title = vim.trim((lines[1]:gsub("^#+", "")))
    vim.api.nvim_buf_set_name(buf, ("ai_tutorial://%d/%s"):format(buf, title))
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].filetype = "markdown"
    vim.bo[buf].modifiable = false

    -- win = -1: 以整個編輯器分割
    local win = vim.api.nvim_open_win(buf, false, { split = "right", win = -1 })
    vim.wo[win][0].wrap = true
    vim.wo[win][0].linebreak = true
end

--   with_selection: true 時附上最近一次的 visual 選取內容
function M.tutorial(with_selection)
    local topic = get_prompt("Tutorial")
    if not topic then
        return
    end

    -- 輸入完才取得選取內容, 確保送出的是最新的內容
    local sel = with_selection and get_selection() or nil
    local path = get_path(vim.api.nvim_get_current_buf())
    local prompt = build_tutorial_prompt(topic, sel, path)

    local started = run_cli(prompt, path, M.config.tutorial_timeout, function(text, err)
        if text then
            show_tutorial(text)
            vim.notify("AI Tutorial: Done")
        elseif err then
            vim.notify("AI Tutorial: " .. err, vim.log.levels.ERROR)
        end
    end)
    if started then
        vim.notify("AI Tutorial: Running")
    end
end
--#}}}

-- 取消所有執行中的工作
function M.cancel()
    if next(jobs) == nil then
        return
    end
    for job in pairs(jobs) do
        job.cancelled = true
        job.handle:kill(15)
        job.on_finish(nil, nil)
    end
    jobs = {}
    vim.notify("AI: Cancel")
end

vim.api.nvim_create_user_command("AICancel", M.cancel, {})

--#{{{ set visual keymap
local function set_visual_keymap(lhs, fn, desc)
    vim.keymap.set("x", lhs, function()
        if vim.fn.mode() ~= "V" then
            return
        end
        vim.cmd.normal({ "\27", bang = true }) -- 按 <Esc> 離開 visual mode, 讓 '< '> 標記生效
        fn()
    end, { desc = desc })
end
--#}}}

if M.config.keymaps.rewrite then
    set_visual_keymap(M.config.keymaps.rewrite, M.rewrite, "AI rewrite visual selection")
end

if M.config.keymaps.tutorial then
    vim.keymap.set("n", M.config.keymaps.tutorial, function() M.tutorial() end, { desc = "AI tutorial" })
    set_visual_keymap(M.config.keymaps.tutorial, function() M.tutorial(true) end, "AI tutorial about visual selection")
end

return M
