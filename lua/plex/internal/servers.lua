-- The nvim servers of 'plex.projects': one headless nvim per workspace. Starts,
-- finds, asks and stops them. Knows servers, not projects. Internal: no setup,
-- no global, no docs of its own.
--
-- A server listens at nvim's own default address (a named pipe on Windows, a
-- socket in nvim's private run folder elsewhere), so it works the same on
-- every platform and only this user can reach it. Each server writes that
-- address to a record, `<dir>/<project>/<workspace>.json`, as it starts and
-- deletes it as it quits. Finding a server means reading its record.
--
-- `Servers.new(dir, notify)` gives a pool for one `dir`. `pool.stop()` refuses
-- to discard unsaved changes unless forced, so no caller can forget to.
local rpc = require('plex.internal.rpc')

local Servers = {}
local H = {}

--- How long `pool.start()` waits for a new server to record its address.
Servers.start_timeout_ms = 5000

--- Ex command for `nvim --cmd` that makes that nvim record its own address at
--- `record`, and delete the record when it quits. Self-contained, as it runs
--- before any plugin is on 'runtimepath'. One line, so it survives being
--- passed as a command-line argument on every platform.
---@param record string
---@return string
Servers.register_cmd = function(record)
  local code = H.code_register:gsub('%s*\n%s*', ' ')
  return 'lua ' .. code .. ('(%q)'):format(record)
end

--- Ex command for `nvim --cmd` that gives a Windows nvim with no console a
--- console that has no window. A server starts detached, which on Windows
--- leaves it with no console, so each console program it ran (`rg`, `git`,
--- `jj`) opened a console window of its own that flashed on screen. Those
--- programs now share the hidden one. Does nothing in an nvim that has a
--- console already, or on Windows older than 11 24H2, which lacks the call.
---@return string
Servers.console_cmd = function()
  local code = H.code_console:gsub('%s*\n%s*', ' ')
  return 'lua ' .. code
end

--- Makes this nvim the server of record `record`, as `Servers.register_cmd()`
--- does for a new one. For tests, and for an nvim started by hand.
---@param record string
Servers.register = function(record) vim.cmd(Servers.register_cmd(record)) end

--- A pool of the servers recorded in `dir`. `notify(msg, level)` is told why a
--- server did not start, as a caller has nothing to say it with.
---@param dir string
---@param notify fun(msg: string, level: string?)
---@return plex.ServerPool
Servers.new = function(dir, notify)
  ---@class plex.ServerPool
  local pool = { dir = dir }
  local root = vim.fs.normalize(dir)

  --- Path of the record of workspace `ws` (default `default`) of project
  --- `name`, whether it exists or not.
  pool.record = function(name, ws)
    return root .. '/' .. name .. '/' .. (ws or 'default') .. '.json'
  end

  --- Address of the server of workspace `ws` of project `name` as its record
  --- gives it, or nil when it has none. The server may since have died: see
  --- `pool.probe()`.
  ---@param name string
  ---@param ws string?
  ---@return string?
  pool.addr = function(name, ws) return (H.read(pool.record(name, ws)) or {}).addr end

  --- True when a server answers at `addr`. False for nil.
  ---@param addr string?
  pool.probe = function(addr)
    if type(addr) ~= 'string' or addr == '' then return false end
    local ok, chan = pcall(vim.fn.sockconnect, 'pipe', addr, { rpc = true })
    if not ok or chan == 0 then return false end
    pcall(vim.fn.chanclose, chan)
    return true
  end

  --- Workspaces of project `name` whose server is running, `default` first,
  --- then by name. A record whose server no longer answers is deleted. With
  --- `probe = false`, every workspace with a recorded address, unchecked.
  ---@param name string
  ---@param probe boolean?
  ---@return string[]
  pool.running = function(name, probe)
    local sub = root .. '/' .. name
    local out = {}
    for _, f in ipairs(vim.fn.isdirectory(sub) == 1 and vim.fn.readdir(sub) or {}) do
      local ws = f:match('^(.+)%.json$')
      local rec = ws and H.read(sub .. '/' .. f)
      if rec and rec.addr then
        if probe == false or pool.probe(rec.addr) then
          out[#out + 1] = ws
        else
          H.forget(sub .. '/' .. f, rec)
        end
      end
    end
    table.sort(out, function(a, b)
      if a == 'default' or b == 'default' then return a == 'default' and b ~= a end
      return a < b
    end)
    return out
  end

  --- Project and workspace this process serves, by the record it wrote, or
  --- nil when it serves none in `dir`.
  ---@return string? project
  ---@return string? workspace
  pool.serving = function()
    local rec = vim.g.plex_record
    if type(rec) ~= 'string' then return end
    rec = vim.fs.normalize(rec)
    if not vim.startswith(rec, root .. '/') then return end
    return rec:sub(#root + 2):match('^([^/]+)/([^/]+)%.json$')
  end

  --- Starts a headless server for workspace `ws` of project `name` with its
  --- cwd at `path`, and waits for it to answer. Its address, or nil when it
  --- did not come up. A server another nvim is starting at the same time is
  --- waited for rather than started twice; one already running is returned.
  ---@param name string
  ---@param ws string
  ---@param path string
  ---@return string?
  pool.start = function(name, ws, path)
    local record = pool.record(name, ws)
    vim.fn.mkdir(vim.fs.dirname(record), 'p')
    local claimed = H.claim(record)
    if not claimed then
      local rec = H.read(record)
      if rec and rec.addr and pool.probe(rec.addr) then return rec.addr end
      -- a dead server's record, or a start that never finished
      if (rec and rec.addr) or not H.starting(record) then
        H.forget(record, rec)
        claimed = H.claim(record)
      end
    end

    if claimed then
      -- progpath, not 'nvim': run the same nvim binary as this one
      local args = {
        vim.v.progpath ~= '' and vim.v.progpath or 'nvim',
        '--headless',
        '--cmd',
        Servers.register_cmd(record),
        '--cmd',
        'cd ' .. vim.fn.fnameescape(path),
        -- A headless server has no terminal to ask for its background color,
        -- so it would default to dark. Copy this one's, which came from the
        -- terminal.
        '--cmd',
        'set background=' .. vim.o.background,
      }
      if vim.fn.has('win32') == 1 then
        vim.list_extend(args, { '--cmd', Servers.console_cmd() })
      end
      vim.fn.jobstart(args, {
        detach = true,
        -- an inherited listen address would replace nvim's default one
        env = { NVIM_LISTEN_ADDRESS = '' },
      })
    end

    local addr
    local up = vim.wait(Servers.start_timeout_ms, function()
      addr = pool.addr(name, ws)
      return pool.probe(addr)
    end, 50)
    if up then return addr end
    if claimed then H.forget(record, H.read(record)) end
    local fix = ('run `nvim --headless` in %s to see why'):format(path)
    notify(('the server did not start in time: %s'):format(fix), 'ERROR')
  end

  --- Stops the servers at `addrs`. Stops none while one has buffers with
  --- unsaved changes, unless `force`: returns nil and why instead. A server
  --- that doesn't answer has none, so a hung one can still be stopped.
  ---@param addrs string[]
  ---@param force boolean? discard unsaved changes
  ---@return true|nil
  ---@return string? why not, when refused
  pool.stop = function(addrs, force)
    if not force then
      local names = {}
      for _, addr in ipairs(addrs) do
        vim.list_extend(names, pool.run(addr, H.code_unsaved) or {})
      end
      if #names > 0 then
        local why = 'unsaved changes in %s. Save them, or force it with !'
        return nil, why:format(table.concat(names, ', '))
      end
    end
    for _, addr in ipairs(addrs) do
      H.quit(addr, pool.probe)
    end
    return true
  end

  --- Runs Lua chunk `code` in the server at `addr`, as |rpc.run()| does, or
  --- in process when `addr` is this nvim. Nil without asking when `addr` is
  --- nil, as for a server that is not running.
  pool.run = function(addr, code, args, on_done)
    if addr == nil then
      if on_done then vim.schedule(function() on_done(nil) end) end
      return
    end
    return rpc.run(addr, code, args, on_done)
  end

  return pool
end

-- Helpers --------------------------------------------------------------------

-- Run in a new server by `--cmd`, called with its record's path. Writes
-- `{ addr, pid }` there through a temporary file renamed into place, so no
-- reader sees half of it, and deletes it on the way out unless another server
-- has replaced it since. `vim.g.plex_record` tells the server which it is.
-- Written to be joined into one line: no comments, no `|`.
H.code_register = [[
  (function(record)
    local addr = vim.v.servername
    if addr == '' then return end
    vim.g.plex_record = record
    local tmp = record .. '.' .. vim.fn.getpid() .. '.tmp'
    local text = vim.json.encode({ addr = addr, pid = vim.fn.getpid() })
    if vim.fn.writefile({ text }, tmp) ~= 0 then return end
    if not vim.uv.fs_rename(tmp, record) then os.remove(tmp) return end
    vim.api.nvim_create_autocmd('VimLeavePre', {
      callback = function()
        local ok, lines = pcall(vim.fn.readfile, record)
        local ok2, rec = pcall(vim.json.decode, ok and table.concat(lines) or '')
        if ok2 and type(rec) == 'table' and rec.addr == addr then os.remove(record) end
      end,
    })
  end)
]]

-- Run in a new Windows server by `--cmd`. AllocConsoleWithOptions with mode 2
-- (ALLOC_CONSOLE_MODE_NO_WINDOW) makes a console with no window, and leaves
-- one that is already attached alone. The cdef is in a pcall because running
-- this twice would define the struct twice, and the call is in one because
-- kernel32 has no such function before Windows 11 24H2.
-- Written to be joined into one line: no comments, no `|`.
H.code_console = [[
  (function()
    local ffi = require('ffi')
    pcall(ffi.cdef, [=[
      typedef struct { int mode; int useShowWindow; unsigned short showWindow; } plex_alloc_console_options;
      long AllocConsoleWithOptions(plex_alloc_console_options *options, int *result);
    ]=])
    local options = ffi.new('plex_alloc_console_options', { mode = 2 })
    pcall(function() ffi.C.AllocConsoleWithOptions(options, ffi.new('int[1]')) end)
  end)()
]]

-- The record at `path` as a table, or nil when there is none. A claim (see
-- `H.claim()`), or a record that can't be parsed, reads as `{}`.
H.read = function(path)
  local fd = vim.uv.fs_open(path, 'r', 0)
  if not fd then return end
  local stat = vim.uv.fs_fstat(fd)
  local data = stat and vim.uv.fs_read(fd, stat.size, 0)
  vim.uv.fs_close(fd)
  local ok, rec = pcall(vim.json.decode, data or '')
  if ok and type(rec) == 'table' then return rec end
  return {}
end

-- Creates the record at `path` empty, as a claim to start its server. Fails
-- when it exists, even when another nvim creates it at the same moment.
H.claim = function(path)
  local fd = vim.uv.fs_open(path, 'wx', tonumber('600', 8))
  if not fd then return false end
  vim.uv.fs_write(fd, '{}', 0)
  vim.uv.fs_close(fd)
  return true
end

-- True when the record at `path` is young enough that its server may still be
-- starting
H.starting = function(path)
  local stat = vim.uv.fs_stat(path)
  if not stat then return false end
  return (os.time() - stat.mtime.sec) * 1000 < Servers.start_timeout_ms
end

-- Deletes the record at `path`, unless it changed since it read as `rec`: a
-- server may have just written its own over a dead one's
H.forget = function(path, rec)
  local now = H.read(path)
  if now and vim.deep_equal(now, rec or {}) then os.remove(path) end
end

-- Names of the buffers with unsaved changes, which stopping the server with
-- `qa!` would lose
H.code_unsaved = [[
  local out = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[b].modified and vim.bo[b].buftype == '' then
      local name = vim.api.nvim_buf_get_name(b)
      out[#out + 1] = name == '' and '[No Name]' or vim.fn.fnamemodify(name, ':~:.')
    end
  end
  return out
]]

-- Stops the server at `addr` with `qa!`, which discards unsaved changes, and
-- waits up to a second for `probe` to find it gone. The server deletes its own
-- record as it quits.
H.quit = function(addr, probe)
  local ok, chan = pcall(vim.fn.sockconnect, 'pipe', addr, { rpc = true })
  if not ok or chan == 0 then return end
  pcall(vim.rpcnotify, chan, 'nvim_command', 'qa!')
  -- Closed only once the server is gone: on Windows, closing a named pipe
  -- right away drops the `qa!` that is still waiting to be written
  vim.wait(1000, function() return not probe(addr) end, 50)
  pcall(vim.fn.chanclose, chan)
end

return Servers
