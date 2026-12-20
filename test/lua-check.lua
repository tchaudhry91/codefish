-- Headless checks for the pure Lua side of codefish.
local c = require('codefish')

local function assert_eq(a, b, msg)
  if a ~= b then
    error((msg or 'assert_eq') .. ': expected ' .. vim.inspect(b) .. ', got ' .. vim.inspect(a))
  end
end

c.setup({ keys = false, width = 45 })

-- 1. panel buffer exists, is a nofile buffer named codefish://pair
local buf = c._test.ensure_buf()
assert_eq(vim.api.nvim_buf_is_valid(buf), true, 'panel buf valid')
assert_eq(vim.bo[buf].buftype, 'nofile', 'buftype')
assert_eq(vim.api.nvim_buf_get_name(buf), 'codefish://pair', 'buf name')
assert_eq(vim.bo[buf].modifiable, false, 'panel buffer is read-only from the start')

-- 2. append writes lines and leaves the buffer read-only
c._test.append('hello')
c._test.append('world\nsecond line')
local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
assert_eq(lines[1], 'hello', 'append line 1')
assert_eq(lines[2], 'world', 'append line 2')
assert_eq(lines[3], 'second line', 'append line 3')
assert_eq(vim.bo[buf].modifiable, false, 'buffer is read-only after append')

-- 2b. a direct write to the read-only buffer fails, as in the editor
local ok = pcall(vim.api.nvim_buf_set_lines, buf, 0, 1, false, { 'x' })
assert_eq(ok, false, 'direct edits to the panel buffer are rejected')

-- 2c. tool calls leave the conversation untouched; they only move a transient
-- 'working' status line, which clears when the agent settles
local before = vim.api.nvim_buf_line_count(buf)
c._test.on_event({ type = 'tool_execution_start', toolName = 'bash', args = { command = 'ls' } })
local busy_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
assert_eq(busy_lines[#busy_lines], '⋯ working', 'tool execution shows a working line')
assert_eq(#busy_lines, before + 1, 'tool execution adds only the working line')
c._test.on_event({ type = 'agent_settled' })
local settled = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
assert_eq(#settled, before, 'settling removes the working line')
c._test.on_event({ type = 'tool_execution_end', toolName = 'bash', isError = false })

-- 2d. streamed assistant text lands at the tail and is replaced, not appended, per delta
c._test.on_event({ type = 'message_update', assistantMessageEvent = { type = 'text_delta', delta = 'hello' } })
c._test.on_event({ type = 'message_update', assistantMessageEvent = { type = 'text_delta', delta = ' from the pair' } })
lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
assert_eq(lines[#lines], 'hello from the pair', 'streamed text is replaced in place')

-- 2e. an assistant error is surfaced, not swallowed
c._test.on_event({
  type = 'message_end',
  message = { role = 'assistant', content = {}, stopReason = 'error', errorMessage = 'boom' },
})
lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
local has_err = false
for _, l in ipairs(lines) do
  if l:match '! boom' then
    has_err = true
  end
end
assert(has_err, 'assistant errors are shown in the panel')

-- 2f. a status line stays last while content streams in, then clears
c._test.on_event({ type = 'agent_start' })
lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
assert(lines[#lines]:match '⋯ thinking', 'agent_start shows a thinking line')
c._test.on_event({ type = 'message_update', assistantMessageEvent = { type = 'text_delta', delta = 'streamed' } })
lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
assert(lines[#lines]:match '⋯ thinking', 'status line stays after content')
assert(lines[#lines - 1]:match 'streamed', 'streamed text lands before the status line')
c._test.on_event({ type = 'message_end', message = { role = 'assistant', content = {}, stopReason = 'stop' } })
lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
local leaked = false
for _, l in ipairs(lines) do
  if l:match '⋯ ' then
    leaked = true
  end
end
assert(not leaked, 'status line is cleared after the message ends')

-- 3. pulse lines are highlighted
c._test.append('· pulse', 'CodefishPulse')
local pulse_line = vim.api.nvim_buf_line_count(buf)
local marks = vim.api.nvim_buf_get_extmarks(buf, -1, { pulse_line - 1, 0 }, { pulse_line - 1, -1 }, { details = true })
local hl_found = false
for _, m in ipairs(marks) do
  if m[4] and m[4].hl_group == 'CodefishPulse' then
    hl_found = true
  end
end
assert(hl_found, 'pulse line is highlighted')

-- 4. session dir is under XDG_STATE_HOME/codefish
local dir = c._test.session_dir()
assert(dir:match 'codefish', 'session dir contains codefish: ' .. dir)

-- 5. env for the pi child: pi's session-scoping vars are removed, credentials stay
vim.env.PI_SESSION_ID = '01a287e1-test'
vim.env.PI_SESSION_FILE = '/tmp/nope.jsonl'
vim.env.PI_PROVIDER = 'openai-codex'
vim.env.PI_MODEL = 'gpt-6.2-sol'
vim.env.PI_REASONING_LEVEL = 'xhigh'
vim.env.PI_BIFROST_KEY = 'keepme'
local env = c._test.build_env()
for _, k in ipairs { 'PI_SESSION_ID', 'PI_SESSION_FILE', 'PI_PROVIDER', 'PI_MODEL', 'PI_REASONING_LEVEL' } do
  assert_eq(env[k], nil, k .. ' must be stripped')
end
assert_eq(env.PI_BIFROST_KEY, 'keepme', 'provider credentials stay')
assert(env.PATH ~= nil, 'PATH stays')
assert(env.CODE_EDITOR_SOCKET ~= nil, 'socket is set')

-- 5b. jobstart must actually honour the removal (clear_env): a real child
-- process started with this env table sees no PI_MODEL
local out = '/tmp/codefish-env-check.out'
vim.fn.delete(out)
vim.fn.jobstart({ 'sh', '-c', 'env > ' .. out }, { env = env, clear_env = true })
vim.wait(3000, function()
  return vim.fn.filereadable(out) == 1
end)
vim.wait(200)
local body = table.concat(vim.fn.readfile(out), '\n')
assert(body:match('\nPI_MODEL=') == nil, 'child process does not see PI_MODEL')
assert(body:match('\nPI_BIFROST_KEY=keepme') ~= nil, 'child process sees PI_BIFROST_KEY')
vim.fn.delete(out)

-- 9. statusline activity: idle -> thinking (spinner) -> done -> idle
c._test.set_activity('idle')
assert(c._test.status():match 'pair ·', 'idle status')
c._test.set_activity('thinking')
assert(c._test.status():match 'pair [◐◓◑◒]', 'thinking status has spinner: ' .. c._test.status())
c._test.set_activity('done')
assert(c._test.status():match 'pair ✓', 'done status')
c._test.set_activity('error')
assert(c._test.status():match 'pair !', 'error status')
c._test.set_activity('idle')

-- 6. editor socket round-trip, non-blocking so the uv server can answer.
local path = c._test.socket_path()
c._test.start_socket()

local result
local client = vim.uv.new_pipe(false)
client:connect(path, function(err)
  if err then
    result = { error = err }
    return
  end
  client:write(vim.json.encode({ id = 1, method = 'editor_state', params = {} }) .. '\n')
end)
client:read_start(function(_, chunk)
  if chunk then
    result = vim.json.decode(chunk)
  end
end)

vim.wait(3000, function()
  return result ~= nil
end)

assert(result ~= nil, 'socket answered')
assert_eq(result.id, 1, 'socket response id')
assert(result.result and result.result.line ~= nil, 'editor_state returned a line field: ' .. vim.inspect(result))

-- 7. an unknown method answers with an error object rather than hanging
local result2
local client2 = vim.uv.new_pipe(false)
client2:connect(path, function()
  client2:write(vim.json.encode({ id = 2, method = 'nope', params = {} }) .. '\n')
end)
client2:read_start(function(_, chunk)
  if chunk then
    result2 = vim.json.decode(chunk)
  end
end)
vim.wait(3000, function()
  return result2 ~= nil
end)
assert(result2 and result2.result and result2.result.error, 'unknown method errors')

-- 8. navigation never lands in the panel, and prefers the editing window
-- Set up two editing windows plus the panel.
local edit1 = vim.api.nvim_get_current_win()
vim.api.nvim_buf_set_name(0, '/tmp/codefish-test-file.lua')
vim.bo.filetype = 'lua'
vim.cmd('vsplit')
local edit2 = vim.api.nvim_get_current_win()
vim.cmd('enew')
vim.api.nvim_buf_set_name(0, '/tmp/codefish-test-other.lua')
vim.bo.filetype = 'lua'
vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'a', 'b', 'c' })
c._test.state.last_edit_win = edit2

-- the panel opens without stealing focus
local before_win = vim.api.nvim_get_current_win()
c._test.show_panel()
assert_eq(vim.api.nvim_get_current_win(), before_win, 'show_panel does not steal focus')

-- editor_state reports an editing window, never the panel
c._test.state.last_edit_win = edit2
vim.api.nvim_set_current_win(edit2)
local st = c._test.editor_state()
assert_eq(st.window, edit2, 'editor_state reports the editing window')
assert(st.file and st.file:match 'codefish%-test%-other%.lua', 'editor_state reports the editing file: ' .. vim.inspect(st.file))
assert(st.windows and #st.windows >= 2, 'editor_state lists editing windows')

-- goto targets an editing window even when the current window is the panel
c._test.state.last_edit_win = edit1
vim.fn.writefile({ 'line1', 'line2', 'line3', 'line4' }, '/tmp/codefish-test-file.lua')
vim.cmd('edit! /tmp/codefish-test-file.lua')
local ok_open, res = c._test.editor_open({ path = '/tmp/codefish-test-file.lua', line = 3 })
assert(ok_open and res.ok, 'editor_open succeeds')
assert(vim.api.nvim_win_get_buf(vim.api.nvim_get_current_win()) ~= c._test.state.buf, 'focus is not in the panel')
local win_bufs = {}
for _, w in ipairs(vim.api.nvim_list_wins()) do
  win_bufs[w] = vim.api.nvim_win_get_buf(w)
end
assert(win_bufs[edit1] ~= c._test.state.buf, 'panel is not in the editing window')

-- 10. flash float: opens near the cursor, does not take focus, read-only, Esc closes
vim.fn.writefile({ 'a', 'b', 'c', 'd', 'e' }, '/tmp/codefish-flash-test.lua')
vim.cmd('edit! /tmp/codefish-flash-test.lua')
vim.cmd('split')
local ftarget = vim.api.nvim_get_current_win()
vim.cmd('split')
local fcur = vim.api.nvim_get_current_win()
vim.api.nvim_set_current_win(ftarget)
vim.api.nvim_win_set_cursor(ftarget, { 3, 0 })
c._test.flash_open('fn signature: foo(bar: usize)\nreturns void', 'hint')
assert(c._test.state.flash_win and vim.api.nvim_win_is_valid(c._test.state.flash_win), 'flash window opened')
local fwin = c._test.state.flash_win
local fcfg = vim.api.nvim_win_get_config(fwin)
assert(fcfg.focusable == false, 'flash is not focusable')
assert(vim.api.nvim_get_current_win() ~= fwin, 'flash does not take focus')
assert(vim.bo[vim.api.nvim_win_get_buf(fwin)].modifiable == false, 'flash buffer is read-only')
local flines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(fwin), 0, -1, false)
assert(flines[1]:match 'signature', 'flash shows the text')
-- the float sits above the cursor line (row < 2)
assert(fcfg.row < 2, 'flash is anchored above the cursor line: ' .. tostring(fcfg.row))
-- the panel logged the hint
local plines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
local logged = false
for _, l in ipairs(plines) do if l:match '· hint' then logged = true end end
assert(logged, 'flash is logged in the panel')
-- dismiss via the buffer-local <Esc> map (simulate by invoking it)
local fbuf = vim.api.nvim_win_get_buf(ftarget)
local esc = vim.fn.maparg('<Esc>', 'n', false, true)
-- the Esc map is installed on the editing buffer (the float is not focusable)
assert(type(esc) == 'table' and esc.buffer == 1, 'Esc is mapped on the editing buffer: ' .. vim.inspect(esc))
c._test.flash_close()
assert(not (c._test.state.flash_win and vim.api.nvim_win_is_valid(c._test.state.flash_win)), 'flash closes')

-- 11. editor_flash socket method opens the float
local result3
local client3 = vim.uv.new_pipe(false)
client3:connect(path, function()
  client3:write(vim.json.encode({ id = 3, method = 'editor_flash', params = { text = 'from socket', title = 't' } }) .. '\n')
end)
client3:read_start(function(_, chunk)
  if chunk then result3 = vim.json.decode(chunk) end
end)
vim.wait(3000, function() return result3 ~= nil end)
assert(result3 and result3.result and result3.result.ok, 'editor_flash socket method works')
assert(c._test.state.flash_win and vim.api.nvim_win_is_valid(c._test.state.flash_win), 'socket flash opened a float')
local fbuf3 = vim.api.nvim_win_get_buf(c._test.state.flash_win)
assert(vim.api.nvim_buf_get_lines(fbuf3, 0, 1, false)[1] == 'from socket', 'socket flash text')
c._test.flash_close()

c._test.stop_socket()
print('lua-check: PASS')
