--- *plex.projects* One nvim server per workspace
---
--- MIT License Copyright (c) 2026 Paul Fesenmeier
---
--- ==============================================================================
---
--- Features:
---
--- - A list of projects: folders you work in, each with a name, added with
---   `:PlexProjectAdd` to a JSON file every nvim shares.
---
--- - One headless nvim server per workspace of each project, started when
---   needed. A workspace is a jj workspace or a git worktree; the project's
---   own folder is its `default` workspace, so a folder in no repo has just
---   that one.
---
--- - Moves your UI between workspaces with the built-in `:connect`, rather
---   than `:cd`, so every workspace keeps its own buffers, windows and
---   terminals.
---
--- - Creates and removes workspaces outside the repo, in
---   `<workspace_dir>/<project>/<workspace>`.
---
--- - Runs Lua in any workspace's server, with |PlexProjects.run()|.
---   |plex.agents| and |plex.explorer| are built on this.
---
--- - Pickers for workspaces and for folders to add.
---
--- # Concepts ~
---
--- - Label: how a workspace is shown and typed. The project name for its
---   `default` workspace, `<project>/<workspace>` otherwise (`nvim/feature`).
--- - Current project and workspace: the ones this nvim serves. The nvim you
---   started yourself serves none, so it goes by its cwd: a project's folder,
---   or a workspace under `<workspace_dir>/<project>/`.
--- - Connecting to a project whose folder is where you started nvim starts a
---   separate server for it, and leaves your own session idle behind it.
--- - `:detach` (built-in) drops the UI off a server without stopping it.
---
--- # Dependencies ~
---
--- Needs no other plex module and no other plugin.
---
--- - 'mini.pick', when set up, for the pickers. Otherwise they use
---   |vim.ui.select()|.
--- - `jj` or `git` for workspaces. A jj repo uses jj workspaces, any other
---   git repo git worktrees. In a folder in neither, a project has only its
---   `default` workspace.
---
--- # Setup ~
---
--- This module needs a setup with `require('plex.projects').setup({})`
--- (replace `{}` with your `config` table). It creates the global Lua table
--- `PlexProjects`, which you can use for scripting or manually (with
--- `:lua PlexProjects.*`), and the commands below.
---
--- See |PlexProjects.config| for `config` structure and default values.
---
--- Set it up early (not lazily) when a start screen lists projects: >lua
---
---   require('mini.starter').setup({
---     items = { PlexProjects.starter_items },
---   })
--- <
--- # Commands ~
---
--- - `:PlexProjectAdd [dir]` - add `dir` as a project named after its folder,
---   or pick a folder under home (up to 4 levels deep, skipping hidden
---   folders, `Library`, `node_modules`, folders inside a jj or git repo and
---   the personal folders at the top of home: `Desktop`, `Documents`,
---   `Downloads`, `Movies`, `Music`, `Pictures` and `Videos`). A project in
---   one of those can still be added by path. A name already in use gets its
---   parent folder prefixed (`work-api`).
--- - `:PlexProjectConnect <label>` - move the UI to that workspace, starting
---   its server if needed.
--- - `:PlexProjectStop[!] <label>` - stop that workspace's server, or every
---   one of a project given by name, and leave the UI where it is. Refused
---   while a server has unsaved changes; `!` discards them.
--- - `:PlexProjectQuit` - stop this server and move to the next running one,
---   or quit when there is none. See |PlexProjects.quit()|.
--- - `:PlexProjectRemove[!] <project>` - drop a project from the list,
---   stopping its servers. Nothing on disk is touched. `!` discards unsaved
---   changes in them. See |PlexProjects.remove()|.
--- - `:PlexProjectAddWorkspace[!] <label>` - create a workspace (see
---   |PlexProjects.add_workspace()|). With `!`, move the UI to it.
--- - `:PlexProjectRemoveWorkspace[!] <label>` - stop a workspace's server,
---   then forget it and delete its folder. `!` discards unsaved changes in
---   its server. See |PlexProjects.remove_workspace()|.
--- - `:PlexProjectVcs [label]` - show jjui (jj) or lazygit (git) in a
---   workspace, the current one by default, and move the UI there. See
---   |PlexProjects.open_vcs_ui()|.
---
--- The two workspace commands also take a bare workspace name, for one in the
--- current project: `:PlexProjectAddWorkspace login`.
---
--- # Mappings ~
---
--- The module creates no mappings. Suggested ones: >lua
---
---   vim.keymap.set('n', '<Leader>pa', function() PlexProjects.pick_add() end, { desc = 'Add project' })
---   vim.keymap.set('n', '<Leader>fw', function() PlexProjects.pick() end, { desc = 'Workspaces' })
---   vim.keymap.set('n', '<Leader>wq', function() PlexProjects.quit() end, { desc = 'Quit workspace' })
---   vim.keymap.set('n', '<Leader>gv', '<Cmd>PlexProjectVcs<CR>', { desc = 'jjui / lazygit' })
--- <
--- # Servers ~
---
--- Each server listens at nvim's own default address (|v:servername|): a
--- named pipe on Windows, a socket in nvim's private run folder elsewhere. So
--- it works the same on Windows, macOS and Linux, and only you can reach it.
--- As it starts, a server records that address in
--- `<server_dir>/<project>/<workspace>.json`; as it quits, it deletes the
--- record. A record whose server no longer answers is deleted when found.
---
--- On Windows a server shows no output in its terminals: a terminal opened in
--- one stays blank. Open terminals in the nvim you run yourself, and use WSL
--- for agents (|plex.agents|).
---@tag PlexProjects

local rpc = require('plex.internal.rpc')
local servers = require('plex.internal.servers')
local vcs = require('plex.internal.vcs')

local PlexProjects = {}
local H = {}

--- Module setup
---
---@param config table|nil Module config table. See |PlexProjects.config|.
---
---@usage >lua
---   require('plex.projects').setup() -- use default config
---   -- OR
---   require('plex.projects').setup({}) -- replace {} with your config table
--- <
PlexProjects.setup = function(config)
  _G.PlexProjects = PlexProjects
  PlexProjects.config = vim.tbl_extend('force', H.default_config, config or {})
  H.store_cache = {}
  H.pool = nil
  H.create_commands()
end

--- Module config
---
--- Default values:
---@eval return MiniDoc.afterlines_to_code(MiniDoc.current.eval_section)
---@text # Options ~
---
--- `store` - JSON file holding a list of `{ "name": ..., "path": ... }`.
--- `:PlexProjectAdd` appends to it, and it can be edited by hand. Every
--- server re-reads it when it changes, so a project added in one shows up in
--- all. Point it at a file in your dotfiles to keep the list with them.
---
--- `server_dir` - where running servers record their addresses, as
--- `<server_dir>/<project>/<ws>.json`. It must be the same in every nvim.
---
--- `workspace_dir` - new workspaces go in
--- `<workspace_dir>/<project>/<workspace>`, outside the repo, so they never
--- show up in its own file listings.
PlexProjects.config = {
  -- JSON list of projects that `:PlexProjectAdd` appends to
  --minidoc_replace_start store = <stdpath('data')>/projects.json,
  store = vim.fn.stdpath('data') .. '/projects.json',
  --minidoc_replace_end

  -- Where running servers record their addresses
  --minidoc_replace_start server_dir = <stdpath('state')>/plex/servers,
  server_dir = vim.fn.stdpath('state') .. '/plex/servers',
  --minidoc_replace_end

  -- Where new workspaces go
  --minidoc_replace_start workspace_dir = <stdpath('data')>/workspaces,
  workspace_dir = vim.fn.stdpath('data') .. '/workspaces',
  --minidoc_replace_end
}
--minidoc_afterlines_end

-- Projects -------------------------------------------------------------------

--- Every project, in the order it was added.
---@return { name: string, path: string }[]
PlexProjects.list = function()
  return vim.tbl_map(
    function(p) return { name = p.name, path = p.path } end,
    H.load_store().list
  )
end

--- The project and workspace this nvim is in, or nil outside any project.
--- A project server knows by its own record, whatever its cwd. Any other nvim
--- goes by cwd: a project's folder, or one of its workspaces under
--- `workspace_dir`. Read from the filesystem rather than jj or git, so it is
--- cheap enough for a statusline.
---@return { index: integer, name: string, path: string, workspace: string?, addr: string? }?
---   `index` is its place in |PlexProjects.list()|. `workspace` is nil in a
---   project whose folder is in no jj or git repo. `addr` is the address of
---   the workspace's server, its `default` one when `workspace` is nil, as
---   |PlexProjects.servers()| gives it, or nil when it is not running:
---   compare by it to tell whether a workspace is this one.
PlexProjects.current = function()
  local index = H.load_store()
  local found, ws
  local self_name, self_ws = H.self_server()
  if self_name then
    found, ws = index.by_name[self_name], self_ws
  else
    local cwd = vim.fn.resolve(vim.fn.getcwd())
    local ws_root = vim.fn.resolve(PlexProjects.config.workspace_dir)
    local parent = vim.fs.dirname(cwd)
    for _, p in ipairs(index.list) do
      if parent == ws_root .. '/' .. p.name then
        found, ws = p, vim.fs.basename(cwd)
        break
      elseif cwd == p.real then
        found, ws = p, 'default'
        break
      end
    end
  end
  if not found then return end
  local has_repo = vim.uv.fs_stat(found.path .. '/.jj')
    or vim.uv.fs_stat(found.path .. '/.git')
  return {
    index = found.index,
    name = found.name,
    path = found.path,
    workspace = (ws ~= 'default' or has_repo) and ws or nil,
    addr = H.sock_for(found.name, ws),
  }
end

--- Adds the folder at `path` to the projects, named after the folder. A name
--- already in use gets the parent folder prefixed, e.g. 'work-api'.
---@param path string
---@return string? name of the new or existing project
PlexProjects.add = function(path)
  path = vim.fs.normalize(vim.fn.fnamemodify(path, ':p'))
  local real = vim.fn.resolve(path)
  for _, p in ipairs(H.load_store().list) do
    if p.real == real then
      H.notify(("'%s' is already a project"):format(p.name))
      return p.name
    end
  end

  local name = vim.fs.basename(path)
  if H.find(name) then
    name = vim.fs.basename(vim.fs.dirname(path)) .. '-' .. name
  end
  local taken = ("name '%s' is taken: rename it in %s"):format(
    name,
    PlexProjects.config.store
  )
  if H.find(name) then return H.notify(taken, 'ERROR') end

  local added = H.update_store(function(stored)
    -- another nvim may have added it since the list above was read
    for _, p in ipairs(stored) do
      if p.name == name then return end
    end
    stored[#stored + 1] = { name = name, path = path }
    return stored
  end)
  if not added then return H.notify(taken, 'ERROR') end
  H.notify(("added '%s'"):format(name))
  return name
end

--- Removes project `name`, stopping every server it has running first; once
--- it is gone they could no longer be found. Nothing on disk is touched. The
--- project this nvim is in stays, and so does one with a server holding
--- unsaved changes, unless `force`.
---@param name string
---@param force boolean? discard unsaved changes in its servers
---@return boolean? true when removed
PlexProjects.remove = function(name, force)
  if not H.find(name) then return H.no_project(name) end
  local current = PlexProjects.current()
  if current and current.name == name then
    return H.notify(
      ("can't remove %s: this nvim is in it. Connect to another project first"):format(
        name
      ),
      'ERROR'
    )
  end
  local socks = vim.tbl_map(
    function(ws) return H.sock_for(name, ws) end,
    H.servers().running(name)
  )
  local stopped, why = H.servers().stop(socks, force)
  if not stopped then
    return H.notify(("can't remove %s: %s"):format(name, why), 'ERROR')
  end
  H.update_store(function(stored)
    return vim.tbl_filter(function(p) return p.name ~= name end, stored)
  end)
  return true
end

--- How a workspace is shown and typed: the project name for its `default`
--- workspace, `<project>/<workspace>` otherwise.
---@param name string
---@param ws string?
---@return string
PlexProjects.label = function(name, ws)
  if not ws or ws == 'default' then return name end
  return name .. '/' .. ws
end

-- Servers --------------------------------------------------------------------

--- 'running' when the server of workspace `ws` of project `name` is up. With
--- no `ws`, when any of the project's servers is.
---@param name string
---@param ws string?
---@return 'running'|'stopped'
PlexProjects.status = function(name, ws)
  local up
  if ws then
    up = H.servers().probe(H.sock_for(name, ws))
  else
    up = #H.servers().running(name) > 0
  end
  return up and 'running' or 'stopped'
end

--- Every running server, in project order and then workspace order, with
--- its address and its |PlexProjects.label()|. |plex.agents| looks for agents
--- in these.
---
--- Each server is checked to answer. With `opts.probe = false` it is not:
--- every server recorded in `server_dir` is listed, a dead one too, for a caller that
--- is about to send each a request anyway, which fails just as fast for one
--- that is gone (|PlexAgents.list()| says which answered).
---@param opts { probe: boolean? }?
---@return { project: string, workspace: string, addr: string, label: string }[]
PlexProjects.servers = function(opts)
  local probe = not (opts and opts.probe == false)
  local out = {}
  for _, p in ipairs(H.load_store().list) do
    for _, ws in ipairs(H.servers().running(p.name, probe)) do
      local w = H.workspace(p.name, ws)
      out[#out + 1] =
        { project = w.project, workspace = w.name, addr = w.addr, label = w.label }
    end
  end
  return out
end

--- Address of the server of workspace `ws` (default `default`) of project
--- `name`, starting it when it isn't running. Nil when the project or
--- workspace is unknown or the server didn't come up.
---@param name string
---@param ws string?
---@return string?
PlexProjects.ensure = function(name, ws)
  ws = ws or 'default'
  local project = H.find(name)
  if not project then return H.no_project(name) end
  local addr = H.sock_for(name, ws)
  if H.servers().probe(addr) then return addr end

  local path = project.path
  if ws ~= 'default' then
    local found = H.find_workspace(name, ws)
    if not found then return end
    path = found.path
  end
  return H.servers().start(name, ws, path)
end

--- Moves the UI to the server of workspace `ws` (default `default`) of
--- project `name`, starting it if needed. Does nothing more when that server
--- is this nvim.
---@param name string
---@param ws string?
---@param stop_current boolean? use `:connect!`, stopping the server left behind
PlexProjects.connect = function(name, ws, stop_current)
  local addr = PlexProjects.ensure(name, ws)
  if addr then rpc.connect(addr, stop_current) end
end

--- Stops the server of workspace `ws` of project `name`, or every server of
--- the project when `ws` is nil. Stops none while one has unsaved changes,
--- unless `force`.
---@param name string
---@param ws string?
---@param force boolean? discard unsaved changes
---@return boolean? true when stopped
PlexProjects.stop = function(name, ws, force)
  local all = ws and { ws } or H.servers().running(name)
  local socks = vim.tbl_filter(
    H.servers().probe,
    vim.tbl_map(function(w) return H.sock_for(name, w) end, all)
  )
  if #socks == 0 then
    return H.notify(
      ('%s is not running'):format(PlexProjects.label(name, ws)),
      'WARN'
    )
  end
  local stopped, why = H.servers().stop(socks, force)
  if not stopped then
    return H.notify(
      ("can't stop %s: %s"):format(PlexProjects.label(name, ws), why),
      'ERROR'
    )
  end
  return true
end

--- Closes this server, moving the UI to the next running one (in
--- |PlexProjects.servers()| order, wrapping) when there is one: `:connect!`
--- stops the server it leaves. With no other server running there is
--- nowhere to go, so it just quits. An nvim that is no project server moves
--- to the first.
PlexProjects.quit = function()
  local all = PlexProjects.servers()
  local self_name, self_ws = H.self_server()
  local here = 0
  for i, s in ipairs(all) do
    if s.project == self_name and s.workspace == self_ws then here = i end
  end
  -- One step, whatever the count: this closes a server, so a stray count must
  -- not skip past others
  local to = here < #all and here + 1 or 1
  local target = to ~= here and all[to]
  if not target then return vim.cmd('qa') end
  PlexProjects.connect(target.project, target.workspace, true)
end

--- Runs Lua chunk `code` in the server of workspace `ws` (default `default`)
--- of project `name`, with `args` as `...`, and returns its result. Runs it in
--- process when that server is this nvim. The result is nil when the server
--- is not running, does not answer within 2 seconds, or the chunk errors. Does
--- not start the server: see |PlexProjects.ensure()|.
---
--- With `on_done`, returns at once and passes the result to it later, on the
--- main loop, so a hung server can't freeze the editor. Without, waits; the
--- wait keeps the event loop running, so requests from other servers are
--- still answered meanwhile.
---@param name string
---@param ws string?
---@param code string Lua chunk, which gets `args` as `...`
---@param args any[]?
---@param on_done fun(result: any)?
---@return any
---@usage >lua
---   local cwd = PlexProjects.run('nvim', 'feature', 'return vim.fn.getcwd()')
--- <
PlexProjects.run = function(name, ws, code, args, on_done)
  return H.servers().run(H.sock_for(name, ws), code, args, on_done)
end

-- Workspaces -----------------------------------------------------------------

--- Version control system of project `name`: 'jj' when it is in a jj repo,
--- else 'git' when it is in a git repo, else nil. A colocated jj repo, which
--- is a git repo too, is 'jj'. A repo whose program is not installed counts
--- as none. Read from the filesystem, so it runs no program.
---@param name string
---@return 'jj'|'git'|nil
PlexProjects.vcs = function(name)
  local project = H.find(name)
  if not project then return end
  return vcs.at(project.path)
end

--- Workspaces of project `name`, the `default` one first: jj workspaces or
--- git worktrees. Nil when the project is unknown or in no repo.
---
--- Each is a `plex.Workspace`: >
---   {
---     project = 'nvim',        -- the project's name
---     name = 'feature',        -- `default` for the project's own folder
---     path = '/…/feature',     -- its folder; '' when jj names none
---     addr = '//./pipe/nvim.42.0', -- its server's address; nil when not running
---     label = 'nvim/feature',  -- see |PlexProjects.label()|
---   }
--- <
---@param name string
---@return plex.Workspace[]?
PlexProjects.workspaces = function(name) return H.workspaces_of({ name })[name] end

--- Creates workspace `ws` for project `name` at
--- `<workspace_dir>/<name>/<ws>`. With jj, its working copy sits on the same
--- parent as the project's own. With git, it is a worktree on branch `ws`
--- (spaces become dashes), made from the project's HEAD unless it exists.
---@param name string
---@param ws string
---@return string? path of the new workspace
PlexProjects.add_workspace = function(name, ws)
  local project = H.find(name)
  if not project then return H.no_project(name) end
  -- the name is also a folder name, so it can't nest or hide
  if ws == '' or ws == 'default' or ws:find('[/\\]') or ws:find('^%.') then
    local why =
      "use a name with no '/' that doesn't start with '.' and isn't 'default'"
    return H.notify(
      ("'%s' is not a valid workspace name: %s"):format(ws, why),
      'ERROR'
    )
  end
  local kind = PlexProjects.vcs(name)
  if not kind then
    local fix = ('run `jj git init` or `git init` in %s'):format(
      vim.fn.fnamemodify(project.path, ':~')
    )
    return H.notify(
      ('%s is not in a jj or git repo, so it has no workspaces: %s'):format(
        name,
        fix
      ),
      'ERROR'
    )
  end
  local path = vim.fs.joinpath(PlexProjects.config.workspace_dir, name, ws)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  local ok, err = vcs[kind].add(project.path, ws, path)
  if not ok then return H.notify(err, 'ERROR') end
  return path
end

--- Deletes workspace `ws` of project `name`: stops its server, and any
--- agents in it, then forgets it and deletes its folder. With jj its commit
--- is kept, with every change in its folder recorded first; with git its
--- branch is, and a worktree with uncommitted changes is refused before
--- anything stops. Refuses `default`, which is the project's own folder, the
--- workspace this nvim is in, and, unless `force`, one whose server has
--- unsaved changes.
---@param name string
---@param ws string
---@param force boolean? discard unsaved changes in its server
---@return boolean? true when removed
PlexProjects.remove_workspace = function(name, ws, force)
  local refuse = function(why)
    H.notify(
      ("can't remove %s: %s"):format(PlexProjects.label(name, ws), why),
      'ERROR'
    )
  end
  if ws == 'default' then return refuse('it is the project folder') end
  local current = PlexProjects.current()
  if current and current.name == name and current.workspace == ws then
    return refuse('this nvim is in it. Connect to another workspace first')
  end
  local found = H.find_workspace(name, ws)
  if not found then return end
  -- jj names no folder for a workspace whose folder is gone
  local exists = found.path ~= '' and vim.uv.fs_stat(found.path) ~= nil
  -- never delete the project folder or a folder holding it
  local real = function(p) return vim.fs.normalize(vim.fn.resolve(p)) .. '/' end
  if exists and vim.startswith(real(H.find(name).path), real(found.path)) then
    return refuse('its folder holds the project')
  end
  local kind = PlexProjects.vcs(name)
  if exists then
    local dirty, err = vcs[kind].dirty(found.path)
    if dirty == nil then return refuse(err) end
    if dirty then
      return refuse('it has uncommitted changes. Commit or stash them first')
    end
  end

  local sock = H.sock_for(name, ws)
  if H.servers().probe(sock) then
    local stopped, why = H.servers().stop({ sock }, force)
    if not stopped then return refuse(why) end
  end
  local path = exists and found.path or nil
  local ok, err = vcs[kind].remove(H.find(name).path, ws, path)
  if not ok then return H.notify(err, 'ERROR') end
  -- the folder may already be gone, which is fine
  if
    exists
    and vim.uv.fs_stat(found.path)
    and vim.fn.delete(found.path, 'rf') ~= 0
  then
    local msg = 'forgot %s but failed to delete %s: delete it by hand'
    return H.notify(msg:format(PlexProjects.label(name, ws), found.path), 'ERROR')
  end
  return true
end

--- Switches the server of workspace `ws` (default `default`) of project
--- `name` to its first running `jjui` terminal (`lazygit` in a git repo),
--- starting one if there is none, then moves the UI there.
---@param name string
---@param ws string?
PlexProjects.open_vcs_ui = function(name, ws)
  ws = ws or 'default'
  local kind = PlexProjects.vcs(name)
  if not kind then
    return H.notify(
      ('%s is not in a jj or git repo, so there is nothing for jjui or lazygit to show'):format(
        name
      ),
      'WARN'
    )
  end
  local prog = vcs[kind].ui
  if vim.fn.executable(prog) == 0 then
    return H.notify(('`%s` is not installed'):format(prog), 'WARN')
  end
  if not PlexProjects.ensure(name, ws) then return end
  if not PlexProjects.run(name, ws, H.code_show_ui, { prog }) then
    return H.notify(
      ('failed to open %s in %s'):format(prog, PlexProjects.label(name, ws)),
      'ERROR'
    )
  end
  PlexProjects.connect(name, ws)
end

-- Pickers --------------------------------------------------------------------

--- Picks a workspace of any project and moves the UI to it.
PlexProjects.pick = function()
  local items = {}
  local all = H.all_workspaces()
  for _, p in ipairs(PlexProjects.list()) do
    for _, w in ipairs(all[p.name] or { { name = 'default', path = p.path } }) do
      local running = PlexProjects.status(p.name, w.name) == 'running'
      local text = ('%s  %-24s  %s'):format(
        running and '●' or '○',
        PlexProjects.label(p.name, w.name),
        vim.fn.fnamemodify(w.path, ':~')
      )
      items[#items + 1] = { project = p.name, workspace = w.name, text = text }
    end
  end
  local choose = function(item)
    if item then
      vim.schedule(function() PlexProjects.connect(item.project, item.workspace) end)
    end
  end
  if not H.has_pick() then return H.ui_select(items, 'Workspaces', choose) end
  MiniPick.start({ source = { name = 'Workspaces', items = items, choose = choose } })
end

--- Picks a folder under home and adds it as a project. The list goes 4
--- levels deep and leaves out hidden folders, `Library`, `node_modules`,
--- anything inside a jj or git repo (the repo itself is listed) and the
--- personal folders at the top of home (`Documents`, `Pictures`, ...), as
--- on macOS reading those asks for permission. |PlexProjects.add()| takes
--- any folder.
PlexProjects.pick_add = function()
  local home = vim.uv.os_homedir()
  local items = H.home_folders(home)
  local choose = function(item)
    if item then vim.schedule(function() PlexProjects.add(item.path) end) end
  end
  if not H.has_pick() then return H.ui_select(items, 'Add project', choose) end
  MiniPick.start({
    source = { name = 'Add project', cwd = home, items = items, choose = choose },
  })
end

--- Items for 'mini.starter', one per project in the `Projects` section,
--- moving the UI to its `default` workspace.
---@return table[]
PlexProjects.starter_items = function()
  return vim.tbl_map(function(p)
    return {
      name = p.name,
      action = function() PlexProjects.connect(p.name) end,
      section = 'Projects',
    }
  end, PlexProjects.list())
end

-- Helper data ================================================================

H.default_config = vim.deepcopy(PlexProjects.config)

-- The store as last read, see `H.load_store()`
H.store_cache = {}

-- How deep |PlexProjects.pick_add()| looks for folders under home
H.home_depth = 4

-- Folders anywhere under home that |PlexProjects.pick_add()| neither lists
-- nor enters
H.home_skip = { Library = true, node_modules = true }

-- Folders at the top of home that |PlexProjects.pick_add()| neither lists
-- nor enters: projects rarely live there, and on macOS reading them asks for
-- permission (Photos, Documents, ...) every time
H.home_skip_top = {
  Desktop = true,
  Documents = true,
  Downloads = true,
  Movies = true,
  Music = true,
  Pictures = true,
  Videos = true,
}

-- Lua run inside a server. Each gets its arguments as `...`.

-- Shows the first running terminal of program `prog`. Failing that, one a
-- session restored but nobody has entered yet: such a buffer keeps its
-- `term://` name but is no terminal until shown, and showing it starts the
-- program. Starts a new one when there is neither. Matches names ending in
-- `:<prog>`, as `:term <prog>` makes, or `/<prog>`, as a full path makes.
H.code_show_ui = [[
  local prog = ...
  local function is_ui(b)
    return vim.api.nvim_buf_get_name(b):match('^term://.*[:/]' .. vim.pesc(prog) .. '$')
  end
  local bufs = vim.api.nvim_list_bufs()
  for _, b in ipairs(bufs) do
    if vim.bo[b].buftype == 'terminal' and is_ui(b) and vim.fn.jobwait({ vim.bo[b].channel }, 0)[1] == -1 then
      vim.cmd.buffer(b)
      return b
    end
  end
  for _, b in ipairs(bufs) do
    if vim.bo[b].buftype == '' and vim.bo[b].buflisted and is_ui(b) then
      vim.cmd.buffer(b)
      return b
    end
  end
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_call(buf, function() vim.fn.jobstart(prog, { term = true }) end)
  vim.cmd.buffer(buf)
  return buf
]]

-- Helper functionality =======================================================

-- Settings -------------------------------------------------------------------
H.create_commands = function()
  local command = function(name, rhs, opts)
    vim.api.nvim_create_user_command(name, rhs, opts)
  end

  command('PlexProjectAdd', function(o)
    if o.args == '' then return PlexProjects.pick_add() end
    PlexProjects.add(o.args)
  end, {
    nargs = '?',
    complete = 'dir',
    desc = 'Add a folder as a project; picks one under home when none is given',
  })

  command(
    'PlexProjectConnect',
    function(o) PlexProjects.connect(H.parse_label(o.args)) end,
    {
      nargs = 1,
      complete = H.complete_labels,
      desc = 'Move the UI to a workspace, starting its server if needed',
    }
  )

  command('PlexProjectStop', function(o)
    -- a bare project name stops all of its servers
    local name, ws = H.parse_label(o.args)
    PlexProjects.stop(name, o.args:find('/') and ws or nil, o.bang)
  end, {
    nargs = 1,
    bang = true,
    complete = function()
      local out = vim.tbl_map(function(p) return p.name end, PlexProjects.list())
      for _, s in ipairs(PlexProjects.servers()) do
        if s.workspace ~= 'default' then
          out[#out + 1] = PlexProjects.label(s.project, s.workspace)
        end
      end
      return out
    end,
    desc = "Stop a project's servers, or one workspace's; with ! discard unsaved changes",
  })

  command('PlexProjectQuit', function() PlexProjects.quit() end, {
    desc = 'Stop this server, moving the UI to the next running one',
  })

  command('PlexProjectRemove', function(o)
    if PlexProjects.remove(o.args, o.bang) then
      H.notify(("removed '%s'"):format(o.args))
    end
  end, {
    nargs = 1,
    bang = true,
    complete = function()
      return vim.tbl_map(function(p) return p.name end, PlexProjects.list())
    end,
    desc = 'Drop a project from the list, stopping its servers; with ! discard unsaved changes',
  })

  command('PlexProjectAddWorkspace', function(o)
    local name, ws = H.parse_ws_arg(o.args)
    if not name then return end
    if not PlexProjects.add_workspace(name, ws) then return end
    if o.bang then return PlexProjects.connect(name, ws) end
    H.notify(('created %s'):format(PlexProjects.label(name, ws)))
  end, {
    nargs = 1,
    bang = true,
    complete = function()
      return vim.tbl_map(function(p) return p.name .. '/' end, PlexProjects.list())
    end,
    desc = 'Create a workspace; with ! move the UI to it',
  })

  command('PlexProjectRemoveWorkspace', function(o)
    local name, ws = H.parse_ws_arg(o.args)
    if not name then return end
    if PlexProjects.remove_workspace(name, ws, o.bang) then
      H.notify(('removed %s'):format(PlexProjects.label(name, ws)))
    end
  end, {
    nargs = 1,
    bang = true,
    complete = function()
      local out = {}
      local all = H.all_workspaces()
      for _, p in ipairs(PlexProjects.list()) do
        for _, w in ipairs(all[p.name] or {}) do
          if w.name ~= 'default' then
            out[#out + 1] = PlexProjects.label(p.name, w.name)
          end
        end
      end
      return out
    end,
    desc = 'Delete a workspace, stopping its server; with ! discard unsaved changes',
  })

  command('PlexProjectVcs', function(o)
    local name, ws
    if o.args ~= '' then
      name, ws = H.parse_label(o.args)
    else
      local current = PlexProjects.current()
      if not current then
        return H.notify('this nvim is in no project: name a workspace', 'ERROR')
      end
      name, ws = current.name, current.workspace
    end
    PlexProjects.open_vcs_ui(name, ws)
  end, {
    nargs = '?',
    complete = H.complete_labels,
    desc = 'Show jjui or lazygit in a workspace, and move the UI there',
  })
end

-- Projects -------------------------------------------------------------------
-- The record of workspace `ws` (default `default`) of project `name`, see
-- |PlexProjects.workspaces()|
---@class plex.Workspace
---@field project string
---@field name string `default` for the project's own folder
---@field path string? its folder; nil when not known
---@field addr string? its server's address; nil when it is not running
---@field label string
H.workspace = function(name, ws, path)
  ws = ws or 'default'
  return {
    project = name,
    name = ws,
    path = path,
    addr = H.sock_for(name, ws),
    label = PlexProjects.label(name, ws),
  }
end

-- Project `name` as the store index holds it, or nil. Not a copy.
H.find = function(name) return H.load_store().by_name[name] end

H.no_project = function(name)
  H.notify(
    ("no project named '%s'. Add it with :PlexProjectAdd"):format(name),
    'ERROR'
  )
end

-- The store, read and checked once each time it changes (keyed by its
-- mtime and size): its projects in order, with their paths normalized, and by
-- name. A project whose folder is already listed is left out quietly, one
-- whose name is taken or with no name or path with a warning, once.
---@class plex.StoreIndex
---@field key string?
---@field list { index: integer, name: string, path: string, real: string }[]
---@field by_name table<string, { index: integer, name: string, path: string, real: string }>
H.load_store = function()
  local store = PlexProjects.config.store
  local stat = vim.uv.fs_stat(store)
  local key = stat
    and ('%d:%d:%d'):format(stat.mtime.sec, stat.mtime.nsec, stat.size)
  if H.store_cache.list and H.store_cache.key == key then return H.store_cache end

  local index = { key = key, list = {}, by_name = {} }
  local real_seen, problems = {}, {}
  for i, p in ipairs(stat and H.read_store() or {}) do
    if
      type(p) ~= 'table'
      or type(p.name) ~= 'string'
      or type(p.path) ~= 'string'
    then
      problems[#problems + 1] = ('entry %d has no name or path'):format(i)
    else
      local path = vim.fs.normalize(p.path)
      local real = vim.fn.resolve(path)
      if index.by_name[p.name] then
        problems[#problems + 1] = ("'%s' is used twice"):format(p.name)
      elseif not real_seen[real] then
        real_seen[real] = true
        local entry =
          { index = #index.list + 1, name = p.name, path = path, real = real }
        index.list[#index.list + 1] = entry
        index.by_name[p.name] = entry
      end
    end
  end
  if #problems > 0 then
    H.notify(
      ('%s: %s; ignored those'):format(store, table.concat(problems, ', ')),
      'WARN'
    )
  end
  H.store_cache = index
  return index
end

-- The store as it is on disk now: its decoded list, unchecked, or {} after a
-- warning when it is not a JSON list
H.read_store = function()
  local store = PlexProjects.config.store
  if not vim.uv.fs_stat(store) then return {} end
  local ok, decoded =
    pcall(vim.json.decode, table.concat(vim.fn.readfile(store), '\n'))
  if not ok or type(decoded) ~= 'table' then
    H.notify(
      ('%s is not a JSON list of projects: fix or delete it'):format(store),
      'WARN'
    )
    return {}
  end
  return decoded
end

-- Changes the store: `fn` gets the list as it is on disk right now and
-- returns the new one, or nil to leave it. Every nvim shares the file, so it
-- is read again here rather than from the cache, and replaced whole by a
-- rename, so a reader never sees half of it. Writes through a link to the
-- file it points at, e.g. one in your dotfiles. True when written.
H.update_store = function(fn)
  local list = fn(H.read_store())
  if not list then return false end
  local store = vim.fn.resolve(PlexProjects.config.store)
  vim.fn.mkdir(vim.fs.dirname(store), 'p')
  local tmp = ('%s.%d.tmp'):format(store, vim.fn.getpid())
  local lines = vim.split(vim.json.encode(list, { indent = '  ' }), '\n')
  local ok = vim.fn.writefile(lines, tmp) == 0 and vim.uv.fs_rename(tmp, store)
  H.store_cache = {}
  if not ok then
    os.remove(tmp)
    H.notify(("couldn't write %s"):format(store), 'ERROR')
    return false
  end
  return true
end

-- Splits a label into project and workspace
H.parse_label = function(label)
  local name, ws = label:match('^([^/]+)/(.+)$')
  if name then return name, ws end
  return label, 'default'
end

-- Project and workspace of a workspace command's argument: a label
-- `<project>/<workspace>`, or a bare workspace name in the current project
H.parse_ws_arg = function(arg)
  if arg:find('/') then return H.parse_label(arg) end
  local current = PlexProjects.current()
  if not current then
    return H.notify(
      ("this nvim is in no project: name the workspace '<project>/%s'"):format(arg),
      'ERROR'
    )
  end
  return current.name, arg
end

-- Labels of every workspace of every project, for command completion
H.complete_labels = function()
  local out = {}
  local all = H.all_workspaces()
  for _, p in ipairs(PlexProjects.list()) do
    for _, w in ipairs(all[p.name] or { { name = 'default' } }) do
      out[#out + 1] = PlexProjects.label(p.name, w.name)
    end
  end
  return out
end

-- Servers --------------------------------------------------------------------

-- The pool of servers recorded in `server_dir`, made again when it changes
H.servers = function()
  local dir = PlexProjects.config.server_dir
  if not H.pool or H.pool.dir ~= dir then H.pool = servers.new(dir, H.notify) end
  return H.pool
end

-- Address of the server of workspace `ws` of project `name` as recorded, or
-- nil when it has none
H.sock_for = function(name, ws) return H.servers().addr(name, ws) end

-- Project and workspace this process serves, or nil when it is no project
-- server (the nvim you started yourself)
H.self_server = function()
  local name, ws = H.servers().serving()
  if name and H.find(name) then return name, ws end
end

-- Workspaces -----------------------------------------------------------------

-- Workspaces of each project in `names` that is in a repo, by name, asking
-- every repo at once (see `vcs.list()`). Says why for each that fails.
H.workspaces_of = function(names)
  local repos = {}
  for _, name in ipairs(names) do
    local kind = PlexProjects.vcs(name)
    if kind then repos[name] = { kind = kind, root = H.find(name).path } end
  end
  local lists, errors = vcs.list(repos)
  for _, err in pairs(errors) do
    H.notify(err, 'ERROR')
  end
  for name, list in pairs(lists) do
    lists[name] = vim.tbl_map(
      function(w) return H.workspace(name, w.name, w.path) end,
      list
    )
  end
  return lists
end

-- Workspaces of every project, as `H.workspaces_of()` gives them
H.all_workspaces = function()
  local names = vim.tbl_map(function(p) return p.name end, PlexProjects.list())
  return H.workspaces_of(names)
end

-- Workspace `ws` of project `name`, or nil after saying it has none
H.find_workspace = function(name, ws)
  local found = vim
    .iter(PlexProjects.workspaces(name) or {})
    :find(function(w) return w.name == ws end)
  if not found then
    H.notify(("%s has no workspace '%s'"):format(name, ws), 'ERROR')
  end
  return found
end

-- Pickers --------------------------------------------------------------------

-- 'mini.pick' when it is set up, else `vim.ui.select()`
H.has_pick = function() return rawget(_G, 'MiniPick') ~= nil end

-- Asks for one of `items` (each with a `text`) with `vim.ui.select()`, and
-- passes it to `choose`, unless nothing was picked
H.ui_select = function(items, prompt, choose)
  if #items == 0 then return H.notify(('nothing to pick for %s'):format(prompt)) end
  local opts = { prompt = prompt, format_item = function(item) return item.text end }
  vim.ui.select(items, opts, function(item)
    if item then choose(item) end
  end)
end

-- Folders under `home` that could be projects, as picker items. A jj or git
-- repo is listed but not entered: its own folders are rarely projects, and
-- its build output would crowd the list.
H.home_folders = function(home)
  local items = {}
  local walk
  walk = function(rel, depth)
    local dir = rel == '' and home or vim.fs.joinpath(home, rel)
    for name, kind in vim.fs.dir(dir) do
      local skip = kind ~= 'directory'
        or name:sub(1, 1) == '.'
        or H.home_skip[name]
        or (rel == '' and H.home_skip_top[name])
      if not skip then
        local sub = rel == '' and name or (rel .. '/' .. name)
        local path = vim.fs.joinpath(home, sub)
        items[#items + 1] = { text = '~/' .. sub, path = path }
        local repo = vim.uv.fs_stat(path .. '/.git')
          or vim.uv.fs_stat(path .. '/.jj')
        if depth < H.home_depth and not repo then walk(sub, depth + 1) end
      end
    end
  end
  walk('', 1)
  table.sort(items, function(a, b) return a.text < b.text end)
  return items
end

-- Utilities ------------------------------------------------------------------
H.notify = function(msg, level)
  vim.notify('projects: ' .. msg, vim.log.levels[level or 'INFO'])
end

--- @private exported for 'tests/test_projects.lua'
PlexProjects.H = H

return PlexProjects
