# plex

Run coding agents side by side, each in its own workspace (a jj workspace
or git worktree), and see what all of them are doing from one Neovim.

![The explorer: projects, then a project's workspaces, then the agents in one, then every agent at once](https://raw.githubusercontent.com/pfesenmeier/plex.nvim/assets/explorer.gif)

> [!WARNING]
> Under active development: expect breaking changes. A stable version will
> be published sometime after the Neovim 0.13 release.

> [!IMPORTANT]
> Needs Neovim 0.12 or later. On Windows, plex.projects, plex.term and
> plex.termlink run natively; plex.agents and plex.explorer need WSL, as a
> workspace server there shows no output in its terminals. Agent states from
> Claude Code need Claude Code 2.1.326 or later.

## Quick start

1. Install it, e.g. with `vim.pack`:

   ```lua
   vim.pack.add({ 'https://github.com/pfesenmeier/plex.nvim' })
   ```

2. Set it up in your config (not lazily, see [below](#setup)):

   ```lua
   require('plex.projects').setup()
   require('plex.term').setup()

   local explorer = require('plex.explorer')
   vim.keymap.set('n', '<Leader>ep', explorer.open, { desc = 'Projects' })
   vim.keymap.set('n', '<Leader>ew', explorer.open_workspaces, { desc = 'Workspaces' })
   vim.keymap.set('n', '<Leader>ea', explorer.open_agents, { desc = 'Agents' })
   ```

3. Add a project: `:PlexProjectAdd ~/code/app`, or `:PlexProjectAdd` alone to
   pick a folder.

4. Press `<Leader>ep`, move to the project and press `l` to see its
   workspaces. Add a line `login/fix the login bug` and press `=`: plex
   creates workspace `login` and starts Claude Code in it with that prompt.

5. Watch it work. Each agent shows its state (`∿` working, `⏸` waiting for
   you, `●` done) in the explorer, and you get a notification when it needs
   you. `<CR>` on an agent takes you to its terminal.

   ![Adding a line to the workspaces pane and pressing = creates the workspace and starts an agent there](https://raw.githubusercontent.com/pfesenmeier/plex.nvim/assets/create.gif)

Each workspace runs in its own Neovim in the background, and your UI moves
between them with the built-in `:connect`, so every workspace keeps its own
buffers, windows and terminals.

## Modules

Each module is set up on its own, in the style of
[mini.nvim](https://github.com/nvim-mini/mini.nvim).

| Module | What it does | Overview | Help |
| --- | --- | --- | --- |
| plex.projects | Projects, their workspaces, and an nvim server for each | [README](readmes/plex-projects.md) | [Help](doc/plex-projects.txt) |
| plex.agents | Start, list and stop agents in this nvim or any workspace | [README](readmes/plex-agents.md) | [Help](doc/plex-agents.txt) |
| plex.explorer | Floating panes to see and edit projects, workspaces and agents | [README](readmes/plex-explorer.md) | [Help](doc/plex-explorer.txt) |
| plex.term | Agent state in terminal buffers: tabline icons and notifications | [README](readmes/plex-term.md) | [Help](doc/plex-term.txt) |
| plex.termlink | Clickable links in terminal buffers | [README](readmes/plex-termlink.md) | [Help](doc/plex-termlink.txt) |

`plex.explorer` needs `plex.projects` and `plex.agents`. `plex.agents`
stands alone, in this nvim, and finds agents in every workspace when
`plex.projects` is set up. Agent states need `plex.term`. The rest stand
alone.

## Agents

Claude Code by default. Any other agent works, one kind at a time: set
`agent_cmd` (see [plex.agents](readmes/plex-agents.md#agents)). An agent
shows its state when it reports it through the
[agent status protocol](readmes/plex-term.md#protocol), as Claude Code does
from 2.1.326.

## Setup

Set up `plex.projects` and `plex.term` in your config itself, not lazily:
every workspace's Neovim loads the same config, and needs them to report and
find agents.

Other plugin managers:

```lua
-- mini.deps
MiniDeps.add('pfesenmeier/plex.nvim')

-- lazy.nvim
{ 'pfesenmeier/plex.nvim', lazy = false }
```

Optional tools:

- `jj` or `git` for workspaces. A folder in neither has only its own.
- [mini.pick](https://github.com/nvim-mini/mini.pick) for the pickers;
  `vim.ui.select()` otherwise.
- `jjui` or `lazygit` for `J` in the explorer.

## Agent skills

Two [agent skills](skills/README.md) for a coding agent running in a Neovim
terminal: `nvim-run` runs tests and builds in a terminal you can watch, and
`nvim-state` reads your editor's buffers, selection and diagnostics.

To install them, paste this into your agent:

```text
Install the agent skills nvim-run and nvim-state from the skills/ folder of
https://github.com/pfesenmeier/plex.nvim into your user-level skills folder.

1. Find plex.nvim's skills/ folder. If Neovim has plex.nvim installed as a
   plugin, use its copy, so the skills update with the plugin. This prints
   <copy>/skills/nvim-run/SKILL.md, or nothing:
     nvim --headless -c 'lua io.write(vim.api.nvim_get_runtime_file("skills/nvim-run/SKILL.md", false)[1] or "")' +q
   If it prints nothing, clone the repo and use its skills/ folder:
     git clone --depth 1 https://github.com/pfesenmeier/plex.nvim ~/.local/share/plex.nvim
2. Symlink the nvim-run and nvim-state folders from that skills/ folder into
   your skills folder, creating it if needed. If something of that name is
   already there, show me what it is and ask before replacing it.
3. Check that each linked folder has a SKILL.md and an executable script
   (nvim-run, nvim-state), and tell me where you installed them and whether
   I need to restart you to load them.
```

## Principles

- **Modules.** Each is one file under `lua/plex/`, and everything it does is
  a function you can call (`:lua PlexProjects.pick()`). Helpers they share
  live under `lua/plex/internal/`: no setup, no global, no docs.
- **Setup.** `setup()` creates a global named after the module
  (`PlexProjects`, `PlexTerm`, ...) and merges your options over the
  defaults documented as `config`, e.g. `:h PlexProjects.config`.
- **Mappings.** No global mappings; each module suggests some. Mappings in a
  module's own buffers never replace one you made.
- **Colors.** Built-in highlight groups only, so your color scheme applies.

How the Neovims talk to each other: see the
[explorer's architecture](readmes/plex-explorer.md#architecture).

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) and [CHANGELOG.md](CHANGELOG.md).
