# plex.explorer

### Explore projects, workspaces and agents

See more details in [Features](#features) and [Documentation](../doc/plex-explorer.txt).

---

⦿ This is a part of [plex](https://github.com/pfesenmeier/plex.nvim). See its
page for installation, dependencies and common design principles.

---

## Features

- Floating panes, side by side like
  [mini.files](https://github.com/nvim-mini/mini.files): projects, then the
  workspaces (jj workspaces or git worktrees) of one project, then the
  agents in one workspace's server.
- Edit a pane like a buffer and press `=` to apply every pane's edits after
  one prompt:
  - workspaces pane: add `name` to create a workspace, add
    `name/prompt` to create it and start an agent there, delete a line to
    remove a workspace;
  - agents pane: add a line to start an agent with it as the prompt
    (it runs `agent_cmd`), delete one to stop the agent;
  - projects pane: delete a line to drop a project from the list.
- Every project and workspace line shows its most urgent agent and counts its
  agents by state, e.g. `⏸1 ∿2`.
- Agent lines show state (`blocked(permission)`, `working 40%`), time in that
  state, age, what the agent is working on, and what it is blocked on.
- `<Tab>` swaps a pane for the agents of every workspace of the project, or
  of every project.
- `<CR>` connects your UI to a project, workspace or agent, starting its
  server if needed. `J` opens jjui (jj) or lazygit (git)
  there.
- Re-reads every server once a second while open. `statusline()` gives an
  agent count for your statusline.

![Projects, then a project's workspaces, then the agents in one, then every agent with <Tab>, and <CR> to an agent's terminal](https://raw.githubusercontent.com/pfesenmeier/plex.nvim/assets/explorer.gif)

Add `name/prompt` to the workspaces pane and press `=`: plex creates the
workspace and starts an agent there.

![Creating a workspace with an agent from the workspaces pane](https://raw.githubusercontent.com/pfesenmeier/plex.nvim/assets/create.gif)

## Mappings

| Pane | Key | Action |
| --- | --- | --- |
| all | `=` | Apply the edits of every pane |
| all | `q` | Close |
| projects | `<CR>` | Connect to the project's `default` workspace |
| projects | `l` | Open its workspaces |
| projects | `<Tab>` | Agents of every project |
| projects | `J` | jjui or lazygit in the `default` workspace |
| projects | `<Esc>` | Close |
| workspaces | `<CR>` | Connect to the workspace |
| workspaces | `l` | Open its agents |
| workspaces | `<Tab>` | Agents of every workspace of the project |
| workspaces | `J` | jjui or lazygit in the workspace |
| workspaces | `h` | Back |
| agents | `<CR>` | Show the agent's terminal and connect to it |
| agents | `h` | Back (`<Tab>` too, from a pane opened with `<Tab>`) |

## Architecture

Every workspace is its own headless nvim server, whose address is recorded
in `server_dir`. Your UI shows one server at a time and moves with `:connect`.
Nothing is shared in memory: agents live in the server they were started in,
and other nvims learn about them only by asking it.

```mermaid
flowchart TB
  term["Terminal emulator"]
  ui["nvim UI (TUI)"]

  subgraph A["server nvim/default (on screen)"]
    explorer["plex.explorer<br/>statusline count"]
    termA["plex.term"]
    agentA["agent terminal"]
  end

  subgraph B["server nvim/feature"]
    termB["plex.term"]
    agentB["agent terminal"]
  end

  subgraph C["server api/default"]
    termC["plex.term"]
    agentC["agent terminal"]
  end

  store[("projects.json")]

  term --- ui
  ui -- ":connect" --> A
  agentA -- "OSC 7501" --> termA
  agentB -- "OSC 7501" --> termB
  agentC -- "OSC 7501" --> termC
  termA -- "most urgent status (OSC 7501)" --> term
  explorer -- "RPC: list, start, stop, open, quit" --> B
  explorer -- "RPC" --> C
  B -- "status, title, prompt" --> explorer
  C -- "status, title, prompt" --> explorer
  A --- store
  B --- store
  C --- store
```

1. **Agent to its server.** An agent (e.g. Claude Code) in a terminal buffer
   sends its status as an OSC 7501 escape sequence. `plex.term` in that
   server keeps the latest status per buffer, shows it in the tabline and
   fires `User PlexTermStatus`. The status stays in that server until someone
   asks.
2. **Server to your terminal.** The server your UI is attached to forwards
   the most urgent status of its terminals to your terminal emulator.
3. **Explorer to every server.** The explorer runs in the server your UI is
   attached to. It sends a msgpack-RPC `nvim_exec_lua` request to every
   server recorded in `server_dir`. The chunk runs in that server and returns its
   terminals with their status, title and starting prompt. Requests don't
   block and give up after 2 seconds, so a hung server can't freeze the
   editor. A server that doesn't answer counts as not running.
4. **Actions.** `=` and `<CR>` send the same kind of request: start an agent,
   delete its terminal, switch to its buffer before `:connect`, or quit a
   server. A server that isn't running is started first.
5. **Project list.** Every server reads the same `projects.json`, re-reading
   it when it changes.

## Installation

Part of [plex](https://github.com/pfesenmeier/plex.nvim); install that. Needs
`plex.projects` set up first, `plex.agents` (set it up only to change
`agent_cmd`; the explorer looks in the servers of `plex.projects`, whatever its
`servers` says), and `plex.term` in every project server for agent states.

## Setup

Needs no setup. Map the entry points:

```lua
local explorer = require('plex.explorer')
vim.keymap.set('n', '<Leader>ep', explorer.open, { desc = 'Projects' })
vim.keymap.set('n', '<Leader>ew', explorer.open_workspaces, { desc = 'Workspaces' })
vim.keymap.set('n', '<Leader>ea', explorer.open_agents, { desc = 'Agents' })
```

`require('plex.explorer').setup()` only creates the global `PlexExplorer`.

## Similar plugins

- [mini.files](https://github.com/nvim-mini/mini.files), whose editing model
  the explorer follows.
- [herdr-core](https://github.com/herdrdev/herdr-core), a daemon that owns
  agent terminals and reads the same OSC 7501 statuses.
