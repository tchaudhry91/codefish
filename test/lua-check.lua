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

-- 2c. tool calls are invisible in the panel
local before = vim.api.nvim_buf_line_count(buf)
c._test.on_event({ type = 'tool_execution_start', toolName = 'bash', args = { command = 'ls' } })
c._test.on_event({ type = 'tool_execution_end', toolName = 'bash', isError = false })
assert_eq(vim.api.nvim_buf_line_count(buf), before, 'tool execution adds nothing to the panel')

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

c._test.stop_socket()
print('lua-check: PASS')
