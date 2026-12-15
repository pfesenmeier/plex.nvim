-- 'plex.internal.servers' on its own: a pool of servers recorded in one
-- folder, starting each once, and stopping that never loses unsaved changes
-- unasked. 'tests/test_projects.lua' covers the same through 'plex.projects'.
local helpers = dofile('tests/helpers.lua')

local child = helpers.new_child_neovim()
local eq = helpers.expect.equality
local new_set = MiniTest.new_set

local temp = {}

--- A pool in a new folder, as `_G.pool`; notifications go to `_G.notes`.
--- `_G.spawned` counts the servers it starts.
--- @return string root, string server_dir
local new_pool = function()
  local root = helpers.new_temp_dir()
  table.insert(temp, root)
  child.lua(
    [[
    _G.notes, _G.spawned = {}, 0
    local jobstart = vim.fn.jobstart
    vim.fn.jobstart = function(...)
      _G.spawned = _G.spawned + 1
      return jobstart(...)
    end
    _G.pool = require('plex.internal.servers').new(..., function(msg)
      table.insert(_G.notes, msg)
    end)
  ]],
    { root .. '/servers' }
  )
  return root, root .. '/servers'
end

--- Starts the server of `name`/`ws` in `root` through the pool, and returns
--- its address
local start = function(root, name, ws)
  local addr = child.lua_get('_G.pool.start(...)', { name, ws or 'default', root })
  eq(type(addr), 'string')
  return addr
end

local read = function(path)
  return vim.json.decode(table.concat(vim.fn.readfile(path)))
end

local T = new_set({
  hooks = {
    pre_case = child.setup,
    post_case = function()
      child.lua([[
        if _G.pool then
          for _, name in ipairs({ 'alpha', 'beta' }) do
            local addrs = vim.tbl_map(function(ws) return _G.pool.addr(name, ws) end, _G.pool.running(name))
            -- not the child itself, when a case made it a server
            addrs = vim.tbl_filter(function(a) return a ~= vim.v.servername end, addrs)
            _G.pool.stop(addrs, true)
          end
        end
      ]])
      for _, dir in ipairs(temp) do
        vim.fn.delete(dir, 'rf')
      end
      temp = {}
    end,
    post_once = child.stop,
  },
})

T['record()'] = function()
  local _, dir = new_pool()
  dir = vim.fs.normalize(dir)
  eq(child.lua_get([[_G.pool.record('alpha', 'one')]]), dir .. '/alpha/one.json')
  eq(child.lua_get([[_G.pool.record('alpha')]]), dir .. '/alpha/default.json')
end

T['start()'] = new_set()

T['start()']['records the address nvim chose, and runs there'] = function()
  local root, dir = new_pool()
  local addr = start(root, 'alpha', 'one')
  eq(read(dir .. '/alpha/one.json').addr, addr)
  eq(child.lua_get([[_G.pool.addr('alpha', 'one')]]), addr)
  local cwd = child.lua_get('_G.pool.run(..., "return vim.fn.getcwd()")', { addr })
  eq(vim.fs.normalize(cwd), vim.fs.normalize(root))
end

T['start()']['gives programs the server runs no console window on Windows'] = function()
  if vim.fn.has('win32') == 0 then
    MiniTest.skip('only Windows gives a detached process no console')
  end
  local root = new_pool()
  local addr = start(root, 'alpha')
  -- an nvim the server runs, as it would run rg or git, says whether it got a console window
  local has_window = child.lua_get(
    [[_G.pool.run(..., "local probe = 'lua local ffi = require([=[ffi]=]) ffi.cdef([=[void* GetConsoleWindow(void);]=]) io.stdout:write(tostring(ffi.C.GetConsoleWindow() ~= nil))' return vim.system({ vim.v.progpath, '--clean', '--headless', '-c', probe, '-c', 'q' }):wait().stdout")]],
    { addr }
  )
  eq(has_window, 'false')
end

T['start()']['returns a running server rather than start another'] = function()
  local root = new_pool()
  local addr = start(root, 'alpha')
  eq(start(root, 'alpha'), addr)
  eq(child.lua_get('_G.spawned'), 1)
end

T['start()']['waits for a server another nvim is starting'] = function()
  local root, dir = new_pool()
  -- another nvim's claim, made just now
  vim.fn.writefile({ '{}' }, helpers.record_of(dir, 'alpha'))
  child.lua('require("plex.internal.servers").start_timeout_ms = 300')
  eq(child.lua_get([[_G.pool.start('alpha', 'default', ...)]], { root }), vim.NIL)
  eq(child.lua_get('_G.spawned'), 0)
  helpers.expect.match(child.lua_get('_G.notes[1]'), 'did not start in time')
end

T['start()']['replaces the record of a server that died'] = function()
  local root, dir = new_pool()
  local record = helpers.record_of(dir, 'alpha')
  vim.fn.writefile({ vim.json.encode({ addr = helpers.dead_addr() }) }, record)
  local addr = start(root, 'alpha')
  eq(read(record).addr, addr)
  eq(child.lua_get('_G.spawned'), 1)
end

T['start()']['replaces a claim that never became a server'] = function()
  local root, dir = new_pool()
  local record = helpers.record_of(dir, 'alpha')
  vim.fn.writefile({ '{}' }, record)
  local old = os.time() - 60
  vim.uv.fs_utime(record, old, old)
  local addr = start(root, 'alpha')
  eq(read(record).addr, addr)
end

T['running()'] = new_set()

T['running()']['lists answering servers, default first'] = function()
  local root = new_pool()
  start(root, 'alpha', 'zed')
  start(root, 'alpha', 'default')
  start(root, 'alpha', 'feature')
  start(root, 'beta')
  eq(child.lua_get([[_G.pool.running('alpha')]]), { 'default', 'feature', 'zed' })
end

T['running()']['deletes the record of a server that is gone'] = function()
  local _, dir = new_pool()
  local record = helpers.record_of(dir, 'alpha/gone')
  vim.fn.writefile({ vim.json.encode({ addr = helpers.dead_addr() }) }, record)
  eq(child.lua_get([[_G.pool.running('alpha', false)]]), { 'gone' })
  eq(child.lua_get([[_G.pool.running('alpha')]]), {})
  eq(vim.fn.filereadable(record), 0)
end

T['running()']['leaves out a claim, which has no address yet'] = function()
  local _, dir = new_pool()
  vim.fn.writefile({ '{}' }, helpers.record_of(dir, 'alpha/starting'))
  eq(child.lua_get([[_G.pool.running('alpha', false)]]), {})
end

T['serving()'] = new_set()

T['serving()']['names the workspace of the record this nvim wrote'] = function()
  local _, dir = new_pool()
  eq(child.lua_get('{ _G.pool.serving() }'), {})
  child.lua(
    [[require('plex.internal.servers').register(...)]],
    { helpers.record_of(dir, 'alpha/one') }
  )
  eq(child.lua_get('{ _G.pool.serving() }'), { 'alpha', 'one' })
  eq(read(dir .. '/alpha/one.json').addr, child.lua_get('vim.v.servername'))
end

T['a server deletes its record as it quits'] = function()
  local root, dir = new_pool()
  local addr = start(root, 'alpha')
  eq(child.lua_get('_G.pool.stop(...)', { { addr } }), true)
  eq(vim.fn.filereadable(dir .. '/alpha/default.json'), 0)
  eq(child.lua_get('_G.pool.probe(...)', { addr }), false)
end

T['run()'] = new_set()

T['run()']['asks nothing for a server that is not running'] = function()
  new_pool()
  eq(child.lua_get('_G.pool.run(nil, "return 1")'), vim.NIL)
end

T['stop()'] = new_set()

T['stop()']['refuses while a server has unsaved changes, unless forced'] = function()
  local root = new_pool()
  local one = start(root, 'alpha', 'one')
  local two = start(root, 'alpha', 'two')
  child.lua(
    [[_G.pool.run(..., "vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'x' })")]],
    { two }
  )

  local res = child.lua(
    'local ok, why = _G.pool.stop(...); return { ok = ok, why = why }',
    { { one, two } }
  )
  eq(res.ok, nil)
  helpers.expect.match(res.why, '^unsaved changes in %[No Name%]')
  -- none stopped, not even the clean one
  eq(child.lua_get([[_G.pool.running('alpha')]]), { 'one', 'two' })

  eq(child.lua_get('_G.pool.stop(...)', { { one, two }, true }), true)
  eq(child.lua_get([[_G.pool.running('alpha')]]), {})
end

return T
