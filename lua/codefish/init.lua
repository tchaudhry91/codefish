-- codefish — a Stockfish-style implementation partner for Neovim.
--
-- The plugin is a thin viewer for a `pi --mode rpc` child process: it owns the
-- panel buffer, the composer float, and the editor socket the pair extension
-- connects to. The pair's prompt and tools live in pi/pair.ts, shipped with
-- this plugin.
--
-- The panel's *placement* is the user's choice (see `config.open`). codefish
-- only guarantees it has a buffer and a window when it is visible.

local M = {}

local defaults = {
  cmd = { 'pi' },
  -- Extra args passed to pi. The plugin always appends --mode rpc, -e <pair.ts>,
  -- --pair, and --session-dir.
  pi_args = {},
  -- The panel is a bottom drawer (toggleterm-style): full width, `height` lines.
  width = 45, -- legacy/fallback width for custom `open` functions
  height = 12,
  -- Window placement for the panel: a function (buf, cfg) that opens a window,
  -- or nil for the default bottom drawer of `height` lines.
  open = nil,
  -- Keymaps are NOT installed by default; set `keys = true` to opt in, or map
  -- the user commands yourself.
  keys = false,
  keymaps = {
    toggle = '<leader>p',
    ask = '<leader>pa',
  },
  -- Where pair sessions live (throwaway, outside ~/.pi/agent/sessions).
  session_dir = nil, -- nil = $XDG_STATE_HOME/codefish/<repo-hash>
  -- Path to the pair extension; nil = <plugin root>/pi/pair.ts
  extension = nil,
  -- Environment passed to the pi child, e.g. CODE_EDITOR_SOCKET is added by us.
  env = {},
  -- Optional model/thinking overrides, appended to pi's argv when set.
  model = nil,
  thinking = nil,
  -- Expose M.status() for a statusline. Users wire it into mini.statusline,
  -- lualine, etc. Turn off to skip redraws.
  statusline = true,
}

M.config = vim.deepcopy(defaults)

-- Namespace for the panel's syntax highlights.
local ns = vim.api.nvim_create_namespace 'codefish'

---@class codefish.State
local state = {
  buf = nil,
  win = nil,
  job = nil,
  rpc_id = 0,
  pending = {},
  buf_line = nil,
  -- streaming assistant text
  streaming = {},
  stream_start = nil,
  -- editor socket
  sock = nil,
  clients = {},
  -- planner session chosen for this repo
  planner = nil,
  -- last non-panel window the user was in (target for navigation)
  last_edit_win = nil,
  -- whether the transient 'working' line is shown (it is always the last line)
  status_active = false,
  -- 'idle' | 'thinking' | 'working' | 'done' | 'error', for the statusline
  activity = 'idle',
  -- the transient hint float, if open
  flash_win = nil,
  flash_buf = nil,
  flash_ns = nil,
  -- the buffer whose <Esc> we overrode, and the previous local mapping
  flash_target_buf = nil,
  flash_prev_esc = nil,
}

-- ---------------------------------------------------------------------------
-- small helpers
-- ---------------------------------------------------------------------------

local function plugin_root()
  local source = debug.getinfo(1, 'S').source
  local path = source:sub(1, 1) == '@' and source:sub(2) or source
  -- .../codefish/lua/codefish/init.lua -> .../codefish
  return vim.fn.fnamemodify(path, ':h:h:h')
end

local function repo_root()
  local ok, out = pcall(function()
    return vim.trim(vim.fn.system { 'git', 'rev-parse', '--show-toplevel' })
  end)
  if ok and vim.v.shell_error == 0 and out ~= '' then
    return out
  end
  return vim.fn.getcwd()
end

local function repo_hash(root)
  -- small stable hash; not cryptographic, just a directory name
  local h = 0
  for i = 1, #root do
    h = (h * 31 + root:byte(i)) % 0x7fffffff
  end
  return tostring(h)
end

local function session_dir()
  if M.config.session_dir then
    return M.config.session_dir
  end
  local base = vim.env.XDG_STATE_HOME or (vim.env.HOME .. '/.local/state')
  return base .. '/codefish/' .. repo_hash(repo_root())
end

local function extension_path()
  if M.config.extension then
    return M.config.extension
  end
  return plugin_root() .. '/pi/pair.ts'
end

local function socket_path()
  local base = vim.env.XDG_RUNTIME_DIR or '/tmp'
  return base .. '/codefish-' .. repo_hash(repo_root()) .. '.sock'
end

local function notify(msg, level)
  vim.notify('codefish: ' .. msg, level or vim.log.levels.INFO)
end

-- ---------------------------------------------------------------------------
-- highlights and window styling
-- ---------------------------------------------------------------------------

local function setup_highlights()
  vim.api.nvim_set_hl(0, 'CodefishUser', { link = 'Title', default = true })
  vim.api.nvim_set_hl(0, 'CodefishSystem', { link = 'Comment', default = true })
  vim.api.nvim_set_hl(0, 'CodefishPulse', { link = 'Special', default = true })
  vim.api.nvim_set_hl(0, 'CodefishHandoff', { link = 'Constant', default = true })
  vim.api.nvim_set_hl(0, 'CodefishHandoffHeader', { link = 'Title', default = true })
  vim.api.nvim_set_hl(0, 'CodefishError', { link = 'ErrorMsg', default = true })
  vim.api.nvim_set_hl(0, 'CodefishFlash', { link = 'NormalFloat', default = true })
end

local function apply_window_opts(win)
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return
  end
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].signcolumn = 'no'
  vim.wo[win].list = false
  vim.wo[win].foldcolumn = '0'
  vim.wo[win].cursorline = false
  vim.wo[win].winfixheight = true
end

-- ---------------------------------------------------------------------------
-- panel buffer
-- ---------------------------------------------------------------------------

local function ensure_buf()
  if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
    return state.buf
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, 'codefish://pair')
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'hide'
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = 'codefish'
  vim.bo[buf].buflisted = false
  -- Read-only: nothing here is user-editable. Mutations go through append()
  -- and replace_stream(), which flip modifiable on only around their writes.
  vim.bo[buf].modifiable = false
  state.buf = buf
  return buf
end

local function is_visible()
  return state.win and vim.api.nvim_win_is_valid(state.win) and vim.api.nvim_win_get_buf(state.win) == state.buf
end

--- A window that can hold code: not the panel, not a sidebar, not a float,
--- not a terminal. nvim-tree and friends are excluded by filetype name.
local function is_editing_win(win)
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return false
  end
  if state.win and win == state.win then
    return false
  end
  local cfg = vim.api.nvim_win_get_config(win)
  if cfg.relative ~= '' then
    return false
  end
  local buf = vim.api.nvim_win_get_buf(win)
  local ft = vim.bo[buf].filetype
  if ft == 'codefish' or ft == 'NvimTree' or ft == 'Trouble' or ft == 'toggleterm' or ft == 'qf' then
    return false
  end
  if vim.bo[buf].buftype ~= '' then
    return false
  end
  return true
end

--- Remember the window the user was editing in, so navigation never lands in
--- the panel or a sidebar.
local function remember_edit_win()
  local win = vim.api.nvim_get_current_win()
  if is_editing_win(win) then
    state.last_edit_win = win
  end
end

--- Pick the window navigation should target.
--- `hint` is an optional window id or buffer path from the caller.
local function pick_target_win(hint)
  if type(hint) == 'number' and is_editing_win(hint) then
    return hint
  end
  if type(hint) == 'string' and hint ~= '' and hint ~= 'auto' and hint ~= 'current' then
    -- caller named a file: prefer a window already showing it
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if is_editing_win(win) then
        local b = vim.api.nvim_win_get_buf(win)
        local name = vim.api.nvim_buf_get_name(b)
        if name == hint or vim.fn.fnamemodify(name, ':.') == hint then
          return win
        end
      end
    end
  end
  if is_editing_win(vim.api.nvim_get_current_win()) then
    return vim.api.nvim_get_current_win()
  end
  if is_editing_win(state.last_edit_win) then
    return state.last_edit_win
  end
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if is_editing_win(win) then
      return win
    end
  end
  return nil
end

--- Default placement: a bottom drawer, full width x `height` lines,
--- toggleterm-style. `winfixheight` keeps it from bouncing as content streams.
local function default_open(buf)
  vim.cmd 'botright split'
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, buf)
  vim.api.nvim_win_set_height(win, math.max(1, math.floor(M.config.height)))
  vim.wo[win].winfixheight = true
  return win
end

--- True when the panel cursor is parked at the bottom (follow-tail).
local function at_bottom()
  if not is_visible() then
    return true
  end
  local last = vim.api.nvim_buf_line_count(state.buf)
  local cur = vim.api.nvim_win_get_cursor(state.win)[1]
  return cur >= last - 1
end

local function scroll_to_end(force)
  if is_visible() and (force or at_bottom()) then
    vim.api.nvim_win_set_cursor(state.win, { vim.api.nvim_buf_line_count(state.buf), 0 })
  end
end

--- Show the panel without ever moving the cursor into it. Opening a split or
--- calling a user `open()` changes the current window; we always restore the
--- window the user was in.
local function show_panel()
  local buf = ensure_buf()
  if is_visible() then
    return
  end
  local cur = vim.api.nvim_get_current_win()
  local open = M.config.open
  local win
  if type(open) == 'function' then
    win = open(buf, M.config)
  end
  if not (win and vim.api.nvim_win_is_valid(win)) then
    win = default_open(buf)
  end
  if vim.api.nvim_win_get_buf(win) ~= buf then
    vim.api.nvim_win_set_buf(win, buf)
  end
  state.win = win
  apply_window_opts(win)
  -- The panel is a read-only log: never leave the cursor parked in it.
  if vim.api.nvim_win_is_valid(cur) and cur ~= win then
    vim.api.nvim_set_current_win(cur)
  elseif vim.api.nvim_get_current_win() == win then
    local target = pick_target_win()
    if target then
      vim.api.nvim_set_current_win(target)
    end
  end
  scroll_to_end(true)
end

local function close_panel()
  if is_visible() then
    pcall(vim.api.nvim_win_close, state.win, true)
  end
  state.win = nil
end

local function panel_toggle()
  if is_visible() then
    close_panel()
  else
    show_panel()
  end
end

-- ---------------------------------------------------------------------------
-- panel rendering
-- ---------------------------------------------------------------------------

--- Number of lines that are conversation content. The transient status line,
--- when shown, is the last line and is excluded from this count so appends and
--- stream replacements always land before it.
local function content_count(buf)
  local count = vim.api.nvim_buf_line_count(buf)
  if state.status_active and count > 1 then
    return count - 1
  end
  return count
end

local function append(text, hl)
  local buf = ensure_buf()
  local lines = vim.split(tostring(text or ''), '\n', { plain = true })
  if #lines == 0 then
    lines = { '' }
  end
  local follow = at_bottom()
  local count = vim.api.nvim_buf_line_count(buf)
  -- A fresh buffer starts with one empty line; drop it so the first append is line 1.
  local fresh = count == 1 and vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == ''
  local edge = content_count(buf)
  if fresh then
    edge = 0
  end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, edge, edge, false, lines)
  if fresh then
    -- drop the placeholder line, which is now after the inserted lines
    vim.api.nvim_buf_set_lines(buf, #lines, #lines + 1, false, {})
  end
  if hl then
    for i = 1, #lines do
      if lines[i] ~= '' then
        vim.api.nvim_buf_add_highlight(buf, ns, hl, edge + i - 1, 0, -1)
      end
    end
  end
  vim.bo[buf].modifiable = false
  if follow then
    scroll_to_end(true)
  end
end

--- Replace the streamed block (from `state.stream_start` to the end of content)
--- with `text`. The transient status line, if present, is left in place.
local function replace_stream(text)
  local buf = state.buf
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local follow = at_bottom()
  local start = state.stream_start
  local count = content_count(buf)
  local lines = vim.split(tostring(text or ''), '\n', { plain = true })
  if #lines == 0 then
    lines = { '' }
  end
  vim.bo[buf].modifiable = true
  if start and start >= 1 and start <= count then
    vim.api.nvim_buf_set_lines(buf, start - 1, count, false, lines)
  else
    vim.api.nvim_buf_set_lines(buf, count, count, false, lines)
  end
  vim.bo[buf].modifiable = false
  if follow then
    scroll_to_end(true)
  end
end

local function begin_stream()
  local buf = ensure_buf()
  local count = vim.api.nvim_buf_line_count(buf)
  local fresh = count == 1 and vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == ''
  state.stream_start = fresh and 1 or content_count(buf) + 1
  state.streaming = {}
end

local function stream_delta(delta)
  state.streaming[#state.streaming + 1] = delta
  replace_stream(table.concat(state.streaming))
end

-- ---------------------------------------------------------------------------
-- editor socket (we host; the pair extension connects)
-- ---------------------------------------------------------------------------

local function editor_state()
  -- Report what the *user* is looking at. Focus is never in the panel, but if
  -- the socket is queried while it is, fall back to the last editing window.
  local win = vim.api.nvim_get_current_win()
  if not is_editing_win(win) then
    win = pick_target_win() or win
  end
  local buf = vim.api.nvim_win_get_buf(win)
  local name = vim.api.nvim_buf_get_name(buf)
  local rel = name ~= '' and vim.fn.fnamemodify(name, ':.') or nil
  local cursor = vim.api.nvim_win_get_cursor(win)
  local diags = vim.diagnostic.get(buf)
  local mode = vim.fn.mode()
  local selection = nil
  if mode:match '[vV\22]' then
    local a = vim.fn.getpos "'<"
    local b = vim.fn.getpos "'>"
    selection = tostring(a[2]) .. '-' .. tostring(b[2])
  end
  local windows = {}
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if is_editing_win(w) then
      local wb = vim.api.nvim_win_get_buf(w)
      local wn = vim.api.nvim_buf_get_name(wb)
      windows[#windows + 1] = {
        id = w,
        file = wn ~= '' and vim.fn.fnamemodify(wn, ':.') or nil,
        filetype = vim.bo[wb].filetype,
        current = w == win,
      }
    end
  end
  return {
    file = rel,
    line = cursor[1],
    col = cursor[2] + 1,
    filetype = vim.bo[buf].filetype,
    dirty = vim.bo[buf].modified,
    selection = selection,
    diagnostics = #diags,
    window = win,
    windows = windows,
  }
end

-- ---------------------------------------------------------------------------
-- transient hint float (editor_flash): near the cursor, read-only, never
-- focusable. Dismissed with <Esc> (or editor_flash_close / editing elsewhere
-- still leaves it; it only goes away when dismissed or replaced).
-- ---------------------------------------------------------------------------

local flash_autocmds = nil

local function flash_close()
  for _, w in ipairs { state.flash_win } do
    if w and vim.api.nvim_win_is_valid(w) then
      pcall(vim.api.nvim_win_close, w, true)
    end
  end
  state.flash_win = nil
  state.flash_buf = nil
  -- Restore the <Esc> mapping we borrowed from the editing buffer.
  if state.flash_target_buf and vim.api.nvim_buf_is_valid(state.flash_target_buf) then
    if state.flash_prev_esc then
      pcall(vim.keymap.set, 'n', '<Esc>', state.flash_prev_esc, { buffer = state.flash_target_buf, silent = true })
    else
      pcall(vim.keymap.del, 'n', '<Esc>', { buffer = state.flash_target_buf })
    end
  end
  state.flash_target_buf = nil
  state.flash_prev_esc = nil
  if flash_autocmds then
    pcall(vim.api.nvim_del_augroup_by_id, flash_autocmds)
    flash_autocmds = nil
  end
end

--- Open (or replace) the hint float near the cursor of the editing window.
--- `text` is markdown-ish plain text; `title` is an optional short heading.
local function flash_open(text, title)
  text = tostring(text or '')
  if text == '' then
    flash_close()
    return
  end
  local target = pick_target_win()
  if not target then
    return
  end
  flash_close()

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = 'codefish-flash'
  state.flash_buf = buf

  local lines = vim.split(text, '\n', { plain = true })
  local max_w = math.min(72, vim.o.columns - 6)
  local max_h = 12
  local width = 0
  for _, l in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(l))
  end
  width = math.max(20, math.min(max_w, width + 2))
  local height = math.max(1, math.min(max_h, #lines))

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  local cursor = vim.api.nvim_win_get_cursor(target)
  local row = cursor[1] - 1 -- 1-based line -> 0-based row
  local col = cursor[2]
  -- above the cursor line; clamp so the float stays on screen
  local anchor_row = math.max(0, row - height - 1)
  local anchor_col = math.max(0, math.min(col, vim.o.columns - width - 2))

  local ok, win = pcall(vim.api.nvim_open_win, buf, false, {
    relative = 'win',
    win = target,
    row = anchor_row,
    col = anchor_col,
    width = width,
    height = height,
    style = 'minimal',
    border = 'rounded',
    title = title and (' ' .. title .. ' ') or ' hint ',
    title_pos = 'left',
    focusable = false,
    zindex = 60,
    noautocmd = false,
  })
  if not ok or not win then
    state.flash_buf = nil
    return
  end
  state.flash_win = win
  append ''
  append('· hint: ' .. text, 'CodefishSystem')

  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = 'no'
  vim.wo[win].foldcolumn = '0'
  vim.wo[win].cursorline = false
  vim.wo[win].list = false
  vim.wo[win].winhl = 'Normal:CodefishFlash'

  -- The float is not focusable, so <Esc> must live on the editing buffer.
  -- Borrow its normal-mode <Esc> and put the old mapping back on close.
  local target_buf = vim.api.nvim_win_get_buf(target)
  local prev = vim.fn.maparg('<Esc>', 'n', false, true)
  state.flash_target_buf = target_buf
  state.flash_prev_esc = (type(prev) == 'table' and prev.buffer == 1) and (prev.rhs or prev.callback) or nil
  vim.keymap.set('n', '<Esc>', function()
    flash_close()
  end, { buffer = target_buf, nowait = true, silent = true, desc = 'Dismiss codefish hint' })

  -- If the window the float is attached to goes away, drop the float too.
  flash_autocmds = vim.api.nvim_create_augroup('codefish-flash', { clear = true })
  vim.api.nvim_create_autocmd('WinClosed', {
    group = flash_autocmds,
    callback = function(ev)
      if tonumber(ev.match) == target then
        flash_close()
      end
    end,
  })
  vim.api.nvim_create_autocmd('BufWipeout', {
    group = flash_autocmds,
    callback = function()
      if state.flash_win and vim.api.nvim_win_is_valid(state.flash_win) then
        local b = vim.api.nvim_win_get_buf(state.flash_win)
        if not vim.api.nvim_buf_is_valid(b) then
          flash_close()
        end
      end
    end,
  })
end

local function handle_request(client, msg)
  local method = msg.method
  local params = msg.params or {}
  local result = {}

  -- socket callbacks run in libuv's fast-event context; hop onto the main loop
  -- before touching the editor.
  local done = false
  local function respond(value)
    if done then
      return
    end
    done = true
    local payload = vim.json.encode { id = msg.id, result = value }
    vim.schedule(function()
      pcall(function()
        client:write(payload .. '\n')
      end)
    end)
  end

  vim.schedule(function()
    if method == 'editor_state' then
      respond(editor_state())
    elseif method == 'editor_buffers' then
      for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_loaded(b) then
          result[#result + 1] = {
            path = vim.api.nvim_buf_get_name(b),
            filetype = vim.bo[b].filetype,
            modified = vim.bo[b].modified,
          }
        end
      end
      respond(result)
    elseif method == 'editor_diagnostics' then
      local target = vim.api.nvim_get_current_buf()
      if params.path then
        target = vim.fn.bufnr(params.path)
      end
      if target and target > 0 then
        for _, d in ipairs(vim.diagnostic.get(target)) do
          result[#result + 1] = {
            line = d.lnum + 1,
            col = (d.col or 0) + 1,
            severity = d.severity,
            message = d.message,
            source = d.source,
          }
        end
      end
      respond(result)
    elseif method == 'editor_open' then
      local target = pick_target_win(params.window or params.path)
      if not target then
        respond { ok = false, error = 'no editing window to open into' }
      else
        -- Run :edit inside the target window without moving the user's focus.
        vim.api.nvim_win_call(target, function()
          vim.cmd.edit(vim.fn.fnameescape(params.path))
          if params.line then
            local col = (params.col or 1) - 1
            vim.api.nvim_win_set_cursor(target, { params.line, col })
          end
        end)
        respond { ok = true, window = target }
      end
    elseif method == 'editor_goto' then
      local target = pick_target_win(params.window or params.path)
      if not target then
        respond { ok = false, error = 'no editing window' }
      else
        local line = params.line or 1
        local col = (params.col or 1) - 1
        vim.api.nvim_win_set_cursor(target, { line, col })
        respond { ok = true, window = target }
      end
    elseif method == 'editor_flash' then
      flash_open(params.text, params.title)
      respond { ok = true }
    elseif method == 'editor_flash_close' then
      flash_close()
      respond { ok = true }
    else
      respond { error = 'unknown method: ' .. tostring(method) }
    end
  end)
end

local function start_socket()
  if state.sock then
    return
  end
  local path = socket_path()
  pcall(vim.fn.delete, path)
  local server = vim.uv.new_pipe(false)
  server:bind(path)
  server:listen(16, function(err)
    if err then
      notify('socket error: ' .. err, vim.log.levels.ERROR)
      return
    end
    local client = vim.uv.new_pipe(false)
    local ok, accept_err = server:accept(client)
    if not ok then
      notify('socket accept failed: ' .. tostring(accept_err), vim.log.levels.ERROR)
      return
    end
    local buffer = ''
    client:read_start(function(rerr, chunk)
      if rerr or not chunk then
        return
      end
      buffer = buffer .. chunk
      local nl = buffer:find('\n', 1, true)
      while nl do
        local line = buffer:sub(1, nl - 1)
        buffer = buffer:sub(nl + 1)
        local parsed, msg = pcall(vim.json.decode, line)
        if parsed and msg then
          handle_request(client, msg)
        end
        nl = buffer:find('\n', 1, true)
      end
    end)
    state.clients[#state.clients + 1] = client
  end)
  state.sock = server
end

local function stop_socket()
  if state.sock then
    pcall(function()
      state.sock:close()
    end)
    state.sock = nil
    pcall(vim.fn.delete, socket_path())
  end
end

-- ---------------------------------------------------------------------------
-- pi RPC child
-- ---------------------------------------------------------------------------

local function next_id()
  state.rpc_id = state.rpc_id + 1
  return tostring(state.rpc_id)
end

local function send(cmd)
  if not state.job or state.job == 0 then
    notify('pair is not running', vim.log.levels.WARN)
    return nil
  end
  local id = next_id()
  cmd.id = id
  local ok = pcall(function()
    vim.fn.chansend(state.job, vim.json.encode(cmd) .. '\n')
  end)
  if not ok then
    notify('failed to send to pair', vim.log.levels.ERROR)
    return nil
  end
  return id
end

--- Show or clear the transient working line. It is always the last line of
--- the buffer; appends and stream replacements insert before it.
local function set_status_line(text)
  local buf = state.buf
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return
  end
  local follow = at_bottom()
  vim.bo[buf].modifiable = true
  local count = vim.api.nvim_buf_line_count(buf)
  if state.status_active and count > 1 then
    vim.api.nvim_buf_set_lines(buf, count - 1, count, false, {})
    count = count - 1
  end
  state.status_active = false
  if text and text ~= '' then
    vim.api.nvim_buf_set_lines(buf, count, count, false, { text })
    state.status_active = true
    vim.api.nvim_buf_add_highlight(buf, ns, 'CodefishSystem', count, 0, -1)
  end
  vim.bo[buf].modifiable = false
  if follow then
    scroll_to_end(true)
  end
end

local spinner_frames = { '◐', '◓', '◑', '◒' }
local spinner_idx = 1
local spinner_timer = nil
local done_timer = nil

local function stop_spinner()
  if spinner_timer then
    pcall(function()
      spinner_timer:stop()
      spinner_timer:close()
    end)
    spinner_timer = nil
  end
end

local function redraw_status()
  if M.config.statusline then
    vim.cmd.redrawstatus()
  end
end

local function start_spinner()
  if spinner_timer then
    return
  end
  spinner_timer = vim.uv.new_timer()
  spinner_timer:start(
    0,
    120,
    vim.schedule_wrap(function()
      spinner_idx = (spinner_idx % #spinner_frames) + 1
      redraw_status()
    end)
  )
end

--- Update the activity flag shown in the statusline and redraw.
local function set_activity(activity)
  if done_timer then
    pcall(function()
      done_timer:stop()
      done_timer:close()
    end)
    done_timer = nil
  end
  state.activity = activity
  if activity == 'thinking' or activity == 'working' then
    start_spinner()
  else
    stop_spinner()
  end
  if activity == 'done' then
    -- fade back to idle after a few seconds so a stale ✓ doesn't linger
    done_timer = vim.uv.new_timer()
    done_timer:start(
      4000,
      0,
      vim.schedule_wrap(function()
        if state.activity == 'done' then
          state.activity = 'idle'
          redraw_status()
        end
      end)
    )
  end
  redraw_status()
end

--- A short label for the statusline: what the pair is doing right now.
function M.status()
  local a = state.activity
  if a == 'thinking' or a == 'working' then
    return ('pair %s%s'):format(spinner_frames[spinner_idx], a == 'working' and ' working' or '')
  elseif a == 'done' then
    return 'pair ✓'
  elseif a == 'error' then
    return 'pair !'
  end
  return 'pair ·'
end

local function on_event(event)
  local t = event.type
  if t == 'agent_start' then
    set_status_line '⋯ thinking'
    set_activity 'thinking'
  elseif t == 'agent_settled' then
    set_status_line(nil)
    set_activity 'done'
  elseif t == 'tool_execution_start' then
    -- Hidden from the conversation, but the user should still know the pair is
    -- busy rather than stuck.
    set_status_line '⋯ working'
    set_activity 'working'
  elseif t == 'message_end' then
    set_status_line(nil)
  end
  if t == 'message_update' then
    local ev = event.assistantMessageEvent or {}
    if ev.type == 'text_delta' then
      if not state.stream_start then
        begin_stream()
      end
      stream_delta(ev.delta or '')
    elseif ev.type == 'text_end' then
      -- authoritative content for this block
      state.streaming = { ev.content or '' }
      replace_stream(table.concat(state.streaming))
    end
  elseif t == 'message_start' then
    state.stream_start = nil
    state.streaming = {}
  elseif t == 'message_end' then
    local msg = event.message
    if msg and msg.role == 'assistant' then
      if state.stream_start then
        state.stream_start = nil
      else
        local text = {}
        for _, block in ipairs(msg.content or {}) do
          if block.type == 'text' then
            text[#text + 1] = block.text
          end
        end
        if #text > 0 then
          append(table.concat(text, '\n'))
        end
      end
      if msg.stopReason == 'error' then
        append('! ' .. tostring(msg.errorMessage or 'request failed'), 'CodefishError')
        set_activity 'error'
      end
      append ''
      scroll_to_end(true)
    elseif msg and msg.role == 'user' then
      local content = msg.content
      local parts = {}
      if type(content) == 'string' then
        parts[1] = content
      elseif type(content) == 'table' then
        for _, block in ipairs(content) do
          if block.type == 'text' then
            parts[#parts + 1] = block.text
          end
        end
      end
      if #parts > 0 then
        append('> ' .. table.concat(parts, '\n'), 'CodefishUser')
        append ''
      end
    end
  elseif t == 'extension_error' then
    append('! ' .. tostring(event.error), 'CodefishError')
  end
  -- Tool calls are deliberately invisible: the panel is the conversation,
  -- not a trace of the agent's plumbing.
end

local function handle_line(line)
  local ok, msg = pcall(vim.json.decode, line)
  if not ok or type(msg) ~= 'table' then
    return
  end
  if msg.type == 'response' then
    local resolve = state.pending[msg.id]
    if resolve then
      state.pending[msg.id] = nil
      resolve(msg)
    end
    return
  end
  if msg.type == 'extension_ui_request' then
    if msg.method == 'notify' then
      local text = msg.message or ''
      local own = text:match '^codefish: (.*)$'
      if own then
        append(own, 'CodefishSystem')
      elseif msg.notifyType == 'error' then
        notify(text, vim.log.levels.ERROR)
      end
    end
    return
  end
  on_event(msg)
end

--- Environment for the pi child: inherits the caller's but drops pi's
--- session-scoping variables. An nvim launched from inside a pi session (e.g.
--- via the bash tool) inherits PI_SESSION_ID / PI_SESSION_FILE / PI_PROVIDER /
--- PI_MODEL / PI_REASONING_LEVEL, and the pair child would then believe it
--- belongs to that parent session and use its model. The pair is its own
--- session. Provider credentials (PI_BIFROST_KEY, ANTHROPIC_API_KEY, ...) stay.
local function build_env()
  local env = vim.tbl_extend('force', {}, vim.fn.environ(), M.config.env or {})
  for _, k in ipairs { 'PI_SESSION_ID', 'PI_SESSION_FILE', 'PI_PROVIDER', 'PI_MODEL', 'PI_REASONING_LEVEL' } do
    env[k] = nil
  end
  env.CODE_EDITOR_SOCKET = socket_path()
  return env
end

local function start_pair()
  if state.job and state.job ~= 0 then
    return
  end
  start_socket()

  local cmd = vim.deepcopy(M.config.cmd)
  for _, a in ipairs(M.config.pi_args or {}) do
    cmd[#cmd + 1] = a
  end
  vim.list_extend(cmd, {
    '--mode',
    'rpc',
    '-e',
    extension_path(),
    '--session-dir',
    session_dir(),
    '--pair',
  })
  if M.config.model then
    vim.list_extend(cmd, { '--model', M.config.model })
  end
  if M.config.thinking then
    vim.list_extend(cmd, { '--thinking', M.config.thinking })
  end

  local env = build_env()

  local line_buf = ''
  local job = vim.fn.jobstart(cmd, {
    cwd = repo_root(),
    env = env,
    -- env REPLACES the inherited environment: without clear_env, jobstart
    -- merges env over the parent's, so a variable we removed from the table
    -- (PI_MODEL etc.) would still leak through from the parent.
    clear_env = true,
    on_stdout = function(_, data)
      -- jobstart's line splitting: data[1] continues a partial line from the
      -- previous callback, and data[#data] may itself be partial.
      for i, line in ipairs(data) do
        if i == 1 then
          line_buf = line_buf .. line
        else
          if line_buf ~= '' then
            handle_line(line_buf)
          end
          line_buf = line
        end
      end
    end,
    on_stderr = function(_, data)
      for _, line in ipairs(data) do
        if line ~= '' then
          append('[stderr] ' .. line, 'CodefishSystem')
        end
      end
    end,
    on_exit = function(_, code)
      state.job = nil
      append ''
      append('[pair exited: ' .. tostring(code) .. ']', 'CodefishSystem')
    end,
  })
  if job <= 0 then
    notify('failed to start pi (is it on PATH?)', vim.log.levels.ERROR)
    return
  end
  state.job = job
end

local function stop_pair()
  if state.job and state.job ~= 0 then
    vim.fn.jobstop(state.job)
  end
  state.job = nil
  stop_socket()
end

--- Send a request and resolve when the response arrives.
local function request(cmd, on_response, timeout)
  local id = send(cmd)
  if not id then
    return
  end
  state.pending[id] = function(msg)
    if on_response then
      on_response(msg)
    end
  end
  if timeout ~= false then
    vim.defer_fn(function()
      if state.pending[id] then
        state.pending[id] = nil
        notify('no response from pair for ' .. tostring(cmd.type), vim.log.levels.WARN)
      end
    end, 60000)
  end
end

-- ---------------------------------------------------------------------------
-- commands
-- ---------------------------------------------------------------------------

local function ensure_running()
  if not (state.job and state.job ~= 0) then
    start_pair()
    if not (state.job and state.job ~= 0) then
      return false
    end
  end
  return true
end

--- Capture the visual selection, if the user is in visual mode.
local function capture_selection()
  local mode = vim.fn.mode()
  if not mode:match '[vV\22]' then
    return nil
  end
  local ok, lines = pcall(vim.fn.getregion, vim.fn.getpos 'v', vim.fn.getpos '.', { type = mode })
  if ok and lines and #lines > 0 then
    return table.concat(lines, '\n')
  end
  return nil
end

--- Send a prompt to the pair, optionally with a selection block.
local function ask(text, selection)
  if not text or text == '' then
    return
  end
  if not ensure_running() then
    return
  end
  local message = text
  if selection and #selection > 0 then
    message = table.concat({ text, '', '<selection>', selection, '</selection>' }, '\n')
  end
  request({ type = 'prompt', message = message }, nil)
end

local function composer(pending_selection)
  local width = math.min(80, vim.o.columns - 8)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].modifiable = true
  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor',
    row = vim.o.lines - 3,
    col = math.floor((vim.o.columns - width) / 2),
    width = width,
    height = 1,
    style = 'minimal',
    border = 'rounded',
    title = ' ask codefish ',
    title_pos = 'center',
  })
  vim.cmd 'startinsert!'
  local function submit()
    local text = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or ''
    pcall(vim.api.nvim_win_close, win, true)
    ask(text, pending_selection)
  end
  vim.keymap.set({ 'n', 'i' }, '<CR>', submit, { buffer = buf, nowait = true })
  vim.keymap.set({ 'n', 'i' }, '<Esc>', function()
    pcall(vim.api.nvim_win_close, win, true)
  end, { buffer = buf, nowait = true })
end

--- Short label for a session path: the session id at the end of the filename.
local function session_label(path)
  local name = vim.fn.fnamemodify(path, ':t')
  -- <timestamp>_<uuid>.jsonl -> uuid (first 8 chars are enough to tell apart)
  local id = name:match '_(.+)%.jsonl$' or name
  return id
end

local function pair_init(arg)
  local root = repo_root()
  local cfgdir = vim.fn.expand '~/.pi/agent/sessions'
  local safe = '--' .. root:gsub('^/', ''):gsub('[/:]', '-') .. '--'
  local dir = cfgdir .. '/' .. safe
  local chosen
  if arg and arg ~= '' then
    chosen = vim.fn.expand(arg)
    if vim.fn.filereadable(chosen) == 0 then
      notify('planner session not found: ' .. chosen, vim.log.levels.ERROR)
      return
    end
  else
    local files = vim.fn.glob(dir .. '/*.jsonl', false, true)
    if #files == 0 then
      notify('no planner sessions for this repo (' .. dir .. ')', vim.log.levels.WARN)
      return
    end
    table.sort(files, function(a, b)
      return vim.fn.getftime(a) > vim.fn.getftime(b)
    end)
    if #files > 1 then
      vim.ui.select(files, {
        prompt = 'planner session:',
        format_item = function(path)
          return session_label(path)
        end,
      }, function(choice)
        if not choice then
          return
        end
        state.planner = choice
        if ensure_running() then
          append('> /pair-init ' .. vim.fn.fnamemodify(choice, ':t'), 'CodefishUser')
          append ''
          request { type = 'prompt', message = '/pair-init ' .. choice }
        end
      end)
      return
    end
    chosen = files[1]
  end
  state.planner = chosen
  show_panel()
  if ensure_running() then
    append('> /pair-init ' .. vim.fn.fnamemodify(chosen, ':t'), 'CodefishUser')
    append ''
    request { type = 'prompt', message = '/pair-init ' .. chosen }
  end
end

--- Fetch the last codefish-handoff custom message and show it in the panel.
local function show_handoff()
  request({ type = 'get_messages' }, function(resp)
    if not resp.success then
      return
    end
    local messages = resp.data and resp.data.messages or {}
    for i = #messages, 1, -1 do
      local m = messages[i]
      if m.role == 'custom' and m.customType == 'codefish-handoff' then
        local content = m.content
        if type(content) == 'table' then
          local parts = {}
          for _, block in ipairs(content) do
            if block.type == 'text' then
              parts[#parts + 1] = block.text
            end
          end
          content = table.concat(parts, '\n')
        end
        append ''
        append('── handoff note (paste into planner) ──', 'CodefishHandoffHeader')
        append(tostring(content), 'CodefishHandoff')
        append('──────────────────────────────────────', 'CodefishHandoffHeader')
        append ''
        return
      end
    end
  end)
end

local function pair_refresh()
  show_panel()
  if not ensure_running() then
    return
  end
  append('> /pair-refresh', 'CodefishUser')
  append ''
  request({ type = 'prompt', message = '/pair-refresh' }, function(resp)
    if resp.success then
      show_handoff()
    end
  end)
end

local function pair_pulse(topic)
  if not ensure_running() then
    return
  end
  local text = topic and ('/pair-pulse ' .. topic) or '/pair-pulse'
  append('· pulse', 'CodefishPulse')
  request { type = 'prompt', message = text }
end

-- ---------------------------------------------------------------------------
-- public API
-- ---------------------------------------------------------------------------

function M.setup(user)
  M.config = vim.tbl_deep_extend('force', M.config, user or {})
  setup_highlights()

  vim.api.nvim_create_user_command('PairInit', function(args)
    pair_init(args.args ~= '' and args.args or nil)
  end, { nargs = '?', desc = 'Seed the codefish pair from a planner session' })
  vim.api.nvim_create_user_command('PairRefresh', pair_refresh, { desc = 'Refresh the pair from the planner' })
  vim.api.nvim_create_user_command('PairAsk', function(args)
    ask(args.args)
  end, { nargs = '+', desc = 'Ask the codefish pair' })
  vim.api.nvim_create_user_command('PairPulse', function(args)
    pair_pulse(args.args ~= '' and args.args or nil)
  end, { nargs = '*', desc = 'Inject a codefish pulse' })
  vim.api.nvim_create_user_command('PairToggle', panel_toggle, { desc = 'Toggle the codefish panel' })
  vim.api.nvim_create_user_command('PairStop', stop_pair, { desc = 'Stop the codefish pair' })

  if M.config.keys then
    -- Normal mode only: this is the same slot as the terminal toggle, and a
    -- terminal-mode mapping would swallow space/p while the user is typing there.
    vim.keymap.set('n', M.config.keymaps.toggle, panel_toggle, { desc = 'Toggle codefish panel' })
    vim.keymap.set('n', M.config.keymaps.ask, function()
      composer()
    end, { desc = 'Ask codefish' })
    vim.keymap.set('v', M.config.keymaps.ask, function()
      local selection = capture_selection()
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, false, true), 'n', false)
      vim.schedule(function()
        composer(selection)
      end)
    end, { desc = 'Ask codefish about selection' })
  end

  vim.api.nvim_create_autocmd('VimLeavePre', {
    group = vim.api.nvim_create_augroup('codefish', { clear = true }),
    callback = stop_pair,
  })
end

-- Test hooks (not part of the public API).
M._test = {
  start_socket = start_socket,
  stop_socket = stop_socket,
  start_pair = start_pair,
  stop_pair = stop_pair,
  build_env = build_env,
  show_panel = show_panel,
  is_editing_win = is_editing_win,
  pick_target_win = pick_target_win,
  editor_state = editor_state,
  flash_open = flash_open,
  flash_close = flash_close,
  editor_open = function(params)
    local target = pick_target_win(params.window or params.path)
    if not target then
      return false, { ok = false, error = 'no editing window to open into' }
    end
    vim.api.nvim_win_call(target, function()
      vim.cmd.edit(vim.fn.fnameescape(params.path))
      if params.line then
        vim.api.nvim_win_set_cursor(target, { params.line, (params.col or 1) - 1 })
      end
    end)
    return true, { ok = true, window = target }
  end,
  socket_path = socket_path,
  session_dir = session_dir,
  ensure_buf = ensure_buf,
  append = append,
  is_visible = is_visible,
  handle_line = handle_line,
  on_event = on_event,
  set_activity = set_activity,
  status = M.status,
  ns = ns,
  state = state,
}

return M
