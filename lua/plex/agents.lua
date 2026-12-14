--- *plex.agents* Start, list and stop agents in any nvim server
---
--- MIT License Copyright (c) 2026 Paul Fesenmeier
---
--- ==============================================================================
---
--- Features:
---
--- - Starts an agent in a new terminal of this nvim or of any other nvim
---   server, without changing what that server shows. The agent is whatever
---   `agent_cmd` runs.
---
--- - Lists the agents in every server it knows of, with the state each
---   reports through OSC 7501 (see |PlexTerm-protocol|). Every server is asked
---   at once, and, for polling, without blocking.
---
--- - Shows an agent's terminal and moves the UI to its server. Stops an agent
---   by deleting its terminal.
---
--- |plex.explorer| is built on this.
---
--- # Concepts ~
---
--- - Server: an nvim listening at an address (see |--listen|), given as a
---   table `{ addr = ..., label = ... }`. `servers` of |PlexAgents.config|
---   says which ones to look in: those of |plex.projects| when it is set up,
---   else this nvim alone.
--- - Agent: a terminal buffer in a server that reports a status through
---   |plex.term|, or reported one before, or that |PlexAgents.add()| started
---   and is still running. Runs of the nvim-run skill report a status too, but
---   are no agents.
--- - One kind of agent at a time: every agent is started with `agent_cmd`. Any
---   program works, and one that reports through OSC 7501 shows a state.
---
--- # Dependencies ~
---
--- None. It uses, when they are set up:
--- - |plex.projects|, for a server per workspace: its running servers are the
---   ones listed. Starting a workspace's server is up to it, see
---   |PlexProjects.ensure()|.
--- - |plex.term| in each server, for agent states. Without it only the agents
---   |PlexAgents.add()| started are listed, with no state.
--- - Claude Code 2.1.326 or later, for the states of Claude Code agents.
---   Earlier versions are listed with no state.
---
--- # Setup ~
---
--- This module works without setup, with the default `config`. Call
--- `require('plex.agents').setup({})` (replace `{}` with your `config` table)
--- to change it. Setup also creates the global Lua table `PlexAgents`, for
--- use with `:lua PlexAgents.*`.
---
--- See |PlexAgents.config| for `config` structure and default values.
---
--- It creates no commands and no mappings.
---
--- # Limitations ~
---
--- - Supported on Windows only through WSL. Agents run in the workspace
---   servers of |plex.projects|, and on Windows such a server shows no output
---   in its terminals: the agent's terminal stays blank and its status never
---   arrives.
---@tag PlexAgents

local rpc = require('plex.internal.rpc')
local Status = require('plex.internal.status')

local PlexAgents = {}
local H = {}

--- Module setup
---
---@param config table|nil Module config table. See |PlexAgents.config|.
---
---@usage >lua
---   require('plex.agents').setup() -- use default config
---   -- OR
---   require('plex.agents').setup({}) -- replace {} with your config table
--- <
PlexAgents.setup = function(config)
  _G.PlexAgents = PlexAgents
  PlexAgents.config = vim.tbl_extend('force', H.default_config, config or {})
end

--- Module config
---
--- Default values:
---@eval return MiniDoc.afterlines_to_code(MiniDoc.current.eval_section)
---@text # Options ~
---
--- `agent_cmd` - the agent |PlexAgents.add()| starts in a new terminal. A
--- command list, to which the prompt is appended as the last argument, or a
--- function that takes the prompt and returns the command list, for an agent
--- that takes it after a flag. Examples: >lua
---   -- Codex: the prompt is its last argument
---   require('plex.agents').setup({ agent_cmd = { 'codex' } })
---
---   -- OpenCode: the prompt goes after a flag
---   require('plex.agents').setup({
---     agent_cmd = function(prompt) return { 'opencode', '--prompt', prompt } end,
---   })
--- <
--- It is read in the nvim that starts the agent, so the UI's config is the one
--- that counts.
---
--- `servers` - the servers |PlexAgents.list()| looks in: a function that
--- returns a list of `{ addr = string, label = string? }`. Any other fields
--- stay on the table, which each agent carries as its `server`. Nil, the
--- default, means |PlexProjects.servers()| when |plex.projects| is set up,
--- else only this nvim, labelled with its working directory. Example, every
--- nvim listening in one folder: >lua
---   require('plex.agents').setup({
---     servers = function()
---       return vim.tbl_map(function(addr) return { addr = addr } end,
---         vim.fn.glob('/tmp/nvim-agents/*.sock', true, true))
---     end,
---   })
--- <
PlexAgents.config = {
  -- The agent: a command the prompt is appended to, or a function from the
  -- prompt to a command
  agent_cmd = { 'claude' },
  -- Function returning the servers to list agents in; nil for those of
  -- plex.projects when it is set up, else this nvim
  servers = nil,
}
--minidoc_afterlines_end

---@class plex.Server
---@field addr string address it listens at
---@field label string? how it is named in lists and messages

---@class plex.Agent
---@field server plex.Server the server its terminal is in, as `servers` gave it
---@field bufnr integer terminal buffer in that server
---@field icon string its state's icon, `·` when it has none
---@field text string what it says it is working on, else its prompt
---@field prompt string? what |PlexAgents.add()| started it with
---@field status plex.Status? what it last reported through |plex.term|; nil
---   before its first status or once it clears it. See |PlexTerm.get_status()|.

--- The servers agents are looked for in: see `servers` of
--- |PlexAgents.config|.
---@return plex.Server[]
PlexAgents.servers = function()
  local spec = PlexAgents.config.servers
  if spec then return spec() end
  local projects = rawget(_G, 'PlexProjects')
  if projects then return projects.servers() end
  return {
    { addr = vim.v.servername, label = vim.fn.fnamemodify(vim.fn.getcwd(), ':~') },
  }
end

--- Agents in every server of `servers`, in that order: by default those of
--- |PlexAgents.servers()|. Every server is asked at once, and one that does
--- not answer within 2 seconds is left out.
---
--- With `on_done`, returns at once and passes the agents to it later, for
--- polling in the background. Without, waits and returns them.
---
--- Also gives the addresses of the servers that answered, as a set: one that
--- did not is not running, or hung.
---@param on_done fun(agents: plex.Agent[], answered: table<string, true>)?
---@param servers plex.Server[]? where to look, instead of |PlexAgents.servers()|
---@return plex.Agent[]?
---@return table<string, true>? answered
PlexAgents.list = function(on_done, servers)
  servers = servers or PlexAgents.servers()
  local results, pending, out, answered = {}, #servers, nil, {}
  local finish = function()
    out = {}
    for i, s in ipairs(servers) do
      if results[i] then answered[s.addr] = true end
      H.add_rows(out, s, results[i] or {})
    end
    if on_done then on_done(out, answered) end
  end

  if pending == 0 then
    if on_done then return vim.schedule(finish) end
    finish()
    return out, answered
  end
  for i, s in ipairs(servers) do
    rpc.run(s.addr, H.code_list, {}, function(res)
      results[i] = res
      pending = pending - 1
      if pending == 0 then finish() end
    end)
  end
  if on_done then return end
  -- every server answers or gives up within 2 seconds
  vim.wait(rpc.timeout_ms + 1000, function() return out ~= nil end, 10)
  return out or {}, answered
end

--- Starts the agent (`agent_cmd` of |PlexAgents.config| with `prompt`) in a
--- new terminal of the server at `addr`, or of this nvim when `addr` is nil.
--- The server's windows stay as they are. It does not start a server: with
--- |plex.projects|, get a workspace's with |PlexProjects.ensure()|.
---@param addr string?
---@param prompt string
---@return integer? bufnr of the terminal in that server
---@usage >lua
---   PlexAgents.add(nil, 'fix the failing test')
---   PlexAgents.add(PlexProjects.ensure('app', 'login'), 'fix the login bug')
--- <
PlexAgents.add = function(addr, prompt)
  local cmd, err = H.agent_cmd(prompt)
  if not cmd then return H.notify(err, 'ERROR') end
  local buf = rpc.run(addr, H.code_start, { cmd, prompt })
  if not buf then
    H.notify(('failed to start an agent in %s'):format(addr or 'this nvim'), 'ERROR')
  end
  return buf
end

--- Deletes the terminal of `agent`, from |PlexAgents.list()|, which stops it.
---@param agent plex.Agent
---@return boolean? true when the terminal is gone
PlexAgents.remove = function(agent)
  local ok = rpc.run(agent.server.addr, H.code_remove, { agent.bufnr })
  if not ok then
    H.notify(
      ('failed to stop an agent in %s'):format(H.label(agent.server)),
      'ERROR'
    )
  end
  return ok
end

--- Shows the terminal of `agent`, from |PlexAgents.list()|, in its server,
--- then moves the UI there with |:connect| when it is another server.
---@param agent plex.Agent
PlexAgents.open = function(agent)
  rpc.run(agent.server.addr, 'vim.cmd.buffer(...)', { agent.bufnr })
  rpc.connect(agent.server.addr)
end

-- Helper data ================================================================

H.default_config = vim.deepcopy(PlexAgents.config)

-- Lua run inside a server. Each gets its arguments as `...`.

-- Terminals with a status (see |plex.term|), plus running ones that
-- reported a status before but have none now, and running ones
-- `PlexAgents.add()` started that have not reported yet. Runs of the
-- nvim-run skill report a status too, but they are no agents.
H.code_list = [[
  local term = rawget(_G, 'PlexTerm')
  local out = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.bo[b].buftype == 'terminal' and not vim.b[b].nvim_run then
      local prompt = vim.b[b].plex_prompt
      local running = vim.fn.jobwait({ vim.bo[b].channel }, 0)[1] == -1
      local listed = term and (term.get_status(b) or term.is_agent(b))
        or (prompt and running)
      if listed then
        out[#out + 1] = {
          bufnr = b,
          name = vim.api.nvim_buf_get_name(b),
          title = vim.b[b].term_title,
          prompt = prompt,
          program = vim.b[b].plex_program,
          status = term and term.get_status(b),
        }
      end
    end
  end
  return out
]]

-- Starts `cmd` in a new terminal buffer without showing it. The prompt is kept
-- so the agent can be listed before it reports a status.
H.code_start = [[
  local cmd, prompt = ...
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_call(buf, function() vim.fn.jobstart(cmd, { term = true }) end)
  vim.b[buf].plex_prompt = prompt
  -- a terminal title that is only this says nothing
  vim.b[buf].plex_program = vim.fs.basename(cmd[1])
  return buf
]]

-- Neovim quietly keeps a buffer that is in the last regular window while a
-- float is focused, as when the explorer is open, so every window moves off it
-- first.
H.code_remove = [[
  local buf = ...
  if not vim.api.nvim_buf_is_valid(buf) then return true end
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    local alt = vim.api.nvim_win_call(win, function() return vim.fn.bufnr('#') end)
    if alt <= 0 or alt == buf or vim.fn.buflisted(alt) == 0 then alt = vim.api.nvim_create_buf(true, false) end
    vim.api.nvim_win_set_buf(win, alt)
  end
  vim.api.nvim_buf_delete(buf, { force = true })
  return not vim.api.nvim_buf_is_valid(buf)
]]

-- Helper functionality =======================================================

-- The command that starts the agent with `prompt`, or nil and why not
H.agent_cmd = function(prompt)
  local spec = PlexAgents.config.agent_cmd
  if type(spec) == 'function' then
    local ok, cmd = pcall(spec, prompt)
    if not ok then return nil, 'agent_cmd failed: ' .. cmd end
    if type(cmd) ~= 'table' or #cmd == 0 then
      return nil, 'agent_cmd returned no command'
    end
    return cmd
  end
  if type(spec) ~= 'table' or #spec == 0 then
    return nil, "agent_cmd is not set: set it in require('plex.agents').setup()"
  end
  return vim.list_extend(vim.deepcopy(spec), { prompt })
end

-- What an agent says it is working on, or nil when it says nothing useful:
-- the `title` of its status, else its terminal title. A title that leads with
-- a state glyph, as Claude Code's do, has the glyph dropped, since it repeats
-- the status icon. A title that is only the program's name says nothing.
H.summary = function(b)
  local status = b.status or {}
  if status.title and vim.trim(status.title) ~= '' then
    return vim.trim(status.title)
  end
  local title = b.title
  if not title or title:match('^term://') then return nil end
  title = vim.trim((title:gsub('^[\128-\255]+%s+', '')))
  for _, n in pairs({ '', 'Claude Code', b.program, status.app }) do
    if title:lower() == n:lower() then return nil end
  end
  return title
end

-- Appends the agents `H.code_list` found in `server` to `out`
H.add_rows = function(out, server, agents)
  for _, b in ipairs(agents) do
    local status = b.status
    out[#out + 1] = {
      server = server,
      bufnr = b.bufnr,
      icon = status and Status.icon(status.state, status.progress) or '·',
      text = H.summary(b) or b.prompt or vim.fn.fnamemodify(b.name, ':~'),
      prompt = b.prompt,
      status = status,
    }
  end
  return out
end

H.label = function(server) return server.label or server.addr end

H.notify = function(msg, level)
  vim.notify('agents: ' .. msg, vim.log.levels[level or 'INFO'])
end

return PlexAgents
