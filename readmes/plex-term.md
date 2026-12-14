# plex.term

### Agent status in terminal buffers

See more details in [Features](#features) and [Documentation](../doc/plex-term.txt).

---

⦿ This is a part of [plex](https://github.com/pfesenmeier/plex.nvim). See its
page for installation, dependencies and common design principles.

---

## Features

- Reads agent status from OSC 7501 escape sequences in terminal buffers, and
  answers the probe programs such as Claude Code send before they report.
- An icon per terminal for the tabline: `∿` working (a moon `○◔◑◕` with
  progress), `⏸` blocked, `●` done, `⊘` error, `·` idle.
- Notifies when an agent is done, errors, or needs input, with what it is
  blocked on.
- Tells your terminal emulator the most urgent status of all terminals, so
  its tab can show it: those of the nvim your UI is attached to. After
  `:connect` to another, the tab shows that one's.
- Fires `User PlexTermStatus` with `{ buf, status }` on every change, and lets
  a task runner that owns a terminal report for it with
  `PlexTerm.report_buf()`.

![Two agents started in the background: their tabline icons move from working to done and blocked, with a notification for each](https://raw.githubusercontent.com/pfesenmeier/plex.nvim/assets/term.gif)

The tabline here is [mini.tabline](https://github.com/nvim-mini/mini.tabline)
set up as in [Setup](#setup), and notifications show with
[mini.notify](https://github.com/nvim-mini/mini.notify).

## Protocol

```
ESC ] 7501 ; key=value:key=value ESC \
```

| Key | Value |
| --- | --- |
| `state` | `idle`, `working`, `done`, `blocked`, `error`, or `clear` |
| `kind` | `permission`, `question` or `auth`, with `blocked` |
| `progress` | 0-100, with `working` or `blocked` |
| `title` | base64, what it is working on |
| `msg` | base64, why it is blocked |
| `app` | who reports, e.g. `claude-code` |
| `id` | a sub-record, ignored |

Claude Code speaks it; plex needs Claude Code 2.1.326 or later.

Any agent that speaks this protocol gets the same icons, notifications and
listing in plex.projects and plex.explorer; nothing is specific to Claude
Code. One that doesn't can be wrapped by a program that reports for it, or
report from Lua with `PlexTerm.report_buf()`.

Works on Windows without WSL in an nvim you run yourself. A workspace server
of plex.projects on Windows shows no output in its terminals, so it has
nothing to read there.

## Installation

Part of [plex](https://github.com/pfesenmeier/plex.nvim); install that. Needs no
other module.

## Setup

```lua
require('plex.term').setup()

-- Show the icons in 'mini.tabline'
require('mini.tabline').setup({
  format = function(buf_id, label)
    local icon = PlexTerm.get_icon(buf_id)
    return MiniTabline.default_format(buf_id, label) .. (icon and icon .. ' ' or '')
  end,
})
```

It has no config. Set it up in every project server too, so
[plex.projects](plex-projects.md) and [plex.explorer](plex-explorer.md) can
show agent states.

## Similar plugins

- [herdr-core](https://github.com/herdrdev/herdr-core), which reads the same
  OSC 7501 statuses outside nvim.
