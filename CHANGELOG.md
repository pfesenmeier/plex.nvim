# Changelog

## Unreleased

### plex.term

- Reads the OSC 9;4 progress bars that build tools and package managers
  print, as Windows Terminal, Ghostty and WezTerm do, so they show an icon in
  the tabline: a moon for progress, `∿` while busy with no percentage, `⊘`
  on error and `⏸` when paused. Such a terminal is no agent, and one that
  sends OSC 7501 is read from that alone. See `:help PlexTerm-progress`.
- Documents the Claude Code version needed for agent states: 2.1.326 or
  later.
- No longer follows OSC 7: a terminal's `cd` doesn't change the window's
  directory with `:lcd`, and `b:osc7_dir` is no longer set. That has nothing
  to do with agent status, was undocumented, and broke on folders whose
  names need escaping, such as ones with spaces. To keep it, copy the
  snippet in `:help terminal-osc7` into your config.
- When your UI moves to an nvim with `:connect`, that nvim tells your
  terminal emulator its own agent status at once. Before, the tab kept the
  status of the nvim the UI came from until something changed.
- `get_status()`, `statuses()` and `get_editor_icon()` return copies, so a
  caller can no longer change the module's own records by accident.
- nvim-run's terminals are recognised by the `b:nvim_run` it sets on them,
  as `plex.agents` already did, rather than by the `app` they report, so
  they never notify even before they report.

### plex.termlink

- Opens the links of `ls --hyperlink`, `eza --hyperlink` and `rg`, whose
  `file://` URIs name this machine's hostname. It took them for another
  host's files and handed them to `vim.ui.open()`.
- Output whose first line arrives in pieces, as a macOS pty may deliver it,
  no longer counts as a repaint. It did, and from then on links sharing a
  URI were merged: rg's file heading lost its link to the match line below.
- In a terminal that repaints, as Claude Code's does, a link from an older
  frame could stay on whatever text later took its place, so a click there
  opened that link's file. A newer frame's link now replaces older marks of
  its URI that span the same columns.
- Keeps every link to one file in a terminal that repaints. Claude Code's
  `Write(path)` header and the `Wrote N lines to path` line under it link
  the same file, and only the second stayed clickable.
- `get_link(buf, row, col)` gives the URI of the link at a position, and
  `get_links(buf)` every link of a terminal with its range, so links can be
  scripted without a click.

### plex.projects

- On Windows, a workspace's server no longer flashes a console window each
  time it runs a program such as `rg`, `git` or `jj`, for example when
  opening a file picker. A server starts detached, which on Windows left it
  with no console, so each program got a console window of its own. A
  server now makes a console with no window as it starts, and the programs
  it runs share it. Needs Windows 11 24H2 or later; on older Windows the
  windows still flash.
- `:PlexProjectAdd` with no folder lists folders itself, so `fd` is no
  longer needed. The list now stops at a jj or git repo rather than going
  into it, where `fd` went in and skipped only what was gitignored.
- `:PlexProjectAdd` with no folder no longer lists `Desktop`, `Documents`,
  `Downloads`, `Movies`, `Music`, `Pictures` or `Videos` at the top of
  home. On macOS, reading them made the system ask for permission to
  Photos, Documents and the like every time. Add a project there by path.
- New commands, so projects and workspaces can be managed without
  `plex.explorer`: `:PlexProjectRemove`, `:PlexProjectAddWorkspace[!]`,
  `:PlexProjectRemoveWorkspace` and `:PlexProjectVcs`.
- Stopping a server no longer discards its unsaved changes: `stop()`,
  `remove()` and `remove_workspace()` refuse a server with modified buffers
  and say which, unless forced (a new `force` argument, `!` on
  `:PlexProjectStop`, `:PlexProjectRemove` and `:PlexProjectRemoveWorkspace`).
- Removing a jj workspace records the edits in its folder first. Before,
  edits made since jj last ran there were deleted with the folder.
- Removing a jj workspace whose folder is gone works with newer jj, which
  lists no folder for it.
- Servers work the same on Windows, macOS and Linux, and on Windows
  without WSL. Terminals in a server don't: on Windows a server shows no
  output in them, so agents still need WSL there. A server now listens at nvim's own default address (a named pipe on
  Windows, a socket in nvim's private run folder elsewhere) instead of
  `<server_dir>/<project>/<ws>.sock`, and records that address in
  `<server_dir>/<project>/<ws>.json` while it runs. `server_dir` now
  defaults to `stdpath('state')/plex/servers`. Since nvim already keeps its
  addresses to you alone, `server_dir` needs no special permissions, and
  the 104-byte socket path limit on macOS no longer applies. Servers that
  are already running when you update are not found: stop them first.
- A workspace whose server is not running has no `addr` in `workspaces()`
  and `current()`, and `run()` asks nothing of it. Before, `addr` was the
  socket path, running or not.
- Two nvims connecting to the same workspace at once start one server, not
  two.
- Removing a git worktree whose `git status` fails says why git failed,
  not only that it did.
- `vcs()` reads the filesystem instead of running `jj root` and `git
  rev-parse`, and listing the workspaces of every project (completion, the
  workspace picker) asks every repo at once. Completing a workspace over 7
  projects went from about 155 ms to 30 ms.
- The store is read and checked once each time it changes. A name used
  twice, or an entry with no name or path, is ignored with a warning, once.
  Before, a second project of the same name was silently unreachable.
- Writing the store re-reads it first, so a project another server added in
  the meantime is kept, and replaces it whole with a rename, so no reader
  sees half a file. A store that is a link, e.g. into your dotfiles, is
  written through the link.
- `workspaces()` returns each workspace with its server's `addr`, its
  `label` and its `project`, besides `name` and `path`.
- `current()` also gives `addr`, the address of the server of the workspace
  this nvim is in, to compare workspaces by.
- `servers({ probe = false })` lists every server recorded in `server_dir`
  without connecting to each, for a caller about to send each a request
  anyway.

### plex.explorer

- The background refresh no longer waits on the servers, so a slow or hung
  one can't freeze the editor, and it starts no read while one is out.
- Agents are looked for in the servers of `plex.projects`, whatever
  `servers` of `plex.agents` says. Before, setting it emptied the explorer's
  agent panes and tallies, which need the project and workspace those
  servers name. `plex.agents`' `list()` takes the servers to look in as a
  second argument.
- Every line remembers what it was listed as, with an extmark. Of two agents
  with the same line, deleting the first now stops the first; before, it
  stopped the second. A line moved with `ddp` stays the same project,
  workspace or agent.
- An edited project line keeps its project, with a warning: before, it
  removed the project from the list. An edited agent line keeps its agent.
  Adding `/prompt` to a workspace's own line starts an agent there; before,
  it also removed the workspace.
- Each refresh reads the servers once: one request per socket, which also
  tells which servers are running, instead of a probe and then a request.
  The current project and workspace are worked out once per refresh rather
  than once per line, and a workspace's glyph follows its server starting
  or stopping while the pane is open.

### plex.agents

- An agent's status is the `status` field, a table as
  `PlexTerm.get_status()` returns it, instead of the copied fields `state`,
  `kind`, `progress`, `msg`, `app`, `started` and `changed`: read
  `agent.status.state` for `agent.state`. Its `icon` is drawn locally from
  it.
- `list()` also gives the set of addresses of the servers that answered, as
  a second value or a second argument to `on_done`.

### plex.presentation

- Moved to [outland.nvim](https://github.com/pfesenmeier/outland.nvim), for
  experimental plugins, as `outland.presentation`.

### Agent skills

- New: the `nvim-run` and `nvim-state` skills, moved out of a personal
  config, in `skills/`. They work with any agent that reads `SKILL.md`
  folders (Claude Code, OpenCode, Pi); the README has a block to paste into
  your agent to install them.

### plex.agents

- New module: the agent half of `plex.projects`, split out so that
  `plex.projects` only manages workspaces and their servers. Moved from
  `plex.projects`:
  - `agents()` is now `list()`, `add_agent()` is `add()`, `remove_agent()`
    is `remove()` and `open_agent()` is `open()`.
  - The `agent_cmd` option: set it with
    `require('plex.agents').setup({ agent_cmd = ... })`. It works without
    setup, with Claude Code as the agent.
- Works without `plex.projects`: it addresses servers by their address, not
  by project and workspace. It lists the servers of `plex.projects` when that
  is set up, this nvim otherwise, or those the new `servers` option gives.
  - `list(on_done)` takes no project. Each agent carries its `server`
    (`addr`, `label`, and from `plex.projects` `project` and `workspace`)
    instead of `project` and `workspace`.
  - `add(addr, prompt)` starts an agent in the server at `addr`, or this
    nvim when nil. It no longer starts a server: use
    `PlexProjects.ensure(project, ws)` for the address.
  - `remove(agent)` and `open(agent)` take an agent from `list()`.

### plex.projects

- New `run(name, ws, code, args, on_done)` runs Lua in a workspace's server,
  in process when that is this nvim; with `on_done` it doesn't block.
- `connect()` does nothing more when the server is this nvim.
- `servers()` gives each server's `addr` and `label` too.
- Workspaces are git worktrees in a git repo, as well as jj workspaces in a
  jj repo. jj is tried first, so a colocated repo uses jj.
- Any agent, not just Claude Code, one at a time: `agent_cmd` can be a
  function from the prompt to a command, for agents that take it after a
  flag, like OpenCode's `--prompt`. Agent rows carry the `app` that reports,
  and show the `title` an agent reports through OSC 7501 before its terminal
  title.
- `open_jjui()` is now `open_vcs_ui()`: jjui for jj, lazygit for git. It
  warns on a project in no repo, or when the program isn't installed.
- Commands are renamed `:PlexProjectAdd`, `:PlexProjectConnect`,
  `:PlexProjectStop` and `:PlexProjectQuit`. `:ProjectBots` is removed.
- Removed the `pinned` option: add projects with `:PlexProjectAdd`, or point
  `store` at a file you keep.
- Smaller API in the style of mini.nvim:
  - `current()` returns `{ index, name, path, workspace }`, replacing
    `current_index()`, `current_name()`, `current_workspace()` and
    `current_label()`.
  - `list()` returns `{ name, path }[]`, replacing `names()` and `paths()`.
  - `agents(name, on_done)` asks every workspace at once; with `on_done` it
    doesn't block. It replaces `collect()`, `targets()`, `all_agents()` and
    `all_agents_async()`.
  - `open_agent()` replaces the agent picker; `pick_bots()` and `bot_items()`
    are removed.
- Errors say what to do next.
- Dropped the Windows code paths; Windows is not supported.
- Expose the merged config as `PlexProjects.config`, and create the global
  `PlexProjects` on setup.

### plex.term

- `is_bot()` is now `is_agent()`.

### plex.termlink

- Its buffer-local mappings never replace one you made, and an empty key
  turns one off.

### plex.explorer

- The workspaces pane and `J` work in git repos, through git worktrees and
  lazygit.

- Add `setup()`, which creates the global `PlexExplorer`.

### plex.term

- Fix an error when a terminal exits or is wiped, left over from the hub's
  removal.

### plex.termlink

- Expose the merged config as `PlexTermLink.config`; `setup()` takes it as
  `config`.

## 2026-12-05

First release, moved out of a personal Neovim config.

- Modules: `plex.projects`, `plex.explorer`, `plex.term`, `plex.termlink`.
- The pickers of `plex.projects` fall back to `vim.ui.select()` without
  mini.pick.
- Removed: the hub and `plex` command line tool, so Windows is not supported;
  `plex.prs` and `plex.jj`; `PlexProjects.workspace_bracketed()`.
