local helpers = dofile('tests/helpers.lua')

local child = helpers.new_child_neovim()
local eq = helpers.expect.equality
local new_set = MiniTest.new_set

local project_names = { 'alpha', 'beta', 'gamma', 'delta' }

local temp_roots = {}
local servers = {}

-- Address of each server `start_server()` started, by label
local addrs = {}
local addr_of = function(label) return (assert(addrs[label], label)) end

--- Starts a real headless nvim as the server labelled `name` (a project, or
--- `<project>/<workspace>`), with `vim.g.tag` set to `name`.
--- @return integer chan RPC channel to the server
local start_server = function(root, name)
  local s = helpers.start_server(root .. '/servers', name)
  addrs[name] = s.addr
  table.insert(servers, s)
  vim.rpcrequest(s.chan, 'nvim_exec_lua', 'vim.g.tag = ...', { name })
  return s.chan
end

local stop_servers = function()
  for _, s in ipairs(servers) do
    helpers.stop_server(s)
  end
  servers, addrs = {}, {}
end

--- Sets up 'plex.projects' over real project folders and 'plex.agents' with
--- an agent that prints its prompt and stays running. `_G.projects` and
--- `_G.ha` are the modules. `plex.internal.rpc`'s `connect` is stubbed to
--- record each address it moves the UI to in `_G.connected`; the real one is
--- `_G.real_connect`. `_G.addr(label)` is the address of a project server.
--- @return string root
local setup_live = function()
  local root = vim.fn.tempname()
  table.insert(temp_roots, root)
  local spec = {}
  for _, name in ipairs(project_names) do
    vim.fn.mkdir(root .. '/' .. name, 'p')
    spec[#spec + 1] = { name = name, path = root .. '/' .. name }
  end
  vim.fn.writefile({ vim.json.encode(spec) }, root .. '/projects.json')
  child.lua(
    [[
    local o = ...
    _G.projects = require('plex.projects')
    _G.projects.setup({ store = o.root .. '/projects.json', server_dir = o.root .. '/servers' })
    local rpc = require('plex.internal.rpc')
    _G.connected, _G.real_connect = {}, rpc.connect
    rpc.connect = function(addr)
      if not rpc.is_self(addr) then table.insert(_G.connected, addr) end
    end
    _G.addr = function(label)
      local name, ws = label:match('^([^/]+)/(.+)$')
      return _G.projects.H.sock_for(name or label, ws)
    end
    _G.ha = require('plex.agents')
    _G.ha.setup({ agent_cmd = { 'sh', '-c', 'echo "$0"; sleep 30' } })
  ]],
    { { root = root } }
  )
  return root
end

local connected = function() return child.lua_get('_G.connected') end

--- Makes the child itself answer as the server labelled `label`, the way a
--- project server knows itself by the record it wrote.
local child_listen_as = function(root, label)
  child.lua(
    [[require('plex.internal.servers').register(...)]],
    { helpers.record_of(root .. '/servers', label) }
  )
  addrs[label] = child.lua_get('vim.v.servername')
end

local T = new_set({
  hooks = {
    pre_case = child.setup,
    post_case = function()
      stop_servers()
      for _, root in ipairs(temp_roots) do
        vim.fn.delete(root, 'rf')
      end
      temp_roots = {}
    end,
    post_once = child.stop,
  },
})

-- Real terminal buffers ('buftype' cannot be set to 'terminal' by hand), with
-- `PlexTerm` stubbed to read icons from `_G.icons` and agents from
-- `_G.agents` so a test can change them.
local add_term_code = [[
  local icon, title, agent = ...
  -- nil args before a non-nil one arrive over RPC as vim.NIL
  if icon == vim.NIL then icon = nil end
  if title == vim.NIL then title = nil end
  _G.icons, _G.agents = _G.icons or {}, _G.agents or {}
  -- the state each icon stands for, as plex.internal.status draws them
  local states = { ['∿'] = 'working', ['⏸'] = 'blocked', ['●'] = 'done', ['⊘'] = 'error', ['·'] = 'idle' }
  _G.PlexTerm = _G.PlexTerm or {
    get_icon = function(b) return _G.icons[b] end,
    get_status = function(b)
      local state = states[_G.icons[b] or '']
      return state and { state = state } or nil
    end,
    is_agent = function(b) return _G.agents[b] == true end,
  }
  vim.cmd.enew()
  vim.fn.jobstart({ 'sleep', '30' }, { term = true })
  local b = vim.api.nvim_get_current_buf()
  _G.icons[b] = icon
  _G.agents[b] = agent
  if title then vim.b[b].term_title = title end
  return { bufnr = b, name = vim.api.nvim_buf_get_name(b) }
]]

--- Adds a terminal to server `chan` (or the child when nil) with status `icon`
--- (none when nil) and, when given, terminal `title`. `agent` marks it as
--- having reported a status before.
--- @return { bufnr: integer, name: string }
local add_term = function(chan, icon, title, agent)
  if chan then
    return vim.rpcrequest(
      chan,
      'nvim_exec_lua',
      add_term_code,
      { icon, title, agent }
    )
  end
  return child.lua(add_term_code, { icon, title, agent })
end

--- Agents `M.list()` lists in the server labelled `label`, without `server`.
local agents_of = function(label)
  return child.lua(
    [[
    local label = ...
    local out = {}
    for _, g in ipairs(_G.ha.list()) do
      if g.server.label == label then
        g.server = nil
        out[#out + 1] = g
      end
    end
    return out
  ]],
    { label }
  )
end

--- Starts an agent with `prompt` in the server labelled `label`.
local add = function(label, prompt)
  return child.lua(
    'local label, prompt = ...; return _G.ha.add(_G.addr(label), prompt)',
    { label, prompt }
  )
end

--- The agent with terminal `bufnr` among those `M.list()` lists, as a Lua
--- expression to pass to `M.open()` or `M.remove()`.
local agent_expr = function(bufnr)
  return ('vim.iter(_G.ha.list()):find(function(g) return g.bufnr == %d end)'):format(
    bufnr
  )
end

--- `{ project, terminal name }` of every agent `M.list()` lists.
local listed = function()
  return child.lua_get(
    'vim.tbl_map(function(g) return { g.server.project, g.text } end, _G.ha.list())'
  )
end

T['M.list()'] = new_set()

T['M.list()']['lists terminals with a status from every running project'] = function()
  local root = setup_live()
  local beta = start_server(root, 'beta')
  local delta = start_server(root, 'delta')
  local working = add_term(delta, '∿')
  add_term(beta, nil) -- a terminal with no status
  local waiting = add_term(beta, '⏸')
  eq(listed(), { { 'beta', waiting.name }, { 'delta', working.name } })
  eq(
    child.lua_get('vim.tbl_map(function(g) return g.icon end, _G.ha.list())'),
    { '⏸', '∿' }
  )
end

T['M.list()']['lists an agent with no status as idle'] = function()
  local root = setup_live()
  local beta = start_server(root, 'beta')
  add_term(beta, '●', nil, true)
  add_term(beta, nil, nil, true) -- it cleared its state
  eq(
    child.lua_get('vim.tbl_map(function(g) return g.icon end, _G.ha.list())'),
    { '●', '·' }
  )
end

T['M.list()']['shows the terminal title without its state glyph'] = function()
  local root = setup_live()
  local beta = start_server(root, 'beta')
  add_term(beta, '∿', '◐ editing init.lua')
  add_term(beta, '⏸', 'plain title')
  eq(listed(), { { 'beta', 'editing init.lua' }, { 'beta', 'plain title' } })
end

T['M.list()']['falls back to the buffer name without a summary'] = function()
  local root = setup_live()
  local beta = start_server(root, 'beta')
  local untitled = add_term(beta, '∿') -- title is the default `term://` name
  local fresh = add_term(beta, '⏸', '✳ Claude Code')
  eq(listed(), { { 'beta', untitled.name }, { 'beta', fresh.name } })
end

T['M.list()']['says which servers answered'] = function()
  local root = setup_live()
  start_server(root, 'beta')
  local answered = child.lua_get(
    [[select(2, _G.ha.list(nil, {
    { addr = _G.addr('beta'), label = 'beta' },
    { addr = ..., label = 'gamma' },
  }))]],
    { helpers.dead_addr() }
  )
  eq(answered, { [child.lua_get("_G.addr('beta')")] = true })
end

T['M.list()']['skips a server without PlexTerm'] = function()
  local root = setup_live()
  start_server(root, 'beta') -- `--clean`, so no PlexTerm
  local delta = start_server(root, 'delta')
  local term = add_term(delta, '∿')
  eq(listed(), { { 'delta', term.name } })
end

T['M.list()']['passes them to on_done without waiting'] = function()
  local root = setup_live()
  local beta = start_server(root, 'beta')
  local term = add_term(beta, '∿')
  child.lua('_G.got = nil; _G.ha.list(function(a) _G.got = a end)')
  eq(child.wait_for('_G.got ~= nil'), true)
  eq(
    child.lua_get('vim.tbl_map(function(g) return g.bufnr end, _G.got)'),
    { term.bufnr }
  )
end

T['M.open()'] = new_set()

T['M.open()']['shows a remote terminal in its server, then connects'] = function()
  local root = setup_live()
  local beta = start_server(root, 'beta')
  local first = add_term(beta, '∿')
  add_term(beta, '⏸') -- now current in beta
  child.lua('_G.ha.open(' .. agent_expr(first.bufnr) .. ')')
  eq(vim.rpcrequest(beta, 'nvim_get_current_buf'), first.bufnr)
  eq(connected(), { addr_of('beta') })
end

T['M.open()']['shows a local terminal without connecting'] = function()
  local root = setup_live()
  child_listen_as(root, 'alpha')
  local here = add_term(nil, '∿')
  child.cmd('enew')
  -- the real `connect`, with `vim.cmd('...')` recorded; `vim.cmd.buffer` still works
  child.lua([[
    require('plex.internal.rpc').connect = _G.real_connect
    _G.cmds = {}
    local cmd = vim.cmd
    vim.cmd = setmetatable({}, {
      __call = function(_, c) table.insert(_G.cmds, c) end,
      __index = cmd,
    })
  ]])
  child.lua('_G.ha.open(' .. agent_expr(here.bufnr) .. ')')
  eq(child.api.nvim_get_current_buf(), here.bufnr)
  eq(child.lua_get('_G.cmds'), {})
end

T['M.add()'] = new_set()

T['M.add()']['starts a terminal in a workspace server, leaving its UI be'] = function()
  local root = setup_live()
  local feature = start_server(root, 'beta/feature')
  local before = vim.rpcrequest(feature, 'nvim_get_current_buf')
  local buf = add('beta/feature', 'fix the bug')
  eq(vim.rpcrequest(feature, 'nvim_get_current_buf'), before)
  eq(
    vim.rpcrequest(feature, 'nvim_exec_lua', 'return vim.bo[...].buftype', { buf }),
    'terminal'
  )
  eq(agents_of('beta/feature'), {
    {
      bufnr = buf,
      icon = '·',
      text = 'fix the bug',
      prompt = 'fix the bug',
    },
  })
  eq(
    vim.wait(
      5000,
      function()
        return vim.rpcrequest(feature, 'nvim_buf_get_lines', buf, 0, 1, false)[1]
          == 'fix the bug'
      end,
      50
    ),
    true
  )
end

T['M.add()']['starts a terminal in its own server in process'] = function()
  local root = setup_live()
  child_listen_as(root, 'alpha')
  local before = child.api.nvim_get_current_buf()
  local buf = add('alpha', 'hi')
  eq(child.api.nvim_get_current_buf(), before)
  eq(child.lua_get('vim.b[...].plex_prompt', { buf }), 'hi')
  eq(#agents_of('alpha'), 1)
end

T['M.add()']['lists no agents of a stopped server'] = function()
  setup_live()
  eq(agents_of('beta'), {})
end

T['M.add()']['shows the title over the prompt once the agent sets one'] = function()
  local root = setup_live()
  local beta = start_server(root, 'beta')
  local buf = add('beta', 'fix it')
  vim.rpcrequest(
    beta,
    'nvim_exec_lua',
    'vim.b[...].term_title = "✳ Fixing it"',
    { buf }
  )
  eq(agents_of('beta')[1].text, 'Fixing it')
  eq(agents_of('beta')[1].prompt, 'fix it')
end

T['M.add()']['reports the status of the agent'] = function()
  local root = setup_live()
  local beta = start_server(root, 'beta')
  local bot = add_term(beta, '⏸')
  vim.rpcrequest(
    beta,
    'nvim_exec_lua',
    [[
    local buf = ...
    _G.PlexTerm.get_status = function(b)
      if b ~= buf then return end
      return { state = 'blocked', kind = 'permission', msg = 'run rm?', started = 10, changed = 20 }
    end
  ]],
    { bot.bufnr }
  )
  local g = agents_of('beta')[1]
  eq({
    g.status.state,
    g.status.kind,
    g.status.progress,
    g.status.msg,
    g.status.started,
    g.status.changed,
  }, { 'blocked', 'permission', nil, 'run rm?', 10, 20 })
end

T['M.add()']['leaves out nvim-run terminals'] = function()
  local root = setup_live()
  local beta = start_server(root, 'beta')
  local bot = add_term(beta, '∿')
  vim.rpcrequest(
    beta,
    'nvim_exec_lua',
    'vim.b[...].nvim_run = { argv = { "make" } }',
    { bot.bufnr }
  )
  eq(agents_of('beta'), {})
end

T['M.add()']['drops an agent whose process exited'] = function()
  local root = setup_live()
  local beta = start_server(root, 'beta')
  local buf = add('beta', 'fix it')
  vim.rpcrequest(
    beta,
    'nvim_exec_lua',
    'vim.fn.jobstop(vim.bo[...].channel)',
    { buf }
  )
  eq(child.wait_for('#_G.ha.list() == 0'), true)
end

T['M.add()']['takes a function from the prompt to the command'] = function()
  local root = setup_live()
  local beta = start_server(root, 'beta')
  child.lua([[
    _G.ha.setup({
      agent_cmd = function(p) return { 'sh', '-c', 'echo "flag:$1"; sleep 30', 'sh', p } end,
    })
  ]])
  local buf = add('beta', 'fix it')
  eq(
    vim.wait(
      5000,
      function()
        return vim.rpcrequest(beta, 'nvim_buf_get_lines', buf, 0, 1, false)[1]
          == 'flag:fix it'
      end,
      50
    ),
    true
  )
  eq(agents_of('beta')[1].prompt, 'fix it')
end

T['M.add()']['refuses a function that returns no command'] = function()
  setup_live()
  child.lua([[
    _G.ha.setup({ agent_cmd = function() end })
    _G.notes = {}
    vim.notify = function(m) table.insert(_G.notes, m) end
  ]])
  eq(add('beta', 'hi'), vim.NIL)
  eq(child.lua_get('_G.notes'), { 'agents: agent_cmd returned no command' })
end

T['M.add()']['shows the title the status reports over the terminal title'] = function()
  local root = setup_live()
  local beta = start_server(root, 'beta')
  local bot = add_term(beta, '∿', '✳ Terminal title')
  vim.rpcrequest(
    beta,
    'nvim_exec_lua',
    [[
    local buf = ...
    _G.PlexTerm.get_status = function(b)
      if b == buf then return { state = 'working', title = 'Status title', app = 'codex' } end
    end
  ]],
    { bot.bufnr }
  )
  local g = agents_of('beta')[1]
  eq({ g.text, g.status.app }, { 'Status title', 'codex' })
end

T['M.add()']['ignores a terminal title that is only the program name'] = function()
  local root = setup_live()
  local beta = start_server(root, 'beta')
  local buf = add('beta', 'fix it')
  vim.rpcrequest(beta, 'nvim_exec_lua', 'vim.b[...].term_title = "sh"', { buf })
  eq(agents_of('beta')[1].text, 'fix it')
end

T['M.remove()'] = new_set()

T['M.remove()']['deletes the terminal of an agent in its server'] = function()
  local root = setup_live()
  local beta = start_server(root, 'beta')
  local buf = add('beta', 'fix it')
  eq(child.lua_get('_G.ha.remove(' .. agent_expr(buf) .. ')'), true)
  eq(vim.rpcrequest(beta, 'nvim_buf_is_valid', buf), false)
  eq(agents_of('beta'), {})
end

T['M.remove()']['deletes a terminal in its own server in process'] = function()
  local root = setup_live()
  child_listen_as(root, 'alpha')
  local buf = add('alpha', 'hi')
  eq(child.lua_get('_G.ha.remove(' .. agent_expr(buf) .. ')'), true)
  eq(child.api.nvim_buf_is_valid(buf), false)
end

T['M.remove()']['deletes a terminal shown behind a focused float'] = function()
  local root = setup_live()
  child_listen_as(root, 'alpha')
  local buf = add('alpha', 'hi')
  -- the terminal fills the only regular window, with the explorer over it
  child.api.nvim_set_current_buf(buf)
  child.cmd('only')
  local float =
    child.lua_get([[vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), true,
    { relative = 'editor', row = 1, col = 1, width = 10, height = 2 })]])
  eq(child.lua_get('_G.ha.remove(' .. agent_expr(buf) .. ')'), true)
  eq(child.api.nvim_buf_is_valid(buf), false)
  eq(child.api.nvim_get_current_win(), float)
end

T['M.list()']['lists agents of every running project server'] = function()
  local root = setup_live()
  child_listen_as(root, 'alpha')
  start_server(root, 'beta')
  start_server(root, 'beta/feature')
  start_server(root, 'delta')
  local a = add('alpha', 'one')
  local f = add('beta/feature', 'two')
  local d = add('delta', 'three')
  local where = function(list)
    return vim.tbl_map(
      function(g) return { g.server.project, g.server.workspace, g.bufnr, g.text } end,
      list
    )
  end
  eq(where(child.lua_get('_G.ha.list()')), {
    { 'alpha', 'default', a, 'one' },
    { 'beta', 'feature', f, 'two' },
    { 'delta', 'default', d, 'three' },
  })
  eq(child.lua_get('_G.ha.list()[2].server'), {
    project = 'beta',
    workspace = 'feature',
    addr = addr_of('beta/feature'),
    label = 'beta/feature',
  })
end

T['M.list()']['lists the servers that `servers` gives'] = function()
  local root = setup_live()
  local beta = start_server(root, 'beta')
  start_server(root, 'delta')
  local term = add_term(beta, '∿')
  child.lua(
    'local addr = ...; _G.ha.setup({ servers = function() return { { addr = addr, mine = true } } end })',
    { addr_of('beta') }
  )
  eq(
    child.lua_get('_G.ha.list()[1].server'),
    { addr = addr_of('beta'), mine = true }
  )
  eq(child.lua_get('#_G.ha.list()'), 1)
  eq(child.lua_get('_G.ha.list()[1].bufnr'), term.bufnr)
end

T['without plex.projects'] = new_set()

--- Sets up only 'plex.agents', with the agent of `setup_live()`.
local setup_alone = function()
  child.lua([[
    _G.ha = require('plex.agents')
    _G.ha.setup({ agent_cmd = { 'sh', '-c', 'echo "$0"; sleep 30' } })
  ]])
end

T['without plex.projects']['starts, lists and stops agents in this nvim'] = function()
  setup_alone()
  local before = child.api.nvim_get_current_buf()
  local buf = child.lua_get([[_G.ha.add(nil, 'hi')]])
  eq(child.api.nvim_get_current_buf(), before)
  local list = child.lua_get('_G.ha.list()')
  eq(#list, 1)
  eq({ list[1].bufnr, list[1].text }, { buf, 'hi' })
  local label = child.fn.fnamemodify(child.fn.getcwd(), ':~')
  eq(list[1].server, { addr = child.v.servername, label = label })
  eq(child.lua_get('_G.ha.remove(_G.ha.list()[1])'), true)
  eq(child.api.nvim_buf_is_valid(buf), false)
  eq(child.lua_get('package.loaded["plex.projects"] == nil'), true)
end

T['without plex.projects']['opens an agent without connecting'] = function()
  setup_alone()
  local buf = child.lua_get([[_G.ha.add(nil, 'hi')]])
  child.lua('_G.ha.open(_G.ha.list()[1])')
  eq(child.api.nvim_get_current_buf(), buf)
end

T['setup()'] = new_set()

T['setup()']['creates the global and merges config'] = function()
  setup_live()
  eq(child.lua_get('PlexAgents == _G.ha'), true)
  eq(
    child.lua_get('PlexAgents.config.agent_cmd'),
    { 'sh', '-c', 'echo "$0"; sleep 30' }
  )
  child.lua('_G.ha.setup()')
  eq(child.lua_get('PlexAgents.config.agent_cmd'), { 'claude' })
end

return T
