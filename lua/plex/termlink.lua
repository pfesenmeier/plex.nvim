--- *plex.termlink* Clickable OSC 8 links in terminal buffers
---
--- MIT License Copyright (c) 2026 Paul Fesenmeier
---
--- ==============================================================================
---
--- Features:
---
--- - Keeps the target of every OSC 8 hyperlink a program prints in a
---   |:terminal| buffer, which nvim otherwise drops. Works for Claude Code,
---   `rg --hyperlink-format`, `ls --hyperlink`, `eza --hyperlink`.
---
--- - Opens a link with a click or `gf` on it: files in the terminal's window
---   (`<C-o>` goes back), at the line of a `#L12` / `#12` fragment; other URIs with
---   |vim.ui.open()|.
---
--- - A click off a link behaves as usual, so clicking and selecting text are
---   untouched.
---
--- - Sets `$FORCE_HYPERLINK` so programs that only link in terminals they
---   recognise (Claude Code among them) link in nvim too.
---
--- # How it works ~
---
--- |TermRequest| delivers each OSC 8 open and close with a buffer-relative
--- cursor position, so the pair brackets an exact byte range, recorded as an
--- extmark. Nothing is guessed from screen text. That matters: Claude Code
--- shows a shortened path but links the absolute one, so scraping the screen
--- could not recover the target.
---
--- # Dependencies ~
---
--- Needs no other plex module and no other plugin.
---
--- # Setup ~
---
--- This module needs a setup with `require('plex.termlink').setup({})`
--- (replace `{}` with your `config` table). It creates the global Lua table
--- `PlexTermLink`, which you can use for scripting or manually (with
--- `:lua PlexTermLink.*`). Terminals already open get links from then on.
---
--- See |PlexTermLink.config| for `config` structure and default values.
---
--- # Limitations ~
---
--- - Claude Code only links a tool result's path in its verbose transcript
---   view. The default view collapses it to "Read 1 file", which has no path
---   and so no link. Set `"viewMode": "verbose"` in Claude Code's
---   `settings.json`, or run `claude --verbose`.
--- - Claude Code puts no line number in the link, so its links open at line 1.
--- - Only linked text is clickable. Paths printed as plain text stay inert,
---   in exchange for never opening the wrong file.
---@tag PlexTermLink

local PlexTermLink = {}
local H = {}

--- @class TermLinkTarget
--- @field path? string  local file, percent-decoded and absolute
--- @field url? string   non-file URI, handed to `vim.ui.open`
--- @field lnum? integer from a `#L12` / `#12` fragment

--- @class TermLinkOpts
--- @field mouse_key? string|false    default '<LeftMouse>'
--- @field mouse_modes? string[]      default { 't', 'n' }
--- @field cursor_key? string|false   default 'gf'
--- @field force_hyperlink? boolean   set $FORCE_HYPERLINK; default true
--- @field notify? boolean            warn when a click hits no link; default true
--- @field stay_in_terminal? boolean  a click in Terminal mode stays there; default true

--- Module config
---
--- Default values:
---@eval return MiniDoc.afterlines_to_code(MiniDoc.current.eval_section)
---@text # Options ~
---
--- Like mini.nvim's mappings, these never replace a mapping you made, global
--- or for the buffer: yours wins.
---
--- `mouse_key` - key that opens the link under the mouse, or `''` (or
--- `false`) for none. Mapped in terminal buffers only. A plain click is safe: a link is an
--- exact range, so a click either lands in one or is replayed unmapped.
--- Ctrl+click is not used because Windows Terminal never forwards it.
---
--- `mouse_modes` - modes `mouse_key` is mapped in.
---
--- `cursor_key` - Normal mode key that opens the link under the cursor, or
--- `''` (or `false`) for none. Mapped in terminal buffers only.
---
--- `force_hyperlink` - set `$FORCE_HYPERLINK=1`, inherited by every program
--- this nvim starts, so they link even though they don't know nvim's terminal.
---
--- `notify` - warn when `cursor_key` finds no link.
---
--- `stay_in_terminal` - a click off a link in Terminal mode leaves it, as
--- |terminal-input| does without mouse reporting; with this, letting go of
--- the button returns to Terminal mode. A drag still ends in Visual mode.
PlexTermLink.config = {
  -- Opens the link under the mouse; any other click works as usual
  mouse_key = '<LeftMouse>',
  mouse_modes = { 't', 'n' },

  -- Opens the link under the cursor in Normal mode
  cursor_key = 'gf',

  -- Set $FORCE_HYPERLINK for programs this nvim starts
  force_hyperlink = true,

  -- Warn when `cursor_key` finds no link
  notify = true,

  -- Return to Terminal mode after a click off a link
  stay_in_terminal = true,
}
--minidoc_afterlines_end

local defaults = PlexTermLink.config

H.opts = defaults
H.ns = vim.api.nvim_create_namespace('PlexTermLink')

--- What this module knows of each terminal, one record per buffer, so a
--- wiped buffer is forgotten whole (see `H.state()`). Fields:
---
--- `pending` - half-open OSC 8 sequence, awaiting its closer.
---
--- `links` - extmark id => the link's URI, the text it was placed over and
--- the screen-cell columns it spans.
---
--- `queued` - closed links awaiting their text; see `H.flush`.
---
--- `ready` - links that were queued before the latest buffer sync, so the
--- synced text is the screen their coordinates referred to. Links closed after
--- that sync stay in `queued` for the next one: a flush scheduled by a sync can
--- run after later sequences arrive, and those must not be placed against the
--- old text.
---
--- `flush_scheduled` - a flush is already scheduled.
---
--- `repainting` - the terminal was seen to repaint, so a newly placed link
--- replaces older marks of its URI and column span in `H.flush`. A sequential
--- producer -- rg, ls, grep -- only ever appends at the frontier, so it stays
--- unset and every link it emits is kept. A TUI redraws from the top, which
--- `H.on_lines_change` catches. Sticky: once a terminal has repainted, it
--- stays set.
---
--- `high_water` - highest row the buffer has ever populated. A write starting
--- at row 0 once a later row exists is a top-of-screen redraw, not an append
--- -- see `H.on_lines_change`.
--- @class plex.TermLinkState
--- @field pending { uri: string, row: integer, col: integer }?
--- @field links table<integer, { uri: string, text: string, col: integer, end_col: integer }>
--- @field queued { uri: string, row: integer, col: integer, end_row: integer, end_col: integer }[]?
--- @field ready table[]?
--- @field flush_scheduled boolean?
--- @field repainting boolean?
--- @field high_water integer
--- @type table<integer, plex.TermLinkState>
H.bufs = {}

--- The state of terminal `buf`, created empty on first use.
--- @param buf integer
--- @return plex.TermLinkState
H.state = function(buf)
  local st = H.bufs[buf]
  if not st then
    st = { links = {}, high_water = 0 }
    H.bufs[buf] = st
  end
  return st
end

--- Splits an OSC 8 sequence into its params and URI.
--- The grammar is `OSC 8 ; params ; URI`; params is empty in practice but is
--- not guaranteed to be, and the URI may itself contain ';'.
--- @param sequence string
--- @return string? params
--- @return string? uri empty string on the closing sequence
H.parse_osc8 = function(sequence)
  if type(sequence) ~= 'string' then return nil end
  return sequence:match('^\027%]8;([^;]*);(.*)$')
end

--- @param str string
--- @return string
H.percent_decode = function(str)
  local out = str:gsub(
    '%%(%x%x)',
    function(hex) return string.char(tonumber(hex, 16)) end
  )
  return out
end

--- Turns a URI into something openable.
--- @param uri string
--- @return TermLinkTarget?
H.uri_to_target = function(uri)
  if type(uri) ~= 'string' then return nil end

  local scheme, rest = uri:match('^(%a[%w+.%-]*)://(.*)$')
  if not scheme then return nil end
  if scheme:lower() ~= 'file' then return { url = uri } end

  local body, fragment = rest:match('^([^#]*)#?(.*)$')
  local authority, path = body:match('^([^/]*)(/.*)$')
  if not path then return nil end

  -- A file:// URI naming another host is not ours to open; let the URL handler
  -- decide what to do with it. `ls`, `eza` and `rg` name this one.
  local host, this_host = authority:lower(), vim.uv.os_gethostname():lower()
  if host ~= '' and host ~= 'localhost' and host ~= this_host then
    return { url = uri }
  end

  local target = { path = H.percent_decode(path) }
  if fragment ~= '' then target.lnum = tonumber(fragment:match('^L?(%d+)')) end
  return target
end

--- Text currently spanned by an extmark, or nil if the range is unreadable.
--- @param buf integer
--- @param mark integer[] `{ id, row, col }` plus a details table
--- @return string?
H.mark_text = function(buf, mark)
  local details = mark[4]
  local ok, lines = pcall(
    vim.api.nvim_buf_get_text,
    buf,
    mark[2],
    mark[3],
    details.end_row,
    details.end_col,
    {}
  )
  if not ok then return nil end
  return table.concat(lines, '\n')
end

--- @param buf integer
--- @param id integer
H.forget = function(buf, id)
  pcall(vim.api.nvim_buf_del_extmark, buf, H.ns, id)
  local st = H.bufs[buf]
  if st then st.links[id] = nil end
end

--- Byte offset (0-based) of screen-cell column `cell` in `line`, or nil if the
--- line does not yet reach that many cells.
---
--- 'TermRequest' reports the cursor in terminal *cells*, but an extmark is
--- placed by *byte*. The two agree only while every glyph left of the link is a
--- single-byte, single-cell ASCII char -- which is why plain producers (Claude
--- Code, rg, ls, eza) worked. Nushell wraps `ls` in a table whose `│` borders
--- are one cell but three bytes, so each border left of a name shifts its byte
--- offset two past its cell offset and the mark lands on the border instead.
--- @param line string
--- @param cell integer 0-based screen-cell column
--- @return integer?
H.cell_to_byte = function(line, cell)
  local byte, width = 0, 0
  while width < cell and byte < #line do
    local b = line:byte(byte + 1)
    local len = b < 0x80 and 1 or b < 0xe0 and 2 or b < 0xf0 and 3 or 4
    width = width + vim.fn.strdisplaywidth(line:sub(byte + 1, byte + len))
    byte = byte + len
  end
  if width < cell then return nil end
  return byte
end

--- @param buf integer
H.schedule_flush = function(buf)
  local st = H.state(buf)
  if st.flush_scheduled then return end
  st.flush_scheduled = true
  vim.schedule(function()
    st.flush_scheduled = nil
    H.flush(buf)
  end)
end

--- Identity of a link across repaints: its URI and screen-cell column span.
--- @param l { uri: string, col: integer?, end_col: integer? }
--- @return string
H.link_key = function(l)
  return l.uri .. '\0' .. tostring(l.col) .. '\0' .. tostring(l.end_col)
end

--- Narrows a flush batch to the links the synced buffer actually shows.
---
--- Nvim can process several repaints before syncing the buffer once, and the
--- sync reflects only the last of them -- so every earlier frame's coordinates
--- now point at whatever scrolled into them. Two properties of how a TUI draws
--- separate the surviving frame out:
---
---  * a frame is drawn top-down, so start rows never decrease within one; a row
---    lower than its predecessor means drawing restarted, i.e. a new frame.
---  * a repaint re-emits the same link at the same place, so a link appearing
---    twice is one link seen across frames; only its last row matches the buffer.
---
--- What makes "the same link" is the catch. Keying on the URI alone folds away
--- two links to one file that coexist: rg's file heading and its first match
--- line, or Claude Code's `Write(path)` header and the `Wrote N lines to path`
--- line under it. Those sit in different columns. Keying on URI *and column
--- span* keeps them while still collapsing a scrolling redraw, whose columns
--- are identical every frame.
--- @param queue { uri: string, row: integer, col: integer, end_col: integer }[]
--- @return table[]
H.latest_frame = function(queue)
  local first = 1
  for i = 2, #queue do
    if queue[i].row < queue[i - 1].row then first = i end
  end

  local key = H.link_key

  local last_of = {}
  for i = first, #queue do
    last_of[key(queue[i])] = i
  end

  local out = {}
  for i = first, #queue do
    if last_of[key(queue[i])] == i then table.insert(out, queue[i]) end
  end
  return out
end

--- Turns queued links into extmarks.
---
--- Driven by the buffer sync that follows the sequences, because a TermRequest
--- reports a position in a screen Nvim has not written yet. Anything not
--- placeable against *this* sync is dropped rather than retried -- a retry is
--- by definition matched against a later frame.
--- @param buf integer
H.flush = function(buf)
  local st = H.bufs[buf]
  local queue = st and st.ready
  if not queue then return end
  st.ready = nil
  if not vim.api.nvim_buf_is_valid(buf) then return end

  -- Fold repeats down to the frame the buffer actually shows, by URI and
  -- column span: a redraw collapses, two links to one file both stay.
  for _, link in ipairs(H.latest_frame(queue)) do
    -- The queued coordinates are screen cells; resolve them against the synced
    -- line to bytes. A nil means the line has not reached that cell yet, so the
    -- link text is not here -- same "not placeable against this sync" drop the
    -- old byte-length guard made.
    local start_line =
      vim.api.nvim_buf_get_lines(buf, link.row, link.row + 1, false)[1]
    local end_line = link.end_row == link.row and start_line
      or vim.api.nvim_buf_get_lines(buf, link.end_row, link.end_row + 1, false)[1]
    local scol = start_line and H.cell_to_byte(start_line, link.col)
    local ecol = end_line and H.cell_to_byte(end_line, link.end_col)

    if scol and ecol then
      -- A repainter re-emits its links every frame, so a mark an earlier
      -- frame left for this link is out of date now, and may sit on other
      -- text: a sync can land mid-frame, after the next frame has overwritten
      -- the row an older link was queued for. Only the same URI *and* column
      -- span counts as this link; another link to the same file stays.
      if st.repainting then
        for id, old in pairs(st.links) do
          if H.link_key(old) == H.link_key(link) then H.forget(buf, id) end
        end
      end

      -- A redrawn frame re-emits the same link at the same spot; without this
      -- every repaint would leave another mark behind.
      for _, old in
        ipairs(
          vim.api.nvim_buf_get_extmarks(
            buf,
            H.ns,
            { link.row, scol },
            { link.row, scol },
            {}
          )
        )
      do
        H.forget(buf, old[1])
      end

      -- Deliberately not `strict = false`: that does not merely tolerate a
      -- range past the end of a line, it clamps it, silently anchoring the
      -- link to the wrong text.
      local id = vim.api.nvim_buf_set_extmark(buf, H.ns, link.row, scol, {
        end_row = link.end_row,
        end_col = ecol,
        invalidate = true,
        undo_restore = false,
      })
      -- The text is the staleness key: see `PlexTermLink.get_link()`.
      st.links[id] = {
        uri = link.uri,
        col = link.col,
        end_col = link.end_col,
        text = table.concat(
          vim.api.nvim_buf_get_text(buf, link.row, scol, link.end_row, ecol, {}),
          '\n'
        ),
      }
    end
  end
end

--- @param buf integer
--- @param cursor integer[] (1,0)-indexed, buffer-relative
H.close_link = function(buf, cursor)
  local st = H.state(buf)
  local pending = st.pending
  st.pending = nil
  if not pending then return end

  -- The text this range describes has not been synced into the buffer yet, so
  -- the extmark cannot be placed here; `H.flush` does it once it is.
  st.queued = st.queued or {}
  table.insert(st.queued, {
    uri = pending.uri,
    row = pending.row,
    col = pending.col,
    end_row = cursor[1] - 1,
    end_col = cursor[2],
  })
end

--- @param ev table 'TermRequest' event
H.on_term_request = function(ev)
  local _, uri = H.parse_osc8(ev.data.sequence)
  -- Not OSC 8: someone else's, e.g. OSC 7501 for 'plex.term'.
  if not uri then return end

  local cursor = ev.data.cursor
  -- ":h TermRequest": the line may be <= 0 once it has scrolled out of the
  -- buffer, in which case there is nothing left to anchor to.
  if not cursor or cursor[1] <= 0 then
    if H.bufs[ev.buf] then H.bufs[ev.buf].pending = nil end
    return
  end

  if uri == '' then
    H.close_link(ev.buf, cursor)
  else
    -- An unclosed link is abandoned rather than stretched to the next closer.
    H.state(ev.buf).pending = { uri = uri, row = cursor[1] - 1, col = cursor[2] }
  end
end

--- URI of the link at a position of terminal `buf`, if any: the newest one
--- there whose text is still what it linked. Positions count from 0, as
--- |nvim_buf_get_extmarks()| does; `col` is a byte offset.
--- @param buf integer
--- @param row integer 0-based
--- @param col integer 0-based byte offset
--- @return string?
--- @usage >lua
---   local row, col = unpack(vim.api.nvim_win_get_cursor(0))
---   PlexTermLink.get_link(0, row - 1, col)
--- <
PlexTermLink.get_link = function(buf, row, col)
  if buf == 0 then buf = vim.api.nvim_get_current_buf() end
  local links = H.bufs[buf] and H.bufs[buf].links
  if not links or next(links) == nil then return nil end

  local marks = vim.api.nvim_buf_get_extmarks(
    buf,
    H.ns,
    { row, col },
    { row, col },
    -- Marks starting on an earlier row/col still cover this position.
    { overlap = true, details = true }
  )

  local best_id, best_uri = -1, nil

  for _, mark in ipairs(marks) do
    local id = mark[1]
    local link = links[id]
    if link then
      -- Staleness is decided by the text, not by whether the line was
      -- rewritten. Nvim re-syncs terminal lines on every refresh even when
      -- nothing visibly changed, so treating a rewrite as invalidation drops
      -- every link within milliseconds -- while a repaint that really does put
      -- different content here leaves the range intact and must be caught.
      if H.mark_text(buf, mark) == link.text then
        -- Ids increase, so the highest is the most recently registered.
        if id > best_id then
          best_id, best_uri = id, link.uri
        end
      else
        H.forget(buf, id)
      end
    end
  end

  return best_uri
end

--- Every link of terminal `buf`, top to bottom: its URI and the range it
--- covers, as `{ uri, row, col, end_row, end_col }`, counted from 0 as
--- |PlexTermLink.get_link()| counts them (`end_col` is exclusive). A link
--- whose text was since overwritten is gone.
--- @param buf integer
--- @return { uri: string, row: integer, col: integer, end_row: integer, end_col: integer }[]
PlexTermLink.get_links = function(buf)
  if buf == 0 then buf = vim.api.nvim_get_current_buf() end
  local links = H.bufs[buf] and H.bufs[buf].links
  if not links then return {} end
  local out = {}
  local marks = vim.api.nvim_buf_get_extmarks(buf, H.ns, 0, -1, { details = true })
  for _, mark in ipairs(marks) do
    local link = links[mark[1]]
    if link then
      if H.mark_text(buf, mark) == link.text then
        out[#out + 1] = {
          uri = link.uri,
          row = mark[2],
          col = mark[3],
          end_row = mark[4].end_row,
          end_col = mark[4].end_col,
        }
      else
        H.forget(buf, mark[1])
      end
    end
  end
  return out
end

--- Puts the file in the window the click came from, replacing the terminal.
--- The terminal buffer is only hidden -- 'hidden' is on, so its job keeps
--- running and `<C-o>` or `:b#` brings it back with its links intact.
--- @param target TermLinkTarget
--- @param win integer
PlexTermLink.open = function(target, win)
  if target.url then return vim.ui.open(target.url) end
  if not vim.api.nvim_win_is_valid(win) then return end

  vim.api.nvim_set_current_win(win)
  vim.cmd("normal! m'") -- jumplist entry, so <C-o> returns to the terminal
  vim.cmd.edit(vim.fn.fnameescape(target.path))

  if target.lnum then
    -- nvim_win_set_cursor errors on a line past the end of the buffer, which a
    -- stale `#line` fragment can easily name.
    local lnum = math.min(target.lnum, vim.api.nvim_buf_line_count(0))
    vim.api.nvim_win_set_cursor(0, { lnum, 0 })
    vim.cmd('normal! zvzz')
  end
end

--- @param win integer
--- @param row integer 0-based
--- @param col integer 0-based byte offset
--- @return TermLinkTarget?
H.resolve = function(win, row, col)
  local uri = PlexTermLink.get_link(vim.api.nvim_win_get_buf(win), row, col)
  return uri and H.uri_to_target(uri)
end

--- @param win integer
--- @param row integer 0-based
--- @param col integer 0-based byte offset
H.act = function(win, row, col)
  local target = H.resolve(win, row, col)

  if not target then
    if H.opts.notify then vim.notify('No link here', vim.log.levels.WARN) end
    return
  end

  PlexTermLink.open(target, win)
end

--- @return integer? win
--- @return integer? row 0-based
--- @return integer? col 0-based byte offset
H.mouse_pos = function()
  local pos = vim.fn.getmousepos()
  -- 0 => a statusline, a window separator, or outside any window.
  if pos.winid == 0 or pos.line == 0 or pos.column == 0 then return nil end
  -- ":h getmousepos()": `column` is a 1-based *byte* index into the line, not a
  -- screen column. Box-drawing borders are 3 bytes each, so `wincol` would land
  -- somewhere else entirely.
  return pos.winid, pos.line - 1, pos.column - 1
end

--- Opens the link under the mouse, or replays the click when there is none.
--- What `mouse_key` runs.
PlexTermLink.open_at_mouse = function()
  -- Sampled before anything yields: the pointer can move, and the alternate
  -- screen is repainted continuously.
  local win, row, col = H.mouse_pos()
  local target = win and H.resolve(win, row, col)

  if not target then
    -- Replay the click unmapped. Every outcome that is not "open a link" has to
    -- land here: the mapping is buffer-local to a terminal buffer but fires
    -- wherever the pointer is, so returning early would swallow clicks on the
    -- tabline and statusline (`H.mouse_pos` is nil there, winid == 0) as well
    -- as ordinary clicks and drag-selection inside the terminal.
    H.reenter_on_release = vim.api.nvim_get_mode().mode == 't'
      and win == vim.api.nvim_get_current_win()
    local key = H.opts.mouse_key
    if key then vim.api.nvim_feedkeys(vim.keycode(key), 'n', false) end
    return
  end

  vim.cmd.stopinsert()
  vim.schedule(function() PlexTermLink.open(target, win) end)
end

--- Keys for a left release: re-enters Terminal mode when the press came from
--- there and dropped focus. The flag is cleared on every release, so a press
--- the program consumed (mouse reporting on) or a drag cannot leave it stale.
--- @return string
H.on_release = function()
  local reenter = H.reenter_on_release and vim.api.nvim_get_mode().mode == 'nt'
  H.reenter_on_release = false
  return reenter and '<LeftRelease><Cmd>startinsert<CR>' or '<LeftRelease>'
end

--- Opens the link under the cursor, warning when there is none (see `notify`
--- in |PlexTermLink.config|). What `cursor_key` runs.
PlexTermLink.open_at_cursor = function()
  local win = vim.api.nvim_get_current_win()
  local cursor = vim.api.nvim_win_get_cursor(win) -- {1-based row, 0-based byte col}
  H.act(win, cursor[1] - 1, cursor[2])
end

--- Records buffer growth and flags a repaint the first time the terminal
--- redraws from the top.
---
--- A sequential producer only appends: each `on_lines` starts at the frontier
--- and the high-water mark climbs. A TUI frame homes the cursor and redraws, so
--- a change reaches back to row 0 while the buffer is already populated -- the
--- signal (see `H.flush`) that same-URI links must be deduped, not all placed.
--- Editing the shell prompt or a '\r' progress bar rewrites the last line, not
--- row 0, so neither trips it.
--- @param buf integer
--- @param firstline integer 0-based first changed row
--- @param new_lastline integer 0-based row past the last changed row
H.on_lines_change = function(buf, firstline, new_lastline)
  -- Only once a later row exists: row 0 written again while it is still the
  -- last row is the line being written, its text arriving in pieces, as a
  -- slow or chunked pty delivers it.
  local st = H.state(buf)
  if firstline == 0 and st.high_water > 1 then st.repainting = true end
  if new_lastline > st.high_water then st.high_water = new_lastline end
end

--- @param buf integer
H.on_term_open = function(buf)
  local opts = H.opts

  -- Queued links are placed from here: this fires once Nvim has written the
  -- screen the TermRequest coordinates referred to. Runs under textlock, so it
  -- only schedules.
  vim.api.nvim_buf_attach(buf, false, {
    on_lines = function(_, _, _, firstline, _, new_lastline)
      H.on_lines_change(buf, firstline, new_lastline)
      local st = H.state(buf)
      if st.queued then
        st.ready = vim.list_extend(st.ready or {}, st.queued)
        st.queued = nil
        H.schedule_flush(buf)
      end
    end,
  })

  H.map(
    buf,
    opts.mouse_modes,
    opts.mouse_key,
    PlexTermLink.open_at_mouse,
    { desc = 'Open link under mouse' }
  )

  if H.is_key(opts.mouse_key) and opts.stay_in_terminal then
    local map_opts = { expr = true, desc = 'Stay in Terminal mode after a click' }
    H.map(buf, { 't', 'n', 'x' }, '<LeftRelease>', H.on_release, map_opts)
  end

  -- 'n' also covers Terminal-Normal mode (mode() == 'nt'); keymap modes do not
  -- distinguish the two. That is the fallback for a click the 't' map misses:
  -- ":h terminal-input" says an unhandled click drops terminal focus and is
  -- reprocessed as in a normal buffer, which lands here.
  H.map(
    buf,
    'n',
    opts.cursor_key,
    PlexTermLink.open_at_cursor,
    { desc = 'Open link under cursor' }
  )
end

-- A key to map: not `false`, `nil` or `''`
H.is_key = function(lhs) return type(lhs) == 'string' and lhs ~= '' end

-- Maps `lhs` in `buf` for each of `modes`, as mini.nvim does: never over a
-- mapping you made, global or for that buffer
H.map = function(buf, modes, lhs, rhs, opts)
  if not H.is_key(lhs) then return end
  for _, mode in ipairs(type(modes) == 'table' and modes or { modes }) do
    local taken = vim.api.nvim_buf_call(
      buf,
      function() return vim.fn.maparg(lhs, mode) ~= '' end
    )
    if not taken then
      vim.keymap.set(mode, lhs, rhs, vim.tbl_extend('force', opts, { buffer = buf }))
    end
  end
end

H.create_autocmds = function()
  local gr = vim.api.nvim_create_augroup('PlexTermLink', {})

  vim.api.nvim_create_autocmd('TermRequest', {
    group = gr,
    desc = 'Record OSC 8 hyperlinks as extmarks',
    callback = H.on_term_request,
  })

  vim.api.nvim_create_autocmd('TermOpen', {
    group = gr,
    desc = 'Map link-opening keys in terminal buffers',
    callback = function(ev) H.on_term_open(ev.buf) end,
  })

  vim.api.nvim_create_autocmd('BufWipeout', {
    group = gr,
    desc = 'Forget links of a wiped terminal',
    callback = function(ev) H.bufs[ev.buf] = nil end,
  })
end

--- Module setup
---
---@param config table|nil Module config table. See |PlexTermLink.config|.
---
---@usage >lua
---   require('plex.termlink').setup() -- use default config
---   -- OR
---   require('plex.termlink').setup({ cursor_key = false })
--- <
PlexTermLink.setup = function(config)
  H.opts = vim.tbl_deep_extend('force', defaults, config or {})
  PlexTermLink.config = H.opts
  _G.PlexTermLink = PlexTermLink

  -- Claude Code (and anything else using the `supports-hyperlinks` package)
  -- gates OSC 8 on a terminal allowlist we are not on. This overrides it, and
  -- is inherited by every child of this Nvim -- including `rg`, `ls` and `eza`.
  if H.opts.force_hyperlink then vim.env.FORCE_HYPERLINK = '1' end

  H.create_autocmds()

  -- `setup()` runs from `later()`, by which point a terminal may already exist.
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[buf].buftype == 'terminal' then H.on_term_open(buf) end
  end
end

--- @private exported for 'tests/test_termlink.lua'
PlexTermLink.H = H

return PlexTermLink
