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

-- 2. append writes lines and leaves the buffer read-only
c._test.append('hello')
c._test.append('world\nsecond line')
local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
assert_eq(lines[1], 'hello', 'append line 1')
assert_eq(lines[2], 'world', 'append line 2')
assert_eq(lines[3], 'second line', 'append line 3')
assert_eq(vim.bo[buf].modifiable, false, 'buffer is read-only after append')

-- 3. session dir is under XDG_STATE_HOME/codefish
local dir = c._test.session_dir()
assert(dir:match('codefish'), 'session dir contains codefish: ' .. dir)

-- 4. editor socket round-trip, non-blocking so the uv server can answer.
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

-- 5. an unknown method answers with an error object rather than hanging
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
