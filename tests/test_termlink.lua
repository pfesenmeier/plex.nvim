local helpers = dofile('tests/helpers.lua')

local child = helpers.new_child_neovim()
local eq = helpers.expect.equality
local expect = helpers.expect
local new_set = MiniTest.new_set

-- Sequence parsing and URI decoding touch no editor state, so they run here
-- rather than paying for a child restart per case.
local M = require('plex.termlink')
local H = M.H

local temp_roots = {}

local new_temp_dir = function()
  local root = helpers.new_temp_dir()
  table.insert(temp_roots, root)
  return root
end

local cleanup_temp_roots = function()
  for _, root in ipairs(temp_roots) do
    vim.fn.delete(root, 'rf')
  end
  temp_roots = {}
end

local T = new_set({ hooks = { post_case = cleanup_temp_roots } })

T['H.parse_osc8()'] = new_set()

--stylua: ignore
local osc8_cases = {
  { 'open with empty params', '\27]8;;file:///a/b.lua', '',      'file:///a/b.lua' },
  { 'open with params',       '\27]8;id=1;file:///a',  'id=1',   'file:///a' },
  { 'close',                  '\27]8;;',               '',       '' },
  { 'uri containing a semicolon', '\27]8;;file:///a;b', '',      'file:///a;b' },
  -- Must not swallow the sequences 'plex/term.lua' handles.
  { 'osc 7 dir change',       '\27]7;file://host/tmp', nil,      nil },
  { 'osc 7501 status',        '\27]7501;state=idle',   nil,      nil },
  { 'not a sequence',         'plain text',            nil,      nil },
  { 'truncated',              '\27]8;',                nil,      nil },
}

for _, case in ipairs(osc8_cases) do
  T['H.parse_osc8()'][case[1]] = function()
    local params, uri = H.parse_osc8(case[2])
    eq(params, case[3])
    eq(uri, case[4])
  end
end

T['H.uri_to_target()'] = new_set()

--stylua: ignore
local uri_cases = {
  { 'plain file uri',        'file:///a/b.lua',           { path = '/a/b.lua' } },
  { 'percent-encoded space', 'file:///a/b%20c.lua',       { path = '/a/b c.lua' } },
  { 'percent-encoded utf8',  'file:///a/caf%C3%A9.lua',   { path = '/a/caf\u{e9}.lua' } },
  { 'localhost authority',   'file://localhost/a/b.lua',  { path = '/a/b.lua' } },
  { 'line fragment',         'file:///a/b.lua#L12',       { path = '/a/b.lua', lnum = 12 } },
  { 'bare number fragment',  'file:///a/b.lua#34',        { path = '/a/b.lua', lnum = 34 } },
  { 'line range fragment',   'file:///a/b.lua#L12-L20',   { path = '/a/b.lua', lnum = 12 } },
  -- Not a local file: handed to `vim.ui.open` rather than `:edit`.
  { 'https url',             'https://example.com/x',     { url = 'https://example.com/x' } },
  { 'remote file authority', 'file://other/a/b.lua',      { url = 'file://other/a/b.lua' } },
  { 'not a uri',             'just text',                 nil },
}

for _, case in ipairs(uri_cases) do
  T['H.uri_to_target()'][case[1]] = function() eq(H.uri_to_target(case[2]), case[3]) end
end

-- `ls --hyperlink`, `eza --hyperlink` and `rg` name this host in the URI
T['H.uri_to_target()']['this host authority'] = function()
  local uri = 'file://' .. vim.uv.os_gethostname() .. '/a/b.lua#3'
  eq(H.uri_to_target(uri), { path = '/a/b.lua', lnum = 3 })
end

T['H.cell_to_byte()'] = new_set()

--stylua: ignore
local cell_cases = {
  { 'ascii is identity',       'hello world',          6, 6 },
  { 'start of line',           'x',                    0, 0 },
  -- '│ ' (box border + space) is 2 cells but 4 bytes: the nushell table case.
  { 'past a 3-byte glyph',     '\226\148\130 LINK',    2, 4 },
  { 'name end past the glyph', '\226\148\130 LINK',    6, 8 },
  { 'line too short yet',      'ab',                   5, nil },
}

for _, case in ipairs(cell_cases) do
  T['H.cell_to_byte()'][case[1]] = function()
    eq(H.cell_to_byte(case[2], case[3]), case[4])
  end
end

T['H.latest_frame()'] = new_set()

-- Each pair is { row, uri } or { row, uri, col, end_col }; columns default to
-- nil, which keys the same as a plain URI.
local q = function(...)
  local out = {}
  for _, pair in ipairs({ ... }) do
    table.insert(
      out,
      { row = pair[1], uri = pair[2], col = pair[3], end_col = pair[4] }
    )
  end
  return out
end

local uris = function(links)
  return vim.tbl_map(function(l) return l.row .. ':' .. l.uri end, links)
end

T['H.latest_frame()']['keeps a single frame whole'] = function()
  -- Distinct links drawn top-down in one frame: all of them are real.
  eq(
    uris(H.latest_frame(q({ 1, 'a' }, { 4, 'b' }, { 9, 'c' }))),
    { '1:a', '4:b', '9:c' }
  )
end

T['H.latest_frame()']['keeps two mentions of one file in a frame'] = function()
  -- Same URI at the same (here absent) columns on two rows is one link redrawn,
  -- so only the later survives -- a lost click, never a wrong file.
  eq(uris(H.latest_frame(q({ 1, 'a' }, { 5, 'a' }))), { '5:a' })
end

T['H.latest_frame()']['keeps same-URI links that sit in different columns'] = function()
  -- rg's file heading (wide) and its first match line's number (narrow) share a
  -- URI yet are distinct, coexisting links; the column span tells them apart.
  eq(uris(H.latest_frame(q({ 0, 'a', 0, 9 }, { 1, 'a', 0, 1 }))), { '0:a', '1:a' })
end

T['H.latest_frame()']['collapses a same-URI link redrawn in the same columns'] = function()
  -- A scrolling repaint redraws the link at identical columns every frame, so
  -- only its last row matches the synced buffer.
  eq(uris(H.latest_frame(q({ 0, 'a', 4, 14 }, { 1, 'a', 4, 14 }))), { '1:a' })
end

T['H.latest_frame()']['keeps Claude Code’s header and result links to one file'] = function()
  -- `Write(path)` and `Wrote N lines to path` link the same file on adjacent
  -- rows; they differ in column span, so both are real links.
  eq(
    uris(H.latest_frame(q({ 0, 'a', 8, 60 }, { 1, 'a', 22, 74 }))),
    { '0:a', '1:a' }
  )
end

T['H.latest_frame()']['drops frames before drawing restarted'] = function()
  -- Row going backwards means a new frame began.
  eq(uris(H.latest_frame(q({ 3, 'a' }, { 8, 'b' }, { 1, 'a' }, { 6, 'b' }))), {
    '1:a',
    '6:b',
  })
end

T['H.latest_frame()']['keeps only the last position of a link redrawn lower'] = function()
  -- The case that broke in practice: a streaming frame redraws the same link a
  -- row further down each time, so rows never decrease and only the last
  -- position matches the synced buffer.
  eq(
    uris(H.latest_frame(q({ 0, 'a' }, { 1, 'a' }, { 2, 'a' }, { 3, 'a' }))),
    { '3:a' }
  )
end

T['H.latest_frame()']['handles an empty batch'] = function()
  eq(H.latest_frame({}), {})
end

T['H.on_lines_change()'] = new_set({
  hooks = {
    post_case = function() H.bufs[777] = nil end,
  },
})

T['H.on_lines_change()']['does not flag sequential appends'] = function()
  H.on_lines_change(777, 0, 5) -- first write, from an empty buffer
  H.on_lines_change(777, 5, 9) -- grows at the frontier
  H.on_lines_change(777, 9, 12)
  eq(H.bufs[777].repainting, nil)
end

T['H.on_lines_change()']['flags a redraw from the top of a populated buffer'] = function()
  H.on_lines_change(777, 0, 22) -- first paint fills the screen
  eq(H.bufs[777].repainting, nil) -- ...and is not itself a repaint
  H.on_lines_change(777, 0, 22) -- coming back to row 0 is
  eq(H.bufs[777].repainting, true)
end

T['H.on_lines_change()']['ignores a rewrite of the last line'] = function()
  -- A shell prompt redraw or a '\r' progress bar rewrites the bottom line, not
  -- row 0, so it must not read as a repaint.
  H.on_lines_change(777, 0, 4)
  H.on_lines_change(777, 3, 4)
  eq(H.bufs[777].repainting, nil)
end

T['H.on_lines_change()']['ignores row 0 written again while it is the only row'] = function()
  -- The first line's text arriving in two pieces, as a slow or chunked pty
  -- delivers it, writes row 0 twice. That is output, not a redraw.
  H.on_lines_change(777, 0, 1)
  H.on_lines_change(777, 0, 1)
  eq(H.bufs[777].repainting, nil)
  H.on_lines_change(777, 0, 2) -- the line ends and the next begins
  eq(H.bufs[777].repainting, nil)
end

T['H.flush()'] = new_set()

T['H.flush()']['a repainter’s newer link replaces an older mark of its URI'] = function()
  -- A sync that lands mid-frame shows the next frame's filler where an older
  -- link was queued, so that link is placed on filler. The next frame places
  -- the link where it really is, which must take the stale mark away.
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(
    buf,
    0,
    -1,
    false,
    { 'FILLER-ROW-XXX', 'see moving.lua tail' }
  )
  H.state(buf).repainting = true
  local uri = 'file:///tmp/moving.lua'
  H.state(buf).ready = { { uri = uri, row = 0, col = 4, end_row = 0, end_col = 14 } }
  H.flush(buf)
  eq(
    vim.tbl_map(function(l) return l.text end, vim.tbl_values(H.bufs[buf].links)),
    { 'ER-ROW-XXX' }
  )

  H.state(buf).ready = { { uri = uri, row = 1, col = 4, end_row = 1, end_col = 14 } }
  H.flush(buf)
  eq(
    vim.tbl_map(function(l) return l.text end, vim.tbl_values(H.bufs[buf].links)),
    { 'moving.lua' }
  )
  eq(#vim.api.nvim_buf_get_extmarks(buf, H.ns, 0, -1, {}), 1)

  H.bufs[buf] = nil
  vim.api.nvim_buf_delete(buf, { force = true })
end

T['H.flush()']['a repainter keeps two links to one file in different columns'] = function()
  -- Claude Code's `Write(path)` header and its `Wrote N lines to path` result
  -- link the same file. Placing the second must not take away the first.
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(
    buf,
    0,
    -1,
    false,
    { 'Write(~/f.md)', 'Wrote 3 lines to ~/f.md' }
  )
  H.state(buf).repainting = true
  local uri = 'file:///home/u/f.md'
  H.state(buf).ready = { { uri = uri, row = 0, col = 6, end_row = 0, end_col = 12 } }
  H.flush(buf)
  H.state(buf).ready = {
    { uri = uri, row = 0, col = 6, end_row = 0, end_col = 12 },
    { uri = uri, row = 1, col = 17, end_row = 1, end_col = 23 },
  }
  H.flush(buf)
  local texts = vim.tbl_map(
    function(l) return l.text end,
    vim.tbl_values(H.bufs[buf].links)
  )
  table.sort(texts)
  eq(texts, { '~/f.md', '~/f.md' })
  eq(#vim.api.nvim_buf_get_extmarks(buf, H.ns, 0, -1, {}), 2)

  H.bufs[buf] = nil
  vim.api.nvim_buf_delete(buf, { force = true })
end

T['H.flush()']['keeps both same-URI links of a sequential producer'] = function()
  -- rg's heading and match line share a URI; without a repaint both stay.
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'f.lua', '1:hello' })
  local uri = 'file:///tmp/f.lua#1'
  H.state(buf).ready = { { uri = uri, row = 0, col = 0, end_row = 0, end_col = 5 } }
  H.flush(buf)
  H.state(buf).ready = { { uri = uri, row = 1, col = 0, end_row = 1, end_col = 1 } }
  H.flush(buf)
  eq(vim.tbl_count(H.bufs[buf].links), 2)

  H.bufs[buf] = nil
  vim.api.nvim_buf_delete(buf, { force = true })
end

-- Terminal behaviour needs a real job, a real screen and real extmarks.
T['terminal'] =
  new_set({ hooks = { pre_case = child.setup, post_once = child.stop } })

--- Loads the module in the child and runs `cmd` in a terminal buffer.
--- @param cmd string shell command, single-quoted in the child
local start_term = function(cmd)
  child.lua(
    [[
    -- `plugin/` is not on the child's 'runtimepath', so require the module.
    _G.tl = require('plex.termlink')
    _G.tl.setup({ notify = false })
    vim.fn.jobstart({ 'sh', '-c', ... }, { term = true })
    _G.term_buf = vim.api.nvim_get_current_buf()
    _G.term_win = vim.api.nvim_get_current_win()
  ]],
    { cmd }
  )
end

local n_links = function() return child.lua_get('#_G.tl.get_links(_G.term_buf)') end

--- Blocks until `pattern` shows up on the terminal's first line *and* the
--- queued links for it have been placed. Nvim syncs terminal text on a refresh
--- timer, so both the text and the extmarks land after the TermRequest that
--- reported them -- waiting on either alone races the other.
--- @param pattern string Lua pattern, escaped for embedding in child code
--- @param n_expected integer links expected once flushing settles
local wait_for_links = function(pattern, n_expected)
  local text =
    [[(vim.api.nvim_buf_get_lines(_G.term_buf, 0, 1, false)[1] or ''):find('%s')]]
  expect.equality(child.wait_for(text:format(pattern)), true)

  local placed = '#_G.tl.get_links(_G.term_buf) >= ' .. n_expected
  expect.equality(child.wait_for(placed), true)
end

T['terminal']['registers a link over exactly the link text'] = function()
  start_term(
    [[printf 'hello \033]8;;file:///tmp/x.lua\007LINK\033]8;;\007 world\n'; sleep 5]]
  )
  wait_for_links('hello LINK world', 1)

  local link = child.lua_get('_G.tl.get_links(_G.term_buf)[1]')
  eq({ link.row, link.col, link.end_row, link.end_col }, { 0, 6, 0, 10 })

  -- Every byte of 'LINK', and nothing on either side of it.
  for col = 6, 9 do
    eq(
      child.lua_get('_G.tl.get_link(_G.term_buf, 0, ' .. col .. ')'),
      'file:///tmp/x.lua'
    )
  end
  eq(child.lua_get('_G.tl.get_link(_G.term_buf, 0, 5)'), vim.NIL)
  eq(child.lua_get('_G.tl.get_link(_G.term_buf, 0, 11)'), vim.NIL)
end

T['terminal']['anchors a link past a multibyte glyph by cell, not byte'] = function()
  -- Nushell wraps `ls` in a table whose `│` borders are one cell but three
  -- bytes. TermRequest reports the link's start in cells; using that as a byte
  -- offset landed the mark on the border and truncated the name. The leading
  -- '│ ' here stands in for that border.
  start_term(
    [[printf '\342\224\202 \033]8;;file:///tmp/x.lua\007LINK\033]8;;\007 tail\n'; sleep 5]]
  )
  wait_for_links('LINK tail', 1)

  local link = child.lua_get('_G.tl.get_links(_G.term_buf)[1]')
  -- '│ ' is 4 bytes / 2 cells, so 'LINK' is bytes 4..8. Placed at those *bytes*
  -- the mark would land on the border ('│ LI'); by cell it lands on the name.
  eq({ link.row, link.col, link.end_row, link.end_col }, { 0, 4, 0, 8 })

  for col = 4, 7 do
    eq(
      child.lua_get('_G.tl.get_link(_G.term_buf, 0, ' .. col .. ')'),
      'file:///tmp/x.lua'
    )
  end
  -- Byte 3 is the space before the name; byte 10 is inside ' tail' after it.
  eq(child.lua_get('_G.tl.get_link(_G.term_buf, 0, 3)'), vim.NIL)
  eq(child.lua_get('_G.tl.get_link(_G.term_buf, 0, 10)'), vim.NIL)
end

T['terminal']['keeps a heading and its match line that share a URI'] = function()
  -- rg's default output links the file heading and its first match line's
  -- number to the same URI. Folding by URI alone dropped the heading; the two
  -- differ in column span, so both must survive. Sequential output, no repaint.
  start_term(table.concat({
    [[printf '\033]8;;file:///tmp/f.lua#1\007f.lua\033]8;;\007\n']],
    [[printf '\033]8;;file:///tmp/f.lua#1\0071\033]8;;\007:hello\n']],
    'sleep 5',
  }, '; '))
  wait_for_links('f%.lua', 2)

  eq(n_links(), 2)
  -- The heading, whole word, on row 0.
  for col = 0, 4 do
    eq(
      child.lua_get('_G.tl.get_link(_G.term_buf, 0, ' .. col .. ')'),
      'file:///tmp/f.lua#1'
    )
  end
  -- The line-number column on row 1, and nothing at 'hello' after the ':'.
  eq(child.lua_get('_G.tl.get_link(_G.term_buf, 1, 0)'), 'file:///tmp/f.lua#1')
  eq(child.lua_get('_G.tl.get_link(_G.term_buf, 1, 2)'), vim.NIL)
end

T['terminal']['keeps both when the heading arrives in pieces'] = function()
  -- As the case above, with the heading's text split across two writes, as a
  -- macOS pty may deliver it: row 0 is written twice, which is no repaint.
  start_term(table.concat({
    [[printf '\033]8;;file:///tmp/f.lua#1\007f.l']],
    'sleep 0.2',
    [[printf 'ua\033]8;;\007\n']],
    [[printf '\033]8;;file:///tmp/f.lua#1\0071\033]8;;\007:hello\n']],
    'sleep 5',
  }, '; '))
  wait_for_links('f%.lua', 2)
  eq(n_links(), 2)
end

T['terminal']['keeps the newer link when the screen is repainted'] = function()
  start_term(table.concat({
    [[printf '\033[?1049h\033[2J\033[H']],
    [[printf 'frame1 \033]8;;file:///tmp/a.lua\007a.lua\033]8;;\007 end\n']],
    'sleep 0.4',
    [[printf '\033[2J\033[Hframe2 \033]8;;file:///tmp/b.lua\007b.lua\033]8;;\007 end\n']],
    'sleep 5',
  }, '; '))

  -- Waiting on a link *count* would race: frame 1's link also makes the count
  -- 1, so the assertion below could run before frame 2's link is placed.
  expect.equality(
    child.wait_for([[_G.tl.get_link(_G.term_buf, 0, 7) == 'file:///tmp/b.lua']]),
    true
  )

  -- The repaint overwrote the same columns, which leaves the first frame's
  -- extmark range intact -- so without purging, this position would still
  -- resolve to a.lua while sitting on b.lua's text.
  eq(n_links(), 1)
end

T['terminal']['survives a repaint that redraws identical text'] = function()
  -- Nvim re-syncs terminal lines on every refresh even when nothing visibly
  -- changed, and a settled line is never re-emitted with its OSC 8. Treating a
  -- rewrite as invalidation made links die seconds after being drawn.
  start_term(table.concat({
    [[printf '\033[?1049h\033[2J\033[H']],
    [[printf 'see \033]8;;file:///tmp/keep.lua\007keep.lua\033]8;;\007 end\n']],
    'sleep 0.4',
    -- Same visible text, redrawn without the hyperlink escapes.
    [[printf '\033[2J\033[Hsee keep.lua end\n']],
    'sleep 5',
  }, '; '))

  wait_for_links('see keep%.lua end', 1)
  child.lua('vim.wait(300)')

  eq(child.lua_get('_G.tl.get_link(_G.term_buf, 0, 4)'), 'file:///tmp/keep.lua')
end

T['terminal']['opens the file in the terminal window and keeps the terminal'] = function()
  local path = new_temp_dir() .. '/target.lua'
  vim.fn.writefile({ 'one', 'two', 'three' }, path)

  start_term(
    ([[printf 'see \033]8;;file://%s#L3\007target.lua\033]8;;\007\n'; sleep 5]]):format(
      path
    )
  )
  wait_for_links('see target%.lua', 1)

  local n_wins_before = child.lua_get('#vim.api.nvim_tabpage_list_wins(0)')
  child.lua(
    'vim.api.nvim_win_set_cursor(_G.term_win, { 1, 4 }); _G.tl.open_at_cursor()'
  )

  -- Same window, no split.
  eq(child.lua_get('vim.api.nvim_get_current_win()'), child.lua_get('_G.term_win'))
  eq(child.lua_get('#vim.api.nvim_tabpage_list_wins(0)'), n_wins_before)
  eq(child.lua_get('vim.api.nvim_buf_get_name(0)'), path)
  eq(child.lua_get('vim.api.nvim_win_get_cursor(0)[1]'), 3)

  -- The terminal was displaced, not destroyed: still a live terminal buffer
  -- with its links, and reachable again.
  eq(child.lua_get('vim.api.nvim_buf_is_valid(_G.term_buf)'), true)
  eq(child.lua_get('vim.bo[_G.term_buf].buftype'), 'terminal')
  eq(n_links(), 1)

  child.cmd('normal! \15') -- <C-o>
  eq(child.lua_get('vim.api.nvim_get_current_buf()'), child.lua_get('_G.term_buf'))
end

T['terminal']['clamps a fragment line past the end of the file'] = function()
  local path = new_temp_dir() .. '/short.lua'
  vim.fn.writefile({ 'only line' }, path)

  start_term(
    ([[printf 'see \033]8;;file://%s#L99\007short.lua\033]8;;\007\n'; sleep 5]]):format(
      path
    )
  )
  wait_for_links('see short%.lua', 1)

  child.lua(
    'vim.api.nvim_win_set_cursor(_G.term_win, { 1, 4 }); _G.tl.open_at_cursor()'
  )

  eq(child.lua_get('vim.api.nvim_buf_get_name(0)'), path)
  eq(child.lua_get('vim.api.nvim_win_get_cursor(0)[1]'), 1)
end

T['terminal']['a plain left click on a link opens it'] = function()
  local path = new_temp_dir() .. '/clicked.lua'
  vim.fn.writefile({ 'one', 'two' }, path)

  start_term(
    ([[printf 'see \033]8;;file://%s\007clicked.lua\033]8;;\007 tail\n'; sleep 5]]):format(
      path
    )
  )
  wait_for_links('see clicked%.lua tail', 1)

  -- Screen row 0, column 6 -- inside 'clicked.lua', which starts at byte 4.
  child.lua("vim.api.nvim_input_mouse('left', 'press', '', 0, 0, 6)")
  child.lua('vim.wait(200)')

  eq(child.lua_get('vim.api.nvim_buf_get_name(0)'), path)
end

T['terminal']['a plain left click off a link falls through'] = function()
  start_term(
    [[printf 'see \033]8;;file:///tmp/nope.lua\007nope.lua\033]8;;\007 tail\n'; sleep 5]]
  )
  wait_for_links('see nope%.lua tail', 1)

  -- Column 1 is inside 'see', outside the link. The click must not open
  -- anything, and must still be replayed unmapped -- otherwise ordinary
  -- clicking and drag-selection would be swallowed inside terminal buffers.
  child.lua("vim.api.nvim_input_mouse('left', 'press', '', 0, 0, 1)")
  child.lua('vim.wait(200)')

  eq(child.lua_get('vim.api.nvim_get_current_buf()'), child.lua_get('_G.term_buf'))
  -- The replayed click placed the cursor where it landed.
  eq(child.lua_get('vim.api.nvim_win_get_cursor(_G.term_win)'), { 1, 1 })
end

--- Clicks screen cell (`row`, `col`) as separate press and release events, in
--- Terminal mode.
local click_in_terminal = function(row, col)
  child.cmd('startinsert')
  child.lua('vim.wait(50)')
  child.lua("vim.api.nvim_input_mouse('left', 'press', '', 0, ...)", { row, col })
  child.lua('vim.wait(50)')
  child.lua("vim.api.nvim_input_mouse('left', 'release', '', 0, ...)", { row, col })
  child.lua('vim.wait(100)')
end

T['terminal']['a click off a link stays in Terminal mode'] = function()
  start_term([[printf 'some plain text\n'; sleep 5]])
  wait_for_links('some plain text', 0)

  click_in_terminal(0, 2)

  eq(child.api.nvim_get_mode().mode, 't')
end

T['terminal']['a drag from Terminal mode keeps its selection'] = function()
  start_term([[printf 'some plain text\n'; sleep 5]])
  wait_for_links('some plain text', 0)

  child.cmd('startinsert')
  child.lua('vim.wait(50)')
  child.lua("vim.api.nvim_input_mouse('left', 'press', '', 0, 0, 0)")
  child.lua('vim.wait(50)')
  child.lua("vim.api.nvim_input_mouse('left', 'drag', '', 0, 0, 6)")
  child.lua('vim.wait(50)')
  child.lua("vim.api.nvim_input_mouse('left', 'release', '', 0, 0, 6)")
  child.lua('vim.wait(100)')

  eq(child.api.nvim_get_mode().mode, 'v')
end

T['terminal']['a click from Normal mode stays in Normal mode'] = function()
  start_term([[printf 'some plain text\n'; sleep 5]])
  wait_for_links('some plain text', 0)

  child.lua("vim.api.nvim_input_mouse('left', 'press', '', 0, 0, 2)")
  child.lua("vim.api.nvim_input_mouse('left', 'release', '', 0, 0, 2)")
  child.lua('vim.wait(100)')

  eq(child.api.nvim_get_mode().mode, 'nt')
end

T['terminal']['can be told not to stay in Terminal mode'] = function()
  start_term([[printf 'some plain text\n'; sleep 5]])
  wait_for_links('some plain text', 0)
  child.lua('_G.tl.setup({ notify = false, stay_in_terminal = false })')
  -- `setup()` maps again but does not remove maps it no longer wants
  child.lua(
    [[vim.keymap.del({ 't', 'n', 'x' }, '<LeftRelease>', { buffer = _G.term_buf })]]
  )

  click_in_terminal(0, 2)

  eq(child.api.nvim_get_mode().mode, 'nt')
end

T['terminal']['never anchors a link to unrelated text while scrolling'] = function()
  -- A TUI re-emits its links on every repaint. Flushing on a fixed delay
  -- instead of on the buffer sync anchored those batches a frame late, landing
  -- marks on whatever had scrolled into those coordinates -- so a click could
  -- open a file that was nowhere near the text clicked.
  -- Alternate screen, as Claude Code uses: each frame rewrites every row, so a
  -- row that held the link now holds filler. Frames are emitted back to back
  -- with no pause, so several land before Nvim syncs the buffer once.
  local frames = { [[printf '\033[?1049h']] }
  for i = 1, 12 do
    local before = string.rep([[printf 'FILLER-ROW-XXXXXXXXXXXXXXXXXX\n'; ]], i - 1)
    table.insert(
      frames,
      [[printf '\033[2J\033[H'; ]]
        .. before
        .. [[printf 'see \033]8;;file:///tmp/moving.lua\007moving.lua\033]8;;\007 tail\n']]
        .. [[; printf 'FILLER-ROW-XXXXXXXXXXXXXXXXXX\nFILLER-ROW-XXXXXXXXXXXXXXXXXX\n']]
    )
  end
  table.insert(frames, 'sleep 5')
  start_term(table.concat(frames, '; '))

  -- The link ends up on a different row each frame, so wait on the whole
  -- buffer rather than line 0.
  expect.equality(
    child.wait_for(
      [[table.concat(vim.api.nvim_buf_get_lines(_G.term_buf, 0, -1, false), '\n'):find('see moving%.lua tail')]]
    ),
    true
  )
  expect.equality(child.wait_for('#_G.tl.get_links(_G.term_buf) > 0'), true)
  child.lua('vim.wait(400)')

  -- Every surviving mark must sit exactly on its own link text.
  local bad = child.lua_get([[(function()
    local out = {}
    for _, l in ipairs(require('plex.termlink').get_links(_G.term_buf)) do
      local txt = table.concat(vim.api.nvim_buf_get_text(_G.term_buf, l.row, l.col, l.end_row, l.end_col, {}), '')
      if txt ~= 'moving.lua' then table.insert(out, string.format('r%d c%d..%d %q', l.row, l.col, l.end_col, txt)) end
    end
    return out
  end)()]])

  eq(bad, {})
end

T['terminal']['does not swallow tabline clicks'] = function()
  -- The mapping is buffer-local to the terminal buffer but fires wherever the
  -- pointer is. `getmousepos()` reports winid 0 on the tabline, so bailing out
  -- there instead of replaying the click broke the bufferline entirely.
  start_term('sleep 5')

  child.lua([[
    _G.tabline_clicks = 0
    _G.OnTabClick = function() _G.tabline_clicks = _G.tabline_clicks + 1 end
    vim.o.showtabline = 2
    vim.o.tabline = '%@v:lua.OnTabClick@CLICKME%X'
  ]])
  child.lua('vim.wait(100)')

  -- Row 0 is the tabline, above every window.
  child.lua("vim.api.nvim_input_mouse('left', 'press', '', 0, 0, 2)")
  child.lua('vim.wait(200)')

  eq(child.lua_get('_G.tabline_clicks'), 1)
end

T['terminal']['maps the trigger keys and exports FORCE_HYPERLINK'] = function()
  start_term('sleep 5')

  eq(child.lua_get('vim.env.FORCE_HYPERLINK'), '1')
  eq(child.lua_get([[vim.fn.maparg('<LeftMouse>', 't', false, true).buffer]]), 1)
  eq(child.lua_get([[vim.fn.maparg('gf', 'n', false, true).buffer]]), 1)
end

T['terminal']['leaves a mapping you made alone'] = function()
  child.lua([[vim.keymap.set('n', 'gf', '<Cmd>let g:mine = 1<CR>')]])
  start_term('sleep 5')

  eq(child.lua_get([[vim.fn.maparg('gf', 'n', false, true).buffer]]), 0)
  eq(child.lua_get([[vim.fn.maparg('<LeftMouse>', 't', false, true).buffer]]), 1)
end

T['terminal']['maps nothing for an empty key'] = function()
  child.lua([[
    require('plex.termlink').setup({ cursor_key = '' })
    vim.fn.jobstart({ 'sleep', '5' }, { term = true })
  ]])

  eq(child.lua_get([[vim.fn.maparg('gf', 'n')]]), '')
end

return T
