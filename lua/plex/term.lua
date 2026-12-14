--- *plex.term* Agent status in terminal buffers
---
--- MIT License Copyright (c) 2026 Paul Fesenmeier
---
--- ==============================================================================
---
--- Features:
---
--- - Reads agent status from OSC 7501 escape sequences in terminal buffers,
---   and answers the probe programs send before they report. See
---   |PlexTerm-protocol|.
---
--- - Reads the OSC 9;4 progress bars other programs print, so a build or
---   download shows a status too. See |PlexTerm-progress|.
---
--- - An icon per terminal for the tabline (|PlexTerm.get_icon()|): `∿`
---   working (a moon `○◔◑◕` with progress), `⏸` blocked, `●` done, `⊘` error,
---   `·` idle.
---
--- - Notifies when an agent is done, errors, or needs input, with what it is
---   blocked on, and when a progress bar errors or pauses.
---
--- - Tells your terminal emulator the most urgent status of all terminals, as
---   OSC 7501 of its own, so its tab can show it. That is the terminals of the
---   nvim your UI is attached to: after |:connect| to another, the tab shows
---   that one's. The agents of every nvim are in |plex.explorer|.
---
--- - Fires `User PlexTermStatus` with `{ buf, status }` on every change, and
---   lets a task runner that owns a terminal report for it
---   (|PlexTerm.report_buf()|).
---
--- # Dependencies ~
---
--- Needs no other plex module and no other plugin. Works on Windows without
--- WSL in an nvim you run yourself. A workspace server of |plex.projects| on
--- Windows shows no output in its terminals, so it has nothing to read there.
---
--- # Setup ~
---
--- This module needs a setup with `require('plex.term').setup()`. It creates
--- the global Lua table `PlexTerm`, which you can use for scripting or
--- manually (with `:lua PlexTerm.*`). It has no config.
---
--- Show the icons in 'mini.tabline': >lua
---
---   require('mini.tabline').setup({
---     format = function(buf_id, label)
---       local icon = PlexTerm.get_icon(buf_id)
---       return MiniTabline.default_format(buf_id, label) .. (icon and icon .. ' ' or '')
---     end,
---   })
--- <
--- Set it up in every project server too, so |plex.projects| and
--- |plex.explorer| can show agent states.
---@tag PlexTerm

--- # Protocol ~
---
--- A program reports its status with >
---   ESC ] 7501 ; key=value:key=value ESC \
--- <
--- Keys:
--- - `state`    - `idle`, `working`, `done`, `blocked`, `error`, or `clear`
---               to drop the status.
--- - `kind`     - why it is blocked: `permission`, `question` or `auth`.
--- - `progress` - 0-100, with `working` or `blocked`.
--- - `title`    - base64, what it is working on.
--- - `msg`      - base64, why it is blocked.
--- - `app`      - who reports, e.g. `claude-code`.
--- - `id`       - a sub-record (e.g. a sub-agent). Ignored.
---
--- A program sends `ESC ] 7501 ; ?` first and only reports if the terminal
--- answers, so every terminal buffer answers it. Claude Code is one such
--- program; plex needs Claude Code 2.1.326 or later. Nothing here is specific
--- to it: any agent that speaks this protocol gets the same icons,
--- notifications and listing in |plex.projects| and |plex.explorer|. An agent
--- that does not can be wrapped by a program that reports for it, or report
--- through |PlexTerm.report_buf()|.
---
--- Once a terminal has sent OSC 7501, the progress bars of
--- |PlexTerm-progress| it may also print are ignored.
---
--- When a terminal's process exits, a `working`, `blocked` or `idle` status
--- goes, since nothing can be working any more; `done` and `error` stay until
--- the buffer is wiped. A running terminal that has reported before stays an
--- agent (|PlexTerm.is_agent()|) after it sends `state=clear`.
---@tag PlexTerm-protocol

--- # Progress bars ~
---
--- Programs that have nothing to do with agents, such as build tools and
--- package managers, draw a progress bar in the terminal emulator's tab with
--- the OSC 9;4 sequence of ConEmu, which Windows Terminal, Ghostty, WezTerm
--- and others also read: >
---   ESC ] 9 ; 4 ; st ; pr ESC \
--- <
--- It becomes a status:
--- - `0`        - no status (`clear`).
--- - `1;pr`     - `working` with `progress` `pr`, 0-100.
--- - `2`        - `error`.
--- - `3`        - `working`, with no progress.
--- - `4`        - `blocked`, with `kind` `paused`.
---
--- A program that prints these is not an agent (|PlexTerm.is_agent()|): its
--- terminal is listed in |plex.explorer| only while it has a status. A
--- terminal that has sent OSC 7501 ignores them: an agent that does both is
--- read from OSC 7501 alone. |PlexTerm.report_buf()| still wins over them,
--- so a task runner's verdict replaces the bar of the job it ran.
---@tag PlexTerm-progress

local PlexTerm = {}
local H = {}

local Status = require('plex.internal.status')

-- OSC 7501 is described in the help, see |PlexTerm-protocol|

--- @class plex.Status
--- @field state string
--- @field kind? string
--- @field progress? integer
--- @field title? string
--- @field msg? string
--- @field app? string
--- @field started integer epoch seconds of the first status
--- @field changed integer epoch seconds the state last changed

--- What this module knows of one terminal. Dropped whole when the buffer is
--- wiped, so a reused number starts clean.
--- @class plex.TermState
--- @field status plex.Status? latest status; nil once cleared
--- @field first_seen integer? when it first reported, kept across clears
--- @field agent true? it has reported and is still running
--- @field native true? its statuses arrive as OSC 7501, so reports and
---   progress bars are ignored
--- @type table<integer, plex.TermState> bufnr => state
H.bufs = {}

--- The state of terminal `buf`, created empty on first use.
--- @param buf integer
--- @return plex.TermState
H.state = function(buf)
  H.bufs[buf] = H.bufs[buf] or {}
  return H.bufs[buf]
end

--- Status of terminal `buf`, or nil.
--- @param buf integer
--- @return plex.Status?
H.status_of = function(buf) return H.bufs[buf] and H.bufs[buf].status end

--- Every status, by buffer.
--- @return table<integer, plex.Status>
H.all_statuses = function()
  local out = {}
  for buf, st in pairs(H.bufs) do
    out[buf] = st.status
  end
  return out
end

local probe_reply = '\27]7501;?\27\\'

--- @param value string
--- @return string?
H.decode = function(value)
  local ok, out = pcall(vim.base64.decode, value)
  if ok then return out end
end

--- Parses an OSC 7501 sequence.
--- @param sequence string
--- @return { probe: true }|{ state: string, kind?: string, progress?: integer, title?: string, msg?: string, app?: string, id?: string }|nil
H.parse_status = function(sequence)
  local body = sequence:match('^\27%]7501;(.*)$')
  if not body then return nil end
  if body:sub(1, 1) == '?' then return { probe = true } end

  local fields = {}
  for pair in vim.gsplit(body, ':', { plain = true }) do
    local key, value = pair:match('^([^=]+)=(.*)$')
    if key then fields[key] = value end
  end
  if not fields.state or fields.state == '' then return nil end

  return {
    state = fields.state,
    kind = fields.kind,
    progress = tonumber(fields.progress),
    title = fields.title and H.decode(fields.title),
    msg = fields.msg and H.decode(fields.msg),
    app = fields.app,
    id = fields.id,
  }
end

--- OSC 9;4 states, by their number. Error and paused drop the progress: their
--- icons do not show it, and a bar that still moves would notify each step.
local progress_states = {
  ['0'] = { state = 'clear' },
  ['1'] = { state = 'working', progress = true },
  ['2'] = { state = 'error' },
  ['3'] = { state = 'working' },
  ['4'] = { state = 'blocked', kind = 'paused' },
}

--- Parses an OSC 9;4 progress sequence. Any other OSC 9, such as a
--- notification, is not one.
--- @param sequence string
--- @return { state: string, kind?: string, progress?: integer }|nil
H.parse_progress = function(sequence)
  local st, pr = sequence:match('^\27%]9;4;(%d)(.*)$')
  local known = progress_states[st]
  if not known then return nil end

  local progress
  if known.progress then
    progress = tonumber(pr:match('^;(%d+)$'))
    progress = progress and math.min(progress, 100)
  end
  return { state = known.state, kind = known.kind, progress = progress }
end

--- An OSC 7501 record for `status`, or one that clears it when there is none.
--- @param status plex.Status?
--- @return string
H.encode_status = function(status)
  if not status then return '\27]7501;state=clear\27\\' end
  local fields = { 'state=' .. status.state }
  for _, key in ipairs({ 'kind', 'progress', 'app' }) do
    if status[key] then fields[#fields + 1] = key .. '=' .. status[key] end
  end
  for _, key in ipairs({ 'title', 'msg' }) do
    if status[key] then
      fields[#fields + 1] = key .. '=' .. vim.base64.encode(status[key])
    end
  end
  return '\27]7501;' .. table.concat(fields, ':') .. '\27\\'
end

--- The record last sent to the outer terminal. Starts cleared, so nothing is
--- sent until some terminal reports.
local forwarded = H.encode_status(nil)

--- Tells the outer terminal the most urgent status across every terminal, so
--- one agent finishing does not hide another that is still working or waiting
--- on the user. Sends only when that status changes, unless `always`: the
--- outer terminal may hold another nvim's, after the UI moved here.
--- @param always boolean?
H.forward_status = function(always)
  local sequence = H.encode_status(PlexTerm.get_editor_icon())
  if sequence == forwarded and not always then return end
  forwarded = sequence
  vim.api.nvim_ui_send(sequence)
end

---@param buf integer
---@param status plex.Status
H.notify = function(buf, status)
  -- nvim-run runs are not agents, so they keep their tabline icon but never
  -- notify. nvim-run marks its terminals before they report anything.
  if vim.b[buf].nvim_run then return end

  local name = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(buf), ':t')

  ---@type string?, vim.log.levels?
  local msg, level

  if status.state == 'done' then
    msg, level = ' is done.', vim.log.levels.INFO
  elseif status.state == 'error' then
    msg, level = ' has errored.', vim.log.levels.ERROR
  elseif status.state == 'blocked' and status.kind == 'paused' then
    msg, level = ' is paused.', vim.log.levels.WARN
  elseif status.state == 'blocked' then
    msg = (' needs %s'):format(status.kind or 'input')
    if status.msg then msg = msg .. ': ' .. status.msg end
    level = vim.log.levels.WARN
  end

  if msg then
    msg = name .. msg
    vim.notify(msg, level)
  end
end

--- Stores a new status for `buf`. Returns false when nothing visible changed.
--- @param buf integer
--- @param parsed table from H.parse_status
--- @return boolean
H.update = function(buf, parsed)
  local now = os.time()
  local st = H.state(buf)
  local prev = st.status
  st.first_seen = st.first_seen or now

  local status = {
    state = parsed.state,
    kind = parsed.kind,
    progress = parsed.progress,
    -- keep the last summary until the program says something new
    title = parsed.title or (prev and prev.title),
    msg = parsed.msg,
    app = parsed.app,
    started = st.first_seen,
    changed = (prev and prev.state == parsed.state) and prev.changed or now,
  }
  st.status = status

  return not (prev and vim.deep_equal(prev, status))
end

---@param buf integer
---@return string|nil
PlexTerm.get_icon = function(buf)
  local status = H.status_of(buf)
  if not status then return nil end
  return Status.icon(status.state, status.progress)
end

--- The full status of a terminal buffer, or nil when it has none. A copy:
--- changing it changes nothing here.
---@param buf integer
---@return plex.Status?
PlexTerm.get_status = function(buf) return vim.deepcopy(H.status_of(buf)) end

--- Every terminal buffer with a status. A copy, as |PlexTerm.get_status()|.
---@return table<integer, plex.Status>
PlexTerm.statuses = function() return vim.deepcopy(H.all_statuses()) end

--- True for a running terminal that has reported a status, even when it has no
--- status right now (e.g. one that sent state=clear).
---@param buf number
---@return boolean
PlexTerm.is_agent = function(buf)
  return H.bufs[buf] ~= nil and H.bufs[buf].agent == true
end

--- Stores `parsed` as `buf`'s status and tells the tabline and the outer
--- terminal. `agent` marks `buf` as an agent: what reports through OSC 7501
--- is one, a progress bar is not.
--- @param buf integer
--- @param parsed table from H.parse_status
--- @param agent boolean
H.apply = function(buf, parsed, agent)
  local st = H.state(buf)
  if agent then st.agent = true end
  if parsed.state == 'clear' then
    if not st.status then return end
    st.status = nil
  elseif not H.update(buf, parsed) then
    return
  end

  vim.cmd.redrawtabline()
  H.forward_status()

  local status = st.status
  if status then H.notify(buf, status) end
  vim.api.nvim_exec_autocmds('User', {
    pattern = 'PlexTermStatus',
    data = { buf = buf, status = status },
  })
end

--- Takes a status for terminal `buf` directly, from a caller that owns it,
--- e.g. a task runner reporting its result after its job has exited. A
--- terminal that sends OSC 7501 itself wins.
--- @param buf integer
--- @param record table OSC 7501 fields, with `title` and `msg` as plain text
--- @return boolean applied
PlexTerm.report_buf = function(buf, record)
  if type(record) ~= 'table' or type(record.state) ~= 'string' then return false end
  if not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].buftype ~= 'terminal' then
    return false
  end
  if H.bufs[buf] and H.bufs[buf].native then return false end

  H.apply(buf, H.from_record(record), true)
  -- an agent is a running terminal, and this one may already have exited
  if vim.fn.jobwait({ vim.bo[buf].channel }, 0)[1] ~= -1 then
    H.bufs[buf].agent = nil
  end
  return true
end

--- The fields `H.apply` takes, from a report's record.
--- @param record table
--- @return table
H.from_record = function(record)
  return {
    state = record.state,
    kind = record.kind,
    progress = tonumber(record.progress),
    title = record.title,
    msg = record.msg,
    app = record.app,
  }
end

H.create_autocmds = function()
  local gr = vim.api.nvim_create_augroup('PlexTerm', {})

  vim.api.nvim_create_autocmd({ 'TermRequest' }, {
    group = gr,
    desc = 'Track agent status from OSC 7501, and progress from OSC 9;4',
    callback = function(ev)
      local buf = ev.buf
      if not buf then return end
      local sequence = ev.data.sequence

      local progress = H.parse_progress(sequence)
      if progress then
        if not H.state(buf).native then H.apply(buf, progress, false) end
        return
      end

      local parsed = H.parse_status(sequence)
      if not parsed then return end

      if parsed.probe then
        local chan = vim.bo[buf].channel
        if chan ~= 0 then vim.api.nvim_chan_send(chan, probe_reply) end
        return
      end

      -- sub-records (e.g. sub-agents) are not shown yet
      if parsed.id then return end

      H.state(buf).native = true
      H.apply(buf, parsed, true)
    end,
  })

  vim.api.nvim_create_autocmd({ 'TermClose' }, {
    group = gr,
    desc = 'Drop statuses a dead process can no longer hold',
    callback = function(ev)
      local st = H.bufs[ev.buf]
      if not st then return end
      st.agent, st.native = nil, nil
      local status = st.status
      if not status then return end

      -- keep outcomes (done, error) until the buffer is wiped
      if status.state ~= 'done' and status.state ~= 'error' then
        st.status = nil
        vim.cmd.redrawtabline()
        H.forward_status()
      end
    end,
  })

  vim.api.nvim_create_autocmd({ 'UIEnter' }, {
    group = gr,
    desc = 'Tell a UI that moved here the status of this nvim',
    callback = function() H.forward_status(true) end,
  })

  vim.api.nvim_create_autocmd({ 'BufWipeout' }, {
    group = gr,
    desc = 'Forget a wiped buffer so a reused number starts clean',
    callback = function(ev)
      local st = H.bufs[ev.buf]
      H.bufs[ev.buf] = nil
      if st and (st.status or st.agent) then H.forward_status() end
    end,
  })
end

-- most urgent first
local sort_order = {}
for i, state in ipairs(Status.states) do
  sort_order[state] = i
end

---@param first plex.Status
---@param second plex.Status
---@return boolean
H.sort_status = function(first, second)
  local a, b = sort_order[first.state] or 6, sort_order[second.state] or 6
  if a == b and first.state == 'working' then
    return (first.progress or 0) < (second.progress or 0)
  end
  return a < b
end

--- The most urgent status across all terminals. A copy, as
--- |PlexTerm.get_status()|.
--- @return plex.Status|nil
PlexTerm.get_editor_icon = function()
  local values = vim.tbl_values(H.all_statuses())

  table.sort(values, H.sort_status)

  return vim.deepcopy(values[1])
end

--- Module setup
---
--- Creates the global table `PlexTerm` and the autocommands that read
--- statuses. Takes no config.
---
---@usage >lua
---   require('plex.term').setup()
--- <
PlexTerm.setup = function()
  _G.PlexTerm = PlexTerm
  H.create_autocmds()
end

return PlexTerm
