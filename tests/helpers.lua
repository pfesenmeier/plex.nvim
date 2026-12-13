-- Shared test helpers, trimmed from 'mini.nvim/tests/helpers.lua'.
-- Loaded with `dofile('tests/helpers.lua')`, so tests must run from the repo root.
local Helpers = {}

Helpers.expect = vim.deepcopy(MiniTest.expect)

Helpers.expect.match = MiniTest.new_expectation(
  'string matching',
  function(str, pattern) return str:find(pattern) ~= nil end,
  function(str, pattern)
    local fmt = 'Pattern: %s\nObserved string: %s'
    return string.format(fmt, vim.inspect(pattern), str)
  end
)

Helpers.expect.contains = MiniTest.new_expectation(
  'array containing element',
  function(arr, x) return vim.tbl_contains(arr, x) end,
  function(arr, x)
    local fmt = 'Element: %s\nObserved array: %s'
    return string.format(fmt, vim.inspect(x), vim.inspect(arr))
  end
)

Helpers.new_child_neovim = function()
  local child = MiniTest.new_child_neovim()

  child.setup = function()
    child.restart({ '-u', 'scripts/minimal_init.lua' })
    child.bo.readonly = false
    -- Servers the child starts run without `--clean`, as for real. Point them
    -- at a config folder that doesn't exist, so the user's own config stays
    -- out of the tests.
    child.lua([[vim.env.NVIM_APPNAME = 'plex-tests-no-config']])
  end

  child.set_lines = function(arr, start, finish)
    if type(arr) == 'string' then arr = vim.split(arr, '\n') end
    child.api.nvim_buf_set_lines(0, start or 0, finish or -1, false, arr)
  end

  child.get_lines = function(start, finish)
    return child.api.nvim_buf_get_lines(0, start or 0, finish or -1, false)
  end

  -- Poke child's event loop to make it up to date
  child.poke_eventloop = function() child.api.nvim_eval('1') end

  --- Block until `lua_expr` evaluates truthy in the child.
  --- Reference text arrives from a `vim.system` callback and hunks are computed
  --- on a *later* scheduled pass, so waiting on the observable beats sleeping.
  --- @param lua_expr string
  --- @param timeout number?
  --- @return boolean
  child.wait_for = function(lua_expr, timeout)
    local deadline = vim.uv.now() + (timeout or Helpers.get_time_const(5000))
    while vim.uv.now() < deadline do
      local truthy = child.lua_get('(' .. lua_expr .. ') and true or false')
      if truthy == true then return true end
      vim.uv.sleep(20)
      vim.uv.update_time()
    end
    return false
  end

  return child
end

Helpers.is_ci = function() return os.getenv('CI') ~= nil end

Helpers.get_time_const = function(delay) return (Helpers.is_ci() and 2 or 1) * delay end

--- Creates a temp dir and returns its symlink-free path.
--- On macOS `tempname()` sits under the `/var -> /private/var` symlink, while
--- buffer names, `getcwd()` and `jj root` all report the resolved path.
--- @return string
Helpers.new_temp_dir = function()
  -- Under /tmp, not `tempname()`: on macOS that is deep in /var/folders, and
  -- a server socket under it would pass the 104-byte cap on socket paths.
  local root = vim.fn.isdirectory('/tmp') == 1
    and vim.uv.fs_mkdtemp('/tmp/plex-XXXXXX')
  if not root then
    root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
  end
  return vim.uv.fs_realpath(root)
end

Helpers.skip_if_no_jj = function()
  if vim.fn.executable('jj') == 0 then MiniTest.skip('`jj` executable not found') end
end

--- Creates a throwaway jj repo whose `@-` holds `files` and whose `@` is empty.
--- A jj repo cannot be committed as a fixture inside this repo's own jj repo,
--- so integration cases build one per case and delete it afterwards.
--- @param files table<string, string[]> repo-relative path -> lines
--- @return string root
Helpers.new_jj_repo = function(files)
  local root = Helpers.new_temp_dir()

  local jj = function(...)
    local opts = { cwd = root, text = true }
    local out = vim.system({ 'jj', '--no-pager', ... }, opts):wait()
    if out.code ~= 0 then
      error(('jj %s: %s'):format(table.concat({ ... }, ' '), out.stderr))
    end
    return out.stdout
  end

  jj('git', 'init')
  for path, lines in pairs(files) do
    vim.fn.mkdir(vim.fs.dirname(root .. '/' .. path), 'p')
    vim.fn.writefile(lines, root .. '/' .. path)
  end
  jj('describe', '-m', 'base')
  jj('new')

  return root
end

--- Runs `jj` in `root` and returns stdout.
--- @param root string
--- @return string
Helpers.jj = function(root, ...)
  local opts = { cwd = root, text = true }
  local out = vim.system({ 'jj', '--no-pager', ... }, opts):wait()
  if out.code ~= 0 then
    error(('jj %s: %s'):format(table.concat({ ... }, ' '), out.stderr))
  end
  return out.stdout
end

Helpers.skip_if_no_git = function()
  if vim.fn.executable('git') == 0 then
    MiniTest.skip('`git` executable not found')
  end
end

--- Runs `git` in `root` and returns stdout. Commits under a fixed identity,
--- so it works without a git config.
--- @param root string
--- @return string
Helpers.git = function(root, ...)
  local cmd =
    { 'git', '-c', 'user.name=plex', '-c', 'user.email=plex@example.com', ... }
  local out = vim.system(cmd, { cwd = root, text = true }):wait()
  if out.code ~= 0 then
    error(('git %s: %s'):format(table.concat({ ... }, ' '), out.stderr))
  end
  return out.stdout
end

--- Creates a throwaway git repo on branch `main` with one commit holding
--- `files`.
--- @param files table<string, string[]> repo-relative path -> lines
--- @return string root
Helpers.new_git_repo = function(files)
  local root = Helpers.new_temp_dir()
  Helpers.git(root, 'init', '--quiet', '--initial-branch=main')
  for path, lines in pairs(files) do
    vim.fn.mkdir(vim.fs.dirname(root .. '/' .. path), 'p')
    vim.fn.writefile(lines, root .. '/' .. path)
  end
  Helpers.git(root, 'add', '.')
  Helpers.git(root, 'commit', '--quiet', '-m', 'base')
  return root
end

--- Project and workspace of a server label, 'beta' or 'beta/feature'.
--- @param label string
--- @return string name, string ws
Helpers.split_label = function(label)
  local name, ws = label:match('^([^/]+)/(.+)$')
  return name or label, ws or 'default'
end

--- Record of the server labelled `label` in `server_dir`, with its folder
--- created.
--- @param server_dir string
--- @param label string
--- @return string
Helpers.record_of = function(server_dir, label)
  local name, ws = Helpers.split_label(label)
  vim.fn.mkdir(server_dir .. '/' .. name, 'p')
  return server_dir .. '/' .. name .. '/' .. ws .. '.json'
end

--- An address no server listens at, in this platform's form.
--- @return string
Helpers.dead_addr = function()
  if vim.fn.has('win32') == 1 then
    return '//./pipe/plex-test-dead-' .. vim.fn.getpid()
  end
  return vim.fn.tempname() .. '.sock'
end

--- Starts a real headless nvim as the server labelled `label`, recorded in
--- `server_dir` the way 'plex.projects' starts one, and waits until it
--- answers.
--- @param server_dir string
--- @param label string
--- @return { job: integer, chan: integer, addr: string }
Helpers.start_server = function(server_dir, label)
  local record = Helpers.record_of(server_dir, label)
  local register = require('plex.internal.servers').register_cmd(record)
  local job = vim.fn.jobstart({ 'nvim', '--clean', '--headless', '--cmd', register })
  local addr, chan
  local up = vim.wait(5000, function()
    local ok, rec = pcall(
      function() return vim.json.decode(table.concat(vim.fn.readfile(record))) end
    )
    addr = ok and type(rec) == 'table' and rec.addr or nil
    if not addr then return false end
    local cok, c = pcall(vim.fn.sockconnect, 'pipe', addr, { rpc = true })
    if cok and c ~= 0 then chan = c end
    return chan ~= nil
  end, 20)
  assert(up, 'server did not start: ' .. label)
  return { job = job, chan = chan, addr = addr }
end

--- Stops a server `Helpers.start_server()` started.
--- @param s { job: integer, chan: integer }
Helpers.stop_server = function(s)
  pcall(vim.rpcnotify, s.chan, 'nvim_command', 'qa!')
  -- on Windows a pipe closed at once drops the `qa!` not yet written
  vim.fn.jobwait({ s.job }, 1000)
  pcall(vim.fn.chanclose, s.chan)
  pcall(vim.fn.jobstop, s.job)
end

--- Short change id of `revset`, used to prove `--keep-emptied` works.
--- @param root string
--- @param revset string
--- @return string
Helpers.change_id = function(root, revset)
  local t = 'change_id.short()'
  return vim.trim(Helpers.jj(root, 'log', '--no-graph', '-r', revset, '-T', t))
end

return Helpers
