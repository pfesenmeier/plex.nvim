# plex.agents

### Start, list and stop agents in this nvim or any workspace

See more details in [Features](#features) and [Documentation](../doc/plex-agents.txt).

---

⦿ This is a part of [plex](https://github.com/pfesenmeier/plex.nvim). See its
page for installation, dependencies and common design principles.

---

## Features

- Starts an agent in a new terminal of this nvim or of any other nvim
  server, without changing what that server shows.
- Lists the agents in every server it knows of with the state each reports.
  Every server is asked at once, and, for polling, without blocking.
- Shows an agent's terminal and moves your UI to its server, or stops an
  agent by deleting its terminal.

[plex.explorer](plex-explorer.md) is built on this.

![PlexAgents.add() starts two agents in the background; their states show in the tabline](https://raw.githubusercontent.com/pfesenmeier/plex.nvim/assets/term.gif)

## Servers

Agents run in terminal buffers of nvim servers, each reached at the address
it listens at. Which servers it lists:

- With [plex.projects](plex-projects.md) set up, every running workspace
  server. Each agent's `server` then has its `project` and `workspace`.
- Without, only this nvim.
- Or any you give with the `servers` option:

```lua
require('plex.agents').setup({
  servers = function()
    return vim.tbl_map(function(addr) return { addr = addr } end,
      vim.fn.glob('/tmp/nvim-agents/*.sock', true, true))
  end,
})
```

## Agents

One agent at a time, set by `agent_cmd`: Claude Code by default, or any
other program. Give a command the prompt is appended to, or a function from
the prompt to a command:

```lua
-- Codex: the prompt is its last argument
require('plex.agents').setup({ agent_cmd = { 'codex' } })

-- OpenCode: the prompt goes after a flag
require('plex.agents').setup({
  agent_cmd = function(prompt) return { 'opencode', '--prompt', prompt } end,
})
```

Every agent is listed, with its state when it reports one through the agent
status protocol (OSC 7501, see [plex.term](plex-term.md#protocol)). The
`title` it reports is what the explorer shows it working on.

## API

| Function | Action |
| --- | --- |
| `servers()` | The servers agents are looked for in |
| `list(on_done, servers)` | Agents in every server, or in `servers`; with `on_done`, without blocking |
| `add(addr, prompt)` | Start `agent_cmd` with `prompt` in a new terminal of the server at `addr`, or of this nvim when nil |
| `remove(agent)` | Delete the agent's terminal, which stops it |
| `open(agent)` | Show the agent's terminal and move your UI to its server |

To start one in a workspace, starting its server if needed:

```lua
PlexAgents.add(PlexProjects.ensure('app', 'login'), 'fix the login bug')
```

## Installation

Part of [plex](https://github.com/pfesenmeier/plex.nvim); install that.

Needs no other module. Set up [plex.projects](plex-projects.md) to find
agents in every workspace, and [plex.term](plex-term.md) in your config for
agent states.

## Setup

It works without setup. To change the agent:

```lua
require('plex.agents').setup({ agent_cmd = { 'codex' } })
```

It creates no commands and no mappings.

## Default config

```lua
{
  -- The agent: a command the prompt is appended to, or a function from the
  -- prompt to a command
  agent_cmd = { 'claude' },
  -- Function returning the servers to list agents in; nil for those of
  -- plex.projects when it is set up, else this nvim
  servers = nil,
}
```
