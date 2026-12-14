# plex.projects

### One nvim server per workspace

See more details in [Features](#features) and [Documentation](../doc/plex-projects.txt).

---

⦿ This is a part of [plex](https://github.com/pfesenmeier/plex.nvim). See its
page for installation, dependencies and common design principles.

---

## Features

- A list of projects: folders you work in, each with a name, added with
  `:PlexProjectAdd` to a JSON file every nvim shares.
- One headless nvim server per workspace of each project, started on
  demand. Each listens at nvim's own default address (a named pipe on
  Windows, a socket in nvim's private run folder elsewhere), so it works the
  same on every platform, and records it in
  `<server_dir>/<project>/<workspace>.json` while it runs. On Windows a
  server shows no output in its terminals, so agents need WSL there.
  Workspaces are jj workspaces in a jj repo and git worktrees in any other
  git repo. The project's own folder is its `default` workspace, so a folder
  in no repo has just that one.
- Moves your UI between servers with the built-in `:connect` rather than
  `:cd`, so every workspace keeps its own buffers, windows and terminals.
- Creates and removes workspaces outside the repo, in
  `<workspace_dir>/<project>/<workspace>`.
- Runs Lua in any workspace's server over RPC, with `run()`, and lists the
  running servers with their addresses, with `servers()`.
  [plex.agents](plex-agents.md) lists agents in those servers, and
  [plex.explorer](plex-explorer.md) is built on both.
- Pickers for workspaces and folders to add. They use
  [mini.pick](https://github.com/nvim-mini/mini.pick) when it is set up, and
  `vim.ui.select()` otherwise.

## Commands

| Command | Action |
| --- | --- |
| `:PlexProjectAdd [dir]` | Add `dir` as a project, or pick a folder under home |
| `:PlexProjectConnect <workspace>` | Move your UI to a workspace, starting its nvim if needed |
| `:PlexProjectStop[!] <workspace>` | Stop a workspace's nvim, or every one of a project |
| `:PlexProjectQuit` | Stop this workspace's nvim and move to the next running one |
| `:PlexProjectRemove[!] <project>` | Drop a project from the list, stopping its nvims |
| `:PlexProjectAddWorkspace[!] <workspace>` | Create a workspace; with `!` move your UI to it |
| `:PlexProjectRemoveWorkspace[!] <workspace>` | Stop a workspace's nvim and delete its folder |
| `:PlexProjectVcs [workspace]` | Show jjui or lazygit in a workspace, the current one by default |

The stop and remove commands refuse an nvim with unsaved changes; with `!`
they discard them.

Name a workspace `<project>/<workspace>` (`app/login`), or just `<project>`
for its `default` one.
The two workspace commands also take a bare workspace name for one in the
current project: `:PlexProjectAddWorkspace login`. None of them needs
[plex.explorer](plex-explorer.md).

## Workspaces: jj or git

A project's workspaces are jj workspaces when its folder is in a jj repo,
and git worktrees when it is in any other git repo. A colocated jj repo,
which is also a git repo, uses jj.

| | jj | git |
| --- | --- | --- |
| `default` | the project folder | the main worktree |
| Name | the workspace name | the worktree folder's name |
| Create `name` | `jj workspace add`, on the parent of the project's working copy | `git worktree add` on branch `name` (spaces become `-`), from `HEAD` unless the branch exists |
| Remove | `jj workspace forget`; the commit stays | `git worktree remove`; the branch stays, and a worktree with uncommitted changes is refused |
| `J` in the explorer | `jjui` | `lazygit` |

## Installation

Part of [plex](https://github.com/pfesenmeier/plex.nvim); install that.

Optional: `jj` or `git` for workspaces, mini.pick for richer pickers,
`jjui` or `lazygit` for `J` in the explorer.

## Setup

```lua
require('plex.projects').setup()
```

Then add projects with `:PlexProjectAdd`. To keep the list with your
dotfiles, point `store` at a file there.

It creates no mappings. Suggested ones:

```lua
local p = require('plex.projects')
vim.keymap.set('n', '<Leader>pa', p.pick_add, { desc = 'Add project' })
vim.keymap.set('n', '<Leader>fw', p.pick, { desc = 'Workspaces' })
vim.keymap.set('n', '<Leader>wq', p.quit, { desc = 'Quit workspace' })
```

## Default config

```lua
{
  -- JSON list of projects that `:PlexProjectAdd` appends to
  store = vim.fn.stdpath('data') .. '/projects.json',

  -- Where running servers record their addresses
  server_dir = vim.fn.stdpath('state') .. '/plex/servers',

  -- Where new workspaces go
  workspace_dir = vim.fn.stdpath('data') .. '/workspaces',
}
```

## Similar plugins

- [rex](https://www.superlogical.com/rex/docs/installation)
- [herdr-core](https://github.com/herdrdev/herdr-core)
