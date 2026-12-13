local helpers = dofile('tests/helpers.lua')

local child = helpers.new_child_neovim()
local eq = helpers.expect.equality
local new_set = MiniTest.new_set

local project_names = { 'alpha', 'beta', 'gamma', 'delta' }

local temp_roots = {}
--- Real directories, so `M.current()` can resolve a cwd against them,
--- listed in a store file at `<root>/projects.json`.
local new_projects = function()
  local root = vim.fn.tempname()
  local spec = {}
  for _, name in ipairs(project_names) do
    local path = root .. '/' .. name
    vim.fn.mkdir(path, 'p')
    spec[#spec + 1] = { name = name, path = path }
  end
  vim.fn.mkdir(root .. '/elsewhere', 'p')
  vim.fn.writefile({ vim.json.encode(spec) }, root .. '/projects.json')
  table.insert(temp_roots, root)
  return root
end

--- Options for `setup()` that read the store of `new_projects()`.
local setup_opts = function(root)
  return {
    store = root .. '/projects.json',
    server_dir = root .. '/servers',
  }
end

local cleanup_temp_roots = function()
  for _, root in ipairs(temp_roots) do
    vim.fn.delete(root, 'rf')
  end
  temp_roots = {}
end

--- Loads the module in the child with a synthetic project list, stubbing
--- `status` and `servers` (so no sockets are probed) and `connect` (so no
--- `:connect` runs). `_G.connected` records each target as a label.
--- @param running string[] labels of the running servers, in `servers()` order
--- @param cwd string? directory to chdir into first
local setup_ws = function(running, cwd)
  local root = new_projects()
  child.lua(
    [[
    local o, running = ...
    _G.projects = require('plex.projects')
    _G.projects.setup(o)
    _G.projects.status = function(name, ws)
      local label = _G.projects.label(name, ws)
      for _, r in ipairs(running) do
        if r == label or (not ws and vim.startswith(r, name .. '/')) then
          return 'running'
        end
      end
      return 'stopped'
    end
    _G.projects.servers = function()
      return vim.tbl_map(function(r)
        local name, ws = r:match('^([^/]+)/(.+)$')
        name, ws = name or r, ws or 'default'
        return { project = name, workspace = ws, addr = 'sock:' .. r, label = r }
      end, running)
    end
    _G.connected, _G.stop_current = {}, {}
    _G.projects.connect = function(name, ws, stop)
      table.insert(_G.connected, _G.projects.label(name, ws))
      -- `or false`: a nil hole would truncate the list on the way out
      table.insert(_G.stop_current, stop or false)
    end
  ]],
    { setup_opts(root), running }
  )
  if cwd ~= nil then child.fn.chdir(root .. '/' .. cwd) end
  return root
end

local connected = function() return child.lua_get('_G.connected') end
local stop_current = function() return child.lua_get('_G.stop_current') end

--- `M.quit()` falls back to `:qa`, which would take the child down with it.
--- Record commands instead; only module code runs `vim.cmd` during a test.
local stub_cmd = function()
  child.lua('_G.cmds = {}; vim.cmd = function(c) table.insert(_G.cmds, c) end')
end
local cmds = function() return child.lua_get('_G.cmds') end

local servers = {}

-- Project and workspace of each running server, as a Lua expression
local servers_where =
  'vim.tbl_map(function(s) return { project = s.project, workspace = s.workspace } end, _G.projects.servers())'

--- Record of the server labelled `label`, e.g. 'beta' or 'beta/feature'
local record_of = function(root, label)
  return helpers.record_of(root .. '/servers', label)
end

-- Address of each server `start_server()` started, by label
local addrs = {}
local addr_of = function(label) return (assert(addrs[label], label)) end

--- Starts a real headless nvim as the server labelled `name` (a project, or
--- `<project>/<workspace>`), with `vim.g.tag` set to `name` and each of `bufs`
--- added (listed unless `listed = false`).
--- @param root string from `setup_live()`
--- @param bufs { name: string, listed: boolean? }[]?
--- @return integer chan RPC channel to the server
local start_server = function(root, name, bufs)
  local s = helpers.start_server(root .. '/servers', name)
  local chan = s.chan
  addrs[name] = s.addr
  table.insert(servers, s)
  vim.rpcrequest(
    chan,
    'nvim_exec_lua',
    [[
      local name, bufs = ...
      vim.g.tag = name
      for _, b in ipairs(bufs) do
        vim.bo[vim.fn.bufadd(b.name)].buflisted = b.listed ~= false
      end
    ]],
    { name, bufs or {} }
  )
  return chan
end

local stop_servers = function()
  for _, s in ipairs(servers) do
    helpers.stop_server(s)
  end
  servers, addrs = {}, {}
end

--- Like `setup_ws()`, but `status` is real so live servers are probed. Only
--- `connect` is stubbed, and `MiniPick.start` records its source in `_G.source`.
--- @return string root
local setup_live = function()
  local root = new_projects()
  child.lua(
    [[
    _G.projects = require('plex.projects')
    _G.projects.setup(...)
    _G.connected, _G.real_connect = {}, _G.projects.connect
    _G.projects.connect = function(name, ws)
      table.insert(_G.connected, _G.projects.label(name, ws))
    end
    _G.MiniPick = {
      start = function(o) _G.source = o.source end,
    }
  ]],
    { setup_opts(root) }
  )
  return root
end

--- Makes the child itself answer as the server labelled `label`, the way a
--- project server knows itself by the record it wrote.
local child_listen_as = function(root, label)
  child.lua(
    [[require('plex.internal.servers').register(...)]],
    { record_of(root, label) }
  )
  addrs[label] = child.lua_get('vim.v.servername')
end

local T = new_set({
  hooks = {
    pre_case = child.setup,
    post_case = function()
      stop_servers()
      cleanup_temp_roots()
    end,
    post_once = child.stop,
  },
})

--- Names of `M.list()`, in order.
local names = function()
  return child.lua_get(
    'vim.tbl_map(function(p) return p.name end, _G.projects.list())'
  )
end

T['M.list()'] = new_set()

T['M.list()']['returns the stored order'] = function()
  setup_ws({})
  eq(names(), project_names)
end

T['M.list()']['skips a path listed twice'] = function()
  local root = setup_ws({})
  local store = root .. '/projects.json'
  local spec = vim.json.decode(vim.fn.readfile(store)[1])
  spec[#spec + 1] = { name = 'beta-again', path = root .. '/beta/' }
  vim.fn.writefile({ vim.json.encode(spec) }, store)
  eq(names(), project_names)
end

--- Collects notifications in the child's `_G.notes`.
local catch_notes = function()
  child.lua('_G.notes = {}; vim.notify = function(m) table.insert(_G.notes, m) end')
end

T['M.list()']['ignores a second project of the same name, and says so'] = function()
  local root = setup_ws({})
  local store = root .. '/projects.json'
  local spec = vim.json.decode(vim.fn.readfile(store)[1])
  spec[#spec + 1] = { name = 'beta', path = root .. '/elsewhere' }
  vim.fn.writefile({ vim.json.encode(spec) }, store)
  catch_notes()
  eq(names(), project_names)
  eq(child.lua_get('_G.projects.H.find("beta").path'), root .. '/beta')
  eq(child.lua_get('#_G.notes'), 1)
  eq(child.lua_get('_G.notes[1]'):find("'beta' is used twice", 1, true) ~= nil, true)
  -- once per change of the file, not on every read
  names()
  eq(child.lua_get('#_G.notes'), 1)
end

T['M.list()']['ignores an entry with no name or path'] = function()
  local root = setup_ws({})
  local store = root .. '/projects.json'
  local spec = vim.json.decode(vim.fn.readfile(store)[1])
  table.insert(spec, 2, { name = 'nowhere' })
  vim.fn.writefile({ vim.json.encode(spec) }, store)
  catch_notes()
  eq(names(), project_names)
  eq(
    child.lua_get('_G.notes[1]'):find('entry 2 has no name or path', 1, true) ~= nil,
    true
  )
end

T['M.list()']['is empty without a store file'] = function()
  child.lua('require("plex.projects").setup(...)', { { store = vim.fn.tempname() } })
  eq(child.lua_get('require("plex.projects").list()'), {})
end

T['M.add()'] = new_set()

--- Stored projects as written to disk.
local stored = function(root)
  return vim.json.decode(
    table.concat(vim.fn.readfile(root .. '/projects.json'), '\n')
  )
end

T['M.add()']['appends the folder to the store'] = function()
  local root = setup_ws({})
  vim.fn.mkdir(root .. '/new', 'p')
  eq(child.lua_get('_G.projects.add(...)', { root .. '/new' }), 'new')
  eq(names(), { 'alpha', 'beta', 'gamma', 'delta', 'new' })
  eq(stored(root)[5], { name = 'new', path = root .. '/new' })
end

T['M.add()']['prefixes the parent folder when the name is taken'] = function()
  local root = setup_ws({})
  vim.fn.mkdir(root .. '/other/alpha', 'p')
  eq(
    child.lua_get('_G.projects.add(...)', { root .. '/other/alpha' }),
    'other-alpha'
  )
end

T['M.add()']['does not add a path twice'] = function()
  local root = setup_ws({})
  -- trailing slash, as a picker or `:PlexProjectAdd` might give it
  eq(child.lua_get('_G.projects.add(...)', { root .. '/beta/' }), 'beta')
  eq(#stored(root), 4)
end

T['M.add()']['writes through a link to the store'] = function()
  local root = setup_ws({})
  local store, real = root .. '/projects.json', root .. '/dotfiles.json'
  vim.uv.fs_rename(store, real)
  vim.uv.fs_symlink(real, store)
  vim.fn.mkdir(root .. '/new', 'p')
  eq(child.lua_get('_G.projects.add(...)', { root .. '/new' }), 'new')
  eq(vim.uv.fs_lstat(store).type, 'link')
  eq(#stored(root), 5)
  -- no temporary file left behind
  eq(vim.fn.glob(root .. '/*.tmp'), '')
end

T['M.add()']['keeps what another server added since the list was read'] = function()
  local root = setup_ws({})
  eq(#child.lua_get('_G.projects.list()'), 4)
  -- another server adds one after this one read the list
  local list = stored(root)
  list[#list + 1] = { name = 'elsewhere', path = root .. '/elsewhere' }
  vim.fn.writefile({ vim.json.encode(list) }, root .. '/projects.json')
  vim.fn.mkdir(root .. '/new', 'p')
  eq(child.lua_get('_G.projects.add(...)', { root .. '/new' }), 'new')
  eq(
    vim.tbl_map(function(p) return p.name end, stored(root)),
    { 'alpha', 'beta', 'gamma', 'delta', 'elsewhere', 'new' }
  )
end

T['M.add()']['sees projects another server added'] = function()
  local root = setup_ws({})
  -- what a second server's `add()` leaves on disk
  local list = stored(root)
  list[#list + 1] = { name = 'elsewhere', path = root .. '/elsewhere' }
  vim.fn.writefile({ vim.json.encode(list) }, root .. '/projects.json')
  eq(names()[5], 'elsewhere')
end

T['M.pick_add()'] = new_set()

T['M.pick_add()']['lists folders under home that could be projects'] = function()
  local home = vim.fn.tempname()
  table.insert(temp_roots, home)
  for _, dir in ipairs({
    'Documents/x',
    'Pictures',
    '.cache/a',
    'Library/y',
    'a/node_modules/z',
    'a/b/c/d/e',
    'code/Documents',
    'code/repo/.git',
    'code/repo/src',
    'code/jj/.jj',
    'code/jj/sub',
  }) do
    vim.fn.mkdir(home .. '/' .. dir, 'p')
  end
  vim.fn.writefile({}, home .. '/file')
  child.lua(
    [[
    vim.env.HOME = ...
    _G.projects = require('plex.projects')
    _G.projects.setup({ store = vim.fn.tempname() })
    vim.ui.select = function(items) _G.picked = items end
    _G.projects.pick_add()
  ]],
    { home }
  )
  eq(child.lua_get('vim.tbl_map(function(i) return i.text end, _G.picked)'), {
    '~/a',
    '~/a/b',
    '~/a/b/c',
    '~/a/b/c/d',
    '~/code',
    '~/code/Documents',
    '~/code/jj',
    '~/code/repo',
  })
  eq(child.lua_get('_G.picked[1].path'), home .. '/a')
end

T['M.remove()'] = new_set()

T['M.remove()']['drops the project from the store, not from disk'] = function()
  local root = setup_ws({})
  eq(child.lua_get([[_G.projects.remove('beta')]]), true)
  eq(names(), { 'alpha', 'gamma', 'delta' })
  eq(#stored(root), 3)
  eq(vim.fn.isdirectory(root .. '/beta'), 1)
end

T['M.remove()']['stops every server of the project'] = function()
  local root = setup_live()
  start_server(root, 'beta')
  start_server(root, 'beta/feature')
  start_server(root, 'delta')
  eq(child.lua_get([[_G.projects.remove('beta')]]), true)
  eq(vim.fn.filereadable(record_of(root, 'beta')), 0)
  eq(vim.fn.filereadable(record_of(root, 'beta/feature')), 0)
  eq(child.lua_get(servers_where), { { project = 'delta', workspace = 'default' } })
end

T['M.remove()']['refuses the project this nvim is in'] = function()
  local root = setup_ws({}, 'beta')
  child.lua(
    '_G.notes = {}; vim.notify = function(msg) table.insert(_G.notes, msg) end'
  )
  eq(child.lua_get([[_G.projects.remove('beta')]]), vim.NIL)
  eq(#stored(root), 4)
  eq(child.lua_get('_G.notes'), {
    "projects: can't remove beta: this nvim is in it. Connect to another project first",
  })
end

T['M.current()'] = new_set()

--- A field of `M.current()`, or vim.NIL outside a project.
local current = function(field)
  return child.lua_get(('(_G.projects.current() or {}).%s'):format(field))
end

T['M.current()']['resolves cwd to its project'] = function()
  local root = setup_ws({}, 'gamma')
  -- no `addr`: its server is not running
  eq(child.lua_get('_G.projects.current()'), {
    index = 3,
    name = 'gamma',
    path = root .. '/gamma',
  })
end

T['M.current()']['is nil outside any project'] = function()
  setup_ws({}, 'elsewhere')
  eq(child.lua_get('_G.projects.current()'), vim.NIL)
end

T['M.quit()'] = new_set()

--- Like `setup_ws()`, with the child listening as server `here` when given.
local setup_quit = function(running, here)
  local root = setup_ws(running, 'alpha')
  if here then child_listen_as(root, here) end
end

T['M.quit()']['connects to the next running, stopping the current'] = function()
  setup_quit({ 'alpha', 'gamma' }, 'alpha')
  child.lua('_G.projects.quit()')
  eq(connected(), { 'gamma' })
  eq(stop_current(), { true })
end

T['M.quit()']['wraps to the first running'] = function()
  setup_quit({ 'alpha', 'delta' }, 'delta')
  child.lua('_G.projects.quit()')
  eq(connected(), { 'alpha' })
  eq(stop_current(), { true })
end

T['M.quit()']['moves through workspaces of the same project'] = function()
  setup_quit({ 'alpha', 'alpha/one', 'beta' }, 'alpha')
  child.lua('_G.projects.quit()')
  eq(connected(), { 'alpha/one' })
end

T['M.quit()']['moves on from a workspace server'] = function()
  setup_quit({ 'alpha', 'alpha/one', 'beta' }, 'alpha/one')
  child.lua('_G.projects.quit()')
  eq(connected(), { 'beta' })
end

T['M.quit()']['ignores a count'] = function()
  setup_quit({ 'alpha', 'beta', 'gamma', 'delta' }, 'alpha')
  -- `<Space>` rather than `<Leader>`: 'scripts/minimal_init.lua' sets no mapleader
  child.lua([[vim.keymap.set('n', '<Space>wq', '<Cmd>lua _G.projects.quit()<CR>')]])
  child.type_keys('3 wq')
  eq(connected(), { 'beta' })
end

T['M.quit()']['quits when it is the only running one'] = function()
  setup_quit({ 'beta' }, 'beta')
  stub_cmd()
  child.lua('_G.projects.quit()')
  eq(cmds(), { 'qa' })
  eq(connected(), {})
end

T['M.quit()']['quits when none are running'] = function()
  setup_quit({})
  stub_cmd()
  child.lua('_G.projects.quit()')
  eq(cmds(), { 'qa' })
  eq(connected(), {})
end

T['M.quit()']['lands on the first running from an nvim that is no server'] = function()
  setup_quit({ 'gamma', 'delta' })
  child.lua('_G.projects.quit()')
  eq(connected(), { 'gamma' })
  eq(stop_current(), { true })
end

T['M.current()']['is its own project in any cwd'] = function()
  local root = setup_live()
  child_listen_as(root, 'beta')
  child.fn.chdir(root .. '/elsewhere')
  eq(current('index'), 2)
  eq(current('name'), 'beta')
end

T['M.current()']['resolves a cwd in a workspace of the project'] = function()
  local root = new_projects()
  local o = setup_opts(root)
  o.workspace_dir = root .. '/workspaces'
  vim.fn.mkdir(o.workspace_dir .. '/gamma/feature', 'p')
  child.lua('_G.projects = require("plex.projects"); _G.projects.setup(...)', { o })
  child.fn.chdir(o.workspace_dir .. '/gamma/feature')
  eq(current('index'), 3)
  eq(current('workspace'), 'feature')
end

--- Like `setup_ws()`, with `alpha` at a jj repo that has workspaces `one` and
--- `two` under the workspace dir. Notifications go to `_G.notes`.
--- @return string root, string repo
local setup_jj = function()
  helpers.skip_if_no_jj()
  local root = setup_ws({})
  local repo = helpers.new_jj_repo({ ['a.txt'] = { 'a' } })
  table.insert(temp_roots, repo)
  local o = setup_opts(root)
  o.workspace_dir = root .. '/workspaces'
  local spec = vim.json.decode(vim.fn.readfile(o.store)[1])
  spec[1].path = repo
  vim.fn.writefile({ vim.json.encode(spec) }, o.store)
  for _, ws in ipairs({ 'one', 'two' }) do
    vim.fn.mkdir(o.workspace_dir .. '/alpha', 'p')
    helpers.jj(
      repo,
      'workspace',
      'add',
      '--name',
      ws,
      o.workspace_dir .. '/alpha/' .. ws
    )
  end
  child.lua(
    [[
    _G.projects.setup(...)
    _G.notes = {}
    vim.notify = function(msg) table.insert(_G.notes, msg) end
  ]],
    { o }
  )
  return root, repo
end

--- Like `setup_jj()`, with `alpha` at a git repo that has worktrees `one`
--- and `two` under the workspace dir.
--- @return string root, string repo
local setup_git = function()
  helpers.skip_if_no_git()
  local root = setup_ws({})
  local repo = helpers.new_git_repo({ ['a.txt'] = { 'a' } })
  table.insert(temp_roots, repo)
  local o = setup_opts(root)
  o.workspace_dir = root .. '/workspaces'
  local spec = vim.json.decode(vim.fn.readfile(o.store)[1])
  spec[1].path = repo
  vim.fn.writefile({ vim.json.encode(spec) }, o.store)
  vim.fn.mkdir(o.workspace_dir .. '/alpha', 'p')
  for _, ws in ipairs({ 'one', 'two' }) do
    helpers.git(
      repo,
      'worktree',
      'add',
      '--quiet',
      '-b',
      ws,
      o.workspace_dir .. '/alpha/' .. ws
    )
  end
  child.lua(
    [[
    _G.projects.setup(...)
    _G.notes = {}
    vim.notify = function(msg) table.insert(_G.notes, msg) end
  ]],
    { o }
  )
  return root, repo
end

T['M.current()']['workspace'] = new_set()

T['M.current()']['workspace']['is default in the project folder'] = function()
  local _, repo = setup_jj()
  child.fn.chdir(repo)
  eq(current('workspace'), 'default')
end

T['M.current()']['workspace']['names the workspace cwd is in'] = function()
  local root = setup_jj()
  child.fn.chdir(root .. '/workspaces/alpha/two')
  eq(current('workspace'), 'two')
end

T['M.current()']['workspace']['is the one this server serves, whatever cwd'] = function()
  local root, repo = setup_jj()
  child_listen_as(root, 'alpha/two')
  child.fn.chdir(repo)
  eq(current('workspace'), 'two')
end

T['M.current()']['workspace']['is nil for the server of a project in no repo'] = function()
  local root = setup_jj()
  child_listen_as(root, 'beta')
  eq(current('workspace'), vim.NIL)
end

T['M.current()']['workspace']['is nil in a project in no repo'] = function()
  local root = setup_jj()
  child.fn.chdir(root .. '/beta')
  eq(current('workspace'), vim.NIL)
end

T['M.current()']['workspace']['is nil outside any project'] = function()
  local root = setup_jj()
  child.fn.chdir(root .. '/elsewhere')
  eq(current('workspace'), vim.NIL)
end

T['server_dir'] = new_set()

T['server_dir']['records each server it starts, at its own address'] = function()
  local root = setup_live()
  local addr = child.lua_get([[_G.projects.ensure('beta')]])
  eq(type(addr), 'string')
  local rec = vim.json.decode(table.concat(vim.fn.readfile(record_of(root, 'beta'))))
  eq(rec.addr, addr)
  eq(child.lua_get([[_G.projects.status('beta', 'default')]]), 'running')
  eq(
    child.lua_get([[_G.projects.run('beta', nil, 'return vim.v.servername')]]),
    addr
  )
  child.cmd('PlexProjectStop beta')
  eq(vim.fn.filereadable(record_of(root, 'beta')), 0)
end

T['server_dir']['a server that is not running is not asked'] = function()
  setup_live()
  eq(child.lua_get([[_G.projects.run('beta', nil, 'return 1')]]), vim.NIL)
end

T['M.ensure()'] = new_set()

T['M.ensure()']['returns the address of a running workspace server'] = function()
  local root = setup_live()
  start_server(root, 'beta/feature')
  eq(
    child.lua_get('_G.projects.ensure(...)', { 'beta', 'feature' }),
    addr_of('beta/feature')
  )
end

T['M.ensure()']['refuses a workspace the project does not have'] = function()
  setup_jj()
  eq(child.lua_get('_G.projects.ensure(...)', { 'alpha', 'nope' }), vim.NIL)
  eq(child.lua_get('_G.notes'), { "projects: alpha has no workspace 'nope'" })
end

T['M.status()'] = new_set()

T['M.status()']['is per workspace, or any for the project'] = function()
  local root = setup_live()
  start_server(root, 'beta/feature')
  eq(child.lua_get('_G.projects.status(...)', { 'beta', 'feature' }), 'running')
  eq(child.lua_get('_G.projects.status(...)', { 'beta', 'default' }), 'stopped')
  eq(child.lua_get('_G.projects.status(...)', { 'beta' }), 'running')
  eq(child.lua_get('_G.projects.status(...)', { 'gamma' }), 'stopped')
end

T['M.servers()'] = new_set()

T['M.servers()']['lists running servers by project, default workspace first'] = function()
  local root = setup_live()
  start_server(root, 'delta')
  start_server(root, 'beta/zed')
  start_server(root, 'beta/feature')
  start_server(root, 'beta')
  -- a record left by a server that died
  vim.fn.writefile(
    { vim.json.encode({ addr = helpers.dead_addr() }) },
    record_of(root, 'gamma')
  )
  eq(child.lua_get(servers_where), {
    { project = 'beta', workspace = 'default' },
    { project = 'beta', workspace = 'feature' },
    { project = 'beta', workspace = 'zed' },
    { project = 'delta', workspace = 'default' },
  })
  eq(child.lua_get('_G.projects.servers()[2]'), {
    project = 'beta',
    workspace = 'feature',
    addr = addr_of('beta/feature'),
    label = 'beta/feature',
  })
end

--- Leaves an unsaved change in the current buffer of the server on `chan`.
local leave_unsaved = function(chan)
  vim.rpcrequest(
    chan,
    'nvim_exec_lua',
    [[vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'draft' })]],
    {}
  )
end

--- True while a server listens at `sock`.
local listening = function(sock)
  local ok, chan = pcall(vim.fn.sockconnect, 'pipe', sock, { rpc = true })
  if ok and chan ~= 0 then pcall(vim.fn.chanclose, chan) end
  return ok and chan ~= 0
end

T['M.stop()'] = new_set()

T['M.stop()']['stops one workspace server, or every one of a project'] = function()
  local root = setup_live()
  start_server(root, 'beta')
  start_server(root, 'beta/feature')
  start_server(root, 'beta/zed')
  child.cmd('PlexProjectStop beta/feature')
  eq(child.lua_get(servers_where), {
    { project = 'beta', workspace = 'default' },
    { project = 'beta', workspace = 'zed' },
  })
  child.cmd('PlexProjectStop beta')
  eq(child.lua_get('_G.projects.servers()'), {})
end

T['M.stop()']['refuses a server with unsaved changes, unless forced'] = function()
  local root = setup_live()
  start_server(root, 'beta')
  leave_unsaved(start_server(root, 'beta/feature'))
  child.lua(
    '_G.notes = {}; vim.notify = function(msg) table.insert(_G.notes, msg) end'
  )
  child.cmd('PlexProjectStop beta')
  helpers.expect.match(
    child.lua_get('_G.notes[1]'),
    "can't stop beta: unsaved changes"
  )
  eq(#child.lua_get('_G.projects.servers()'), 2)
  child.cmd('PlexProjectStop! beta')
  eq(child.lua_get('_G.projects.servers()'), {})
end

T['M.remove_workspace()'] = new_set()

--- Workspace names jj knows about in `repo`, sorted.
local jj_workspaces = function(repo)
  local out = helpers.jj(repo, 'workspace', 'list', '-T', 'stringify(name) ++ "\\n"')
  local names = vim.split(vim.trim(out), '\n')
  table.sort(names)
  return names
end

T['M.remove_workspace()']['forgets the workspace and deletes its folder'] = function()
  local root, repo = setup_jj()
  eq(child.lua_get([[_G.projects.remove_workspace('alpha', 'one')]]), true)
  eq(jj_workspaces(repo), { 'default', 'two' })
  eq(vim.fn.isdirectory(root .. '/workspaces/alpha/one'), 0)
  eq(vim.fn.isdirectory(root .. '/workspaces/alpha/two'), 1)
end

T['M.remove_workspace()']['forgets a workspace whose name has spaces'] = function()
  local root, repo = setup_jj()
  local path = root .. '/workspaces/alpha/fix the bug'
  helpers.jj(repo, 'workspace', 'add', '--name', 'fix the bug', path)
  eq(child.lua_get([[_G.projects.remove_workspace('alpha', 'fix the bug')]]), true)
  eq(jj_workspaces(repo), { 'default', 'one', 'two' })
  eq(vim.fn.isdirectory(path), 0)
end

T['M.remove_workspace()']['forgets a workspace whose folder is already gone'] = function()
  local root, repo = setup_jj()
  vim.fn.delete(root .. '/workspaces/alpha/one', 'rf')
  eq(child.lua_get([[_G.projects.remove_workspace('alpha', 'one')]]), true)
  eq(jj_workspaces(repo), { 'default', 'two' })
  eq(child.lua_get('_G.notes'), {})
end

T['M.remove_workspace()']['stops its server first'] = function()
  local root = setup_jj()
  -- `status` is stubbed, so ask the server itself
  start_server(root, 'alpha/one')
  local sock = addr_of('alpha/one')
  local up = function()
    local ok, chan = pcall(vim.fn.sockconnect, 'pipe', sock, { rpc = true })
    if ok and chan ~= 0 then pcall(vim.fn.chanclose, chan) end
    return ok and chan ~= 0
  end
  eq(up(), true)
  eq(child.lua_get([[_G.projects.remove_workspace('alpha', 'one')]]), true)
  eq(up(), false)
end

T['M.remove_workspace()']['keeps edits jj has not seen yet'] = function()
  local root, repo = setup_jj()
  -- written after jj last ran in the workspace, as an agent would
  vim.fn.writefile({ 'work' }, root .. '/workspaces/alpha/one/new.txt')
  eq(child.lua_get([[_G.projects.remove_workspace('alpha', 'one')]]), true)
  local holding = helpers.jj(
    repo,
    'log',
    '--no-graph',
    '-r',
    'files("new.txt")',
    '-T',
    'commit_id ++ "\n"'
  )
  eq(vim.trim(holding) ~= '', true)
end

T['M.remove_workspace()']['refuses a server with unsaved changes'] = function()
  local root, repo = setup_jj()
  leave_unsaved(start_server(root, 'alpha/one'))
  local sock = addr_of('alpha/one')
  eq(child.lua_get([[_G.projects.remove_workspace('alpha', 'one')]]), vim.NIL)
  helpers.expect.match(
    child.lua_get('_G.notes[#_G.notes]'),
    'unsaved changes in %[No Name%]'
  )
  eq(listening(sock), true)
  eq(jj_workspaces(repo), { 'default', 'one', 'two' })

  eq(child.lua_get([[_G.projects.remove_workspace('alpha', 'one', true)]]), true)
  eq(listening(sock), false)
  eq(jj_workspaces(repo), { 'default', 'two' })
end

T['M.remove_workspace()']['refuses the default workspace'] = function()
  local _, repo = setup_jj()
  eq(child.lua_get([[_G.projects.remove_workspace('alpha', 'default')]]), vim.NIL)
  eq(jj_workspaces(repo), { 'default', 'one', 'two' })
  eq(vim.fn.isdirectory(repo), 1)
  eq(
    child.lua_get('_G.notes'),
    { "projects: can't remove alpha: it is the project folder" }
  )
end

T['M.remove_workspace()']['refuses the workspace this nvim is in'] = function()
  local root, repo = setup_jj()
  child.fn.chdir(root .. '/workspaces/alpha/one')
  eq(child.lua_get([[_G.projects.remove_workspace('alpha', 'one')]]), vim.NIL)
  eq(jj_workspaces(repo), { 'default', 'one', 'two' })
  eq(child.lua_get('_G.notes'), {
    "projects: can't remove alpha/one: this nvim is in it. Connect to another workspace first",
  })
end

T['M.remove_workspace()']['refuses a workspace the project does not have'] = function()
  setup_jj()
  eq(child.lua_get([[_G.projects.remove_workspace('alpha', 'nope')]]), vim.NIL)
  eq(child.lua_get('_G.notes'), { "projects: alpha has no workspace 'nope'" })
end

T['M.pick()'] = new_set()

T['M.pick()']['lists every workspace of every project'] = function()
  setup_jj()
  child.lua([[
    _G.MiniPick = { start = function(o) _G.source = o.source end }
    _G.projects.pick()
  ]])
  eq(
    child.lua_get([[vim.tbl_map(
      function(i) return _G.projects.label(i.project, i.workspace) end,
      _G.source.items
    )]]),
    { 'alpha', 'alpha/one', 'alpha/two', 'beta', 'gamma', 'delta' }
  )
  child.lua('_G.source.choose(_G.source.items[2])')
  child.poke_eventloop()
  eq(connected(), { 'alpha/one' })
end

T['M.run()'] = new_set()

T['M.run()']['returns what the chunk returns in a workspace server'] = function()
  local root = setup_live()
  start_server(root, 'beta/feature')
  eq(
    child.lua_get(
      [[_G.projects.run('beta', 'feature', 'return vim.g.tag .. ...', { '!' })]]
    ),
    'beta/feature!'
  )
end

T['M.run()']['runs in process in its own server'] = function()
  local root = setup_live()
  child_listen_as(root, 'alpha')
  child.lua('_G.here = true')
  eq(child.lua_get([[_G.projects.run('alpha', nil, 'return _G.here')]]), true)
end

T['M.run()']['is nil for a stopped server or a chunk that errors'] = function()
  local root = setup_live()
  start_server(root, 'beta')
  eq(child.lua_get([[_G.projects.run('gamma', 'default', 'return 1')]]), vim.NIL)
  eq(child.lua_get([[_G.projects.run('beta', 'default', 'error("no")')]]), vim.NIL)
end

T['M.run()']['passes the result to on_done without waiting'] = function()
  local root = setup_live()
  child_listen_as(root, 'alpha')
  start_server(root, 'beta')
  child.lua([[
    _G.got = {}
    for _, name in ipairs({ 'alpha', 'beta', 'gamma' }) do
      _G.projects.run(name, 'default', 'return ...', { name }, function(r) _G.got[name] = r or false end)
    end
    -- nothing has answered yet, not even this nvim
    _G.early = vim.tbl_count(_G.got)
  ]])
  eq(child.lua_get('_G.early'), 0)
  eq(child.wait_for('vim.tbl_count(_G.got) == 3'), true)
  eq(child.lua_get('_G.got'), { alpha = 'alpha', beta = 'beta', gamma = false })
end

T['M.connect()'] = new_set()

T['M.connect()']['runs :connect for another server, nothing for this one'] = function()
  local root = setup_live()
  child_listen_as(root, 'alpha')
  start_server(root, 'beta')
  stub_cmd()
  child.lua([[_G.real_connect('alpha')]])
  eq(cmds(), {})
  child.lua([[_G.real_connect('beta')]])
  eq(cmds(), { 'connect ' .. vim.fn.fnameescape(addr_of('beta')) })
end

T['git'] = new_set()

--- Worktree folder names git knows about in `repo`, the main one as
--- `default`, sorted.
local git_worktrees = function(repo)
  local names = {}
  for line in vim.gsplit(helpers.git(repo, 'worktree', 'list', '--porcelain'), '\n') do
    local path = line:match('^worktree (.*)$')
    if path then
      names[#names + 1] = #names == 0 and 'default' or vim.fs.basename(path)
    end
  end
  table.sort(names)
  return names
end

T['git']['vcs() is git for a git repo, nil for a plain folder'] = function()
  setup_git()
  eq(child.lua_get([[_G.projects.vcs('alpha')]]), 'git')
  eq(child.lua_get([[_G.projects.vcs('beta')]]), vim.NIL)
end

T['git']['vcs() runs no program, and needs the program installed'] = function()
  setup_git()
  child.lua([[
    _G.ran = 0
    local system = vim.system
    vim.system = function(...)
      _G.ran = _G.ran + 1
      return system(...)
    end
  ]])
  eq(child.lua_get([[_G.projects.vcs('alpha')]]), 'git')
  eq(child.lua_get('_G.ran'), 0)
  child.lua('vim.env.PATH = ""')
  eq(child.lua_get([[_G.projects.vcs('alpha')]]), vim.NIL)
end

T['git']['listing every project asks every repo before waiting on any'] = function()
  local root = setup_git()
  local other = helpers.new_git_repo({ ['b.txt'] = { 'b' } })
  table.insert(temp_roots, other)
  local spec = vim.json.decode(vim.fn.readfile(root .. '/projects.json')[1])
  spec[2].path = other
  vim.fn.writefile({ vim.json.encode(spec) }, root .. '/projects.json')
  child.lua([[
    _G.events = {}
    local system = vim.system
    vim.system = function(...)
      table.insert(_G.events, 'start')
      local proc = system(...)
      local wait = proc.wait
      proc.wait = function(self, ...)
        table.insert(_G.events, 'wait')
        return wait(self, ...)
      end
      return proc
    end
  ]])
  local all = child.lua_get('_G.projects.H.all_workspaces()')
  eq(#all.alpha, 3)
  eq(#all.beta, 1)
  eq(child.lua_get('_G.events'), { 'start', 'start', 'wait', 'wait' })
end

T['git']['workspaces() lists the worktrees, default first'] = function()
  local root, repo = setup_git()
  -- git reports resolved paths, and the temp dir may sit under a symlink
  root = vim.uv.fs_realpath(root)
  local got = child.lua_get([[vim.tbl_map(function(w)
    return { name = w.name, path = w.path, label = w.label, project = w.project }
  end, _G.projects.workspaces('alpha'))]])
  eq(got, {
    { name = 'default', path = repo, label = 'alpha', project = 'alpha' },
    {
      name = 'one',
      path = root .. '/workspaces/alpha/one',
      label = 'alpha/one',
      project = 'alpha',
    },
    {
      name = 'two',
      path = root .. '/workspaces/alpha/two',
      label = 'alpha/two',
      project = 'alpha',
    },
  })
  -- no server is running, so none has an address
  eq(child.lua_get([[_G.projects.workspaces('alpha')[2].addr]]), vim.NIL)
end

T['git']['add_workspace() makes a worktree on a new branch'] = function()
  local root, repo = setup_git()
  local path = root .. '/workspaces/alpha/fix the bug'
  eq(child.lua_get([[_G.projects.add_workspace('alpha', 'fix the bug')]]), path)
  eq(git_worktrees(repo), { 'default', 'fix the bug', 'one', 'two' })
  eq(vim.trim(helpers.git(path, 'branch', '--show-current')), 'fix-the-bug')
  eq(vim.fn.filereadable(path .. '/a.txt'), 1)
end

T['git']['add_workspace() checks out a branch that exists'] = function()
  local root, repo = setup_git()
  helpers.git(repo, 'branch', 'feature')
  local path = root .. '/workspaces/alpha/feature'
  eq(child.lua_get([[_G.projects.add_workspace('alpha', 'feature')]]), path)
  eq(vim.trim(helpers.git(path, 'branch', '--show-current')), 'feature')
end

T['git']['remove_workspace() removes the worktree and keeps the branch'] = function()
  local root, repo = setup_git()
  eq(child.lua_get([[_G.projects.remove_workspace('alpha', 'one')]]), true)
  eq(git_worktrees(repo), { 'default', 'two' })
  eq(vim.fn.isdirectory(root .. '/workspaces/alpha/one'), 0)
  eq(vim.trim(helpers.git(repo, 'branch', '--list', 'one')), 'one')
end

T['git']['remove_workspace() refuses a worktree with changes'] = function()
  local root, repo = setup_git()
  vim.fn.writefile({ 'new' }, root .. '/workspaces/alpha/one/b.txt')
  eq(child.lua_get([[_G.projects.remove_workspace('alpha', 'one')]]), vim.NIL)
  eq(git_worktrees(repo), { 'default', 'one', 'two' })
  eq(child.lua_get('_G.notes'), {
    "projects: can't remove alpha/one: it has uncommitted changes. Commit or stash them first",
  })
end

T['git']['remove_workspace() prunes a worktree whose folder is gone'] = function()
  local root, repo = setup_git()
  vim.fn.delete(root .. '/workspaces/alpha/one', 'rf')
  eq(child.lua_get([[_G.projects.remove_workspace('alpha', 'one')]]), true)
  eq(git_worktrees(repo), { 'default', 'two' })
  eq(child.lua_get('_G.notes'), {})
end

T['git']['current() finds the workspace in a git repo'] = function()
  local root, repo = setup_git()
  child.fn.chdir(repo)
  eq(current('workspace'), 'default')
  child.fn.chdir(root .. '/workspaces/alpha/two')
  eq(current('workspace'), 'two')
end

T['git']['a colocated jj repo uses jj'] = function()
  helpers.skip_if_no_jj()
  local _, repo = setup_git()
  helpers.jj(repo, 'git', 'init', '--colocate')
  eq(child.lua_get([[_G.projects.vcs('alpha')]]), 'jj')
end

T['commands'] = new_set()

T['commands']['PlexProjectRemove drops a project'] = function()
  setup_ws({})
  child.lua(
    '_G.notes = {}; vim.notify = function(msg) table.insert(_G.notes, msg) end'
  )
  child.cmd('PlexProjectRemove beta')
  eq(names(), { 'alpha', 'gamma', 'delta' })
  eq(child.lua_get('_G.notes'), { "projects: removed 'beta'" })
end

T['commands']['PlexProjectAddWorkspace creates a workspace by label'] = function()
  local root, repo = setup_git()
  child.cmd('PlexProjectAddWorkspace alpha/three')
  eq(git_worktrees(repo), { 'default', 'one', 'three', 'two' })
  eq(vim.fn.isdirectory(root .. '/workspaces/alpha/three'), 1)
  eq(connected(), {})
  eq(child.lua_get('_G.notes'), { 'projects: created alpha/three' })
end

T['commands']['PlexProjectAddWorkspace! connects to it'] = function()
  setup_git()
  child.cmd('PlexProjectAddWorkspace! alpha/three')
  eq(connected(), { 'alpha/three' })
end

T['commands']['PlexProjectAddWorkspace takes a bare name in the current project'] = function()
  local _, repo = setup_git()
  child.fn.chdir(repo)
  child.cmd('PlexProjectAddWorkspace three')
  eq(git_worktrees(repo), { 'default', 'one', 'three', 'two' })
end

T['commands']['PlexProjectAddWorkspace refuses a bare name outside any project'] = function()
  local root, repo = setup_git()
  child.fn.chdir(root .. '/elsewhere')
  child.cmd('PlexProjectAddWorkspace three')
  eq(git_worktrees(repo), { 'default', 'one', 'two' })
  eq(
    child.lua_get('_G.notes'),
    { "projects: this nvim is in no project: name the workspace '<project>/three'" }
  )
end

T['commands']['PlexProjectRemoveWorkspace deletes a workspace'] = function()
  local root, repo = setup_git()
  child.cmd('PlexProjectRemoveWorkspace alpha/one')
  eq(git_worktrees(repo), { 'default', 'two' })
  eq(vim.fn.isdirectory(root .. '/workspaces/alpha/one'), 0)
  eq(child.lua_get('_G.notes'), { 'projects: removed alpha/one' })
end

T['commands']['complete workspaces'] = function()
  setup_git()
  local complete = function(cmd) return child.fn.getcompletion(cmd .. ' ', 'cmdline') end
  eq(complete('PlexProjectRemoveWorkspace'), { 'alpha/one', 'alpha/two' })
  eq(complete('PlexProjectAddWorkspace')[1], 'alpha/')
  eq(
    complete('PlexProjectVcs'),
    { 'alpha', 'alpha/one', 'alpha/two', 'beta', 'gamma', 'delta' }
  )
end

T['commands']['PlexProjectVcs defaults to the current workspace'] = function()
  local root = setup_git()
  child.fn.chdir(root .. '/workspaces/alpha/two')
  child.lua(
    '_G.opened = {}; _G.projects.open_vcs_ui = function(n, w) table.insert(_G.opened, { n, w }) end'
  )
  child.cmd('PlexProjectVcs')
  child.cmd('PlexProjectVcs alpha/one')
  eq(child.lua_get('_G.opened'), { { 'alpha', 'two' }, { 'alpha', 'one' } })
end

return T
