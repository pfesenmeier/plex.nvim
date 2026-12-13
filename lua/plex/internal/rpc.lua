-- Running Lua in an nvim server by its address, shared by 'plex.projects' and
-- 'plex.agents'. Internal: no setup, no global, no docs of its own.
local Rpc = {}
local H = {}

--- How long a server has to answer.
Rpc.timeout_ms = 2000

--- True when `addr` is one of this nvim's own listen addresses.
---@param addr string
---@return boolean
Rpc.is_self = function(addr) return vim.tbl_contains(vim.fn.serverlist(), addr) end

--- Runs Lua chunk `code` in the server at `addr`, with `args` as `...`, and
--- returns its result. Runs it in process when `addr` is nil or this nvim. The
--- result is nil when the server is not running, does not answer within
--- `Rpc.timeout_ms`, or the chunk errors.
---
--- With `on_done`, returns at once and passes the result to it later, on the
--- main loop. Without, waits; the wait keeps the event loop running, so
--- requests from other servers are still answered meanwhile.
---@param addr string?
---@param code string
---@param args any[]?
---@param on_done fun(result: any)?
---@return any
Rpc.run = function(addr, code, args, on_done)
  args = args or {}
  if addr == nil or Rpc.is_self(addr) then
    local ok, res = pcall(assert(loadstring(code)), unpack(args))
    if not ok then res = nil end
    if not on_done then return res end
    return vim.schedule(function() on_done(res) end)
  end
  if on_done then return H.lua_async(addr, code, args, on_done) end
  local done, res = false, nil
  H.lua_async(addr, code, args, function(r)
    done, res = true, r
  end)
  vim.wait(Rpc.timeout_ms + 500, function() return done end, 10)
  return res
end

--- Moves the UI to the server at `addr` with `:connect`. Does nothing when
--- `addr` is nil or this nvim.
---@param addr string?
---@param stop_current boolean? use `:connect!`, stopping the server left behind
Rpc.connect = function(addr, stop_current)
  if addr == nil or Rpc.is_self(addr) then return end
  vim.cmd((stop_current and 'connect! ' or 'connect ') .. vim.fn.fnameescape(addr))
end

-- Runs a Lua chunk in the server at `addr` without blocking, and calls
-- `on_done(result)` once, on the main loop. The result is nil when the server
-- is unreachable, too slow, or the chunk errors.
--
-- Not `vim.rpcrequest`: it has no timeout and handles nothing else while it
-- waits. Two servers that call each other at the same moment then wait on
-- each other forever, and every nvim that polls either one freezes too. This
-- sends the msgpack-rpc request over a plain pipe and gives up after
-- `Rpc.timeout_ms`.
H.lua_async = function(addr, code, args, on_done)
  -- Not checked to exist first: a Windows named pipe is no file. A missing
  -- address fails the connect below just as fast.
  local pipe = vim.uv.new_pipe(false)
  if not pipe then
    return vim.schedule(function() on_done(nil) end)
  end
  local timer = assert(vim.uv.new_timer())

  local buf, finished = '', false
  local finish = function(reply)
    if finished then return end
    finished = true
    if not pipe:is_closing() then pipe:close() end
    if not timer:is_closing() then timer:close() end
    -- reply is { 1, msgid, error, result }
    local res
    if type(reply) == 'table' and reply[3] == vim.NIL and reply[4] ~= vim.NIL then
      res = reply[4]
    end
    vim.schedule(function() on_done(res) end)
  end

  timer:start(Rpc.timeout_ms, 0, function() finish(nil) end)
  pipe:connect(addr, function(cerr)
    if cerr then return finish(nil) end
    pipe:write(vim.mpack.encode({ 0, 1, 'nvim_exec_lua', { code, args or {} } }))
    pipe:read_start(function(rerr, chunk)
      if rerr or not chunk then return finish(nil) end
      buf = buf .. chunk
      -- a reply split across reads fails to decode until the rest arrives
      local ok, msg = pcall(vim.mpack.decode, buf)
      if ok then finish(msg) end
    end)
  end)
end

return Rpc
