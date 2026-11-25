-- Sessionizer: pick a project from ~/.config/workspaces or an open session and
-- switch to it, creating the project's session first if it doesn't exist.
--
-- Each line of the workspaces file is one of:
--   /path/to/root      every directory directly inside root (globs allowed,
--                      e.g. ~/[Dd]eveloper)
--   @/path/to/project  that one project
--   # comment          ignored, as are blank lines
-- A leading ~ means the home directory.
--
-- No processes are started: directories are listed through a terminal
-- block's list_dir method, which the Rex server answers itself.

local M = {}

local home = os.getenv("HOME")
local workspaces_file = home .. "/.config/workspaces"
local history_file = home .. "/.local/state/rex-sessionizer-history"
local default_workspaces = { home .. "/[Dd]eveloper", home .. "/[Ww]ork" }
local terminal_creator = "com.superlogical.terminal"
local history_size = 50

-- Helpers --------------------------------------------------------------------

local function lines(text)
  local out = {}
  for line in (text or ""):gmatch("[^\n]+") do
    out[#out + 1] = line
  end
  return out
end

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function expand_home(path)
  if path == "~" then
    return home
  end
  if path:sub(1, 2) == "~/" then
    return home .. path:sub(2)
  end
  return path
end

local function strip_slash(path)
  return path == "/" and path or (path:gsub("/+$", ""))
end

local function basename(path)
  return path:match("([^/]+)/*$") or path
end

local function dirname(path)
  return path:match("^(.*)/[^/]+/*$") or ""
end

local function tildify(path)
  if path == home or path:sub(1, #home + 1) == home .. "/" then
    return "~" .. path:sub(#home + 1)
  end
  return path
end

local function is_inside(path, dir)
  return path == dir or path:sub(1, #dir + 1) == dir .. "/"
end

-- Convert a shell glob segment (*, ?, [abc], [!abc]) to an anchored Lua pattern.
local function glob_to_pattern(glob)
  local out, i = { "^" }, 1
  while i <= #glob do
    local c = glob:sub(i, i)
    if c == "*" then
      out[#out + 1] = ".*"
    elseif c == "?" then
      out[#out + 1] = "."
    elseif c == "[" then
      local close = glob:find("]", i + 2, true)
      if close then
        local set = glob:sub(i + 1, close - 1):gsub("^!", "^"):gsub("%%", "%%%%")
        out[#out + 1] = "[" .. set .. "]"
        i = close
      else
        out[#out + 1] = "%["
      end
    else
      out[#out + 1] = c:gsub("%W", "%%%0")
    end
    i = i + 1
  end
  out[#out + 1] = "$"
  return table.concat(out)
end

local function has_glob(segment)
  return segment:find("[%*%?%[]") ~= nil
end

-- Server state ---------------------------------------------------------------

-- One snapshot per picker run, so the server is asked about each thing once.
local function snapshot()
  local current = rex.session.view({})
  local state = {
    current_id = current and current.session_id,
    sessions = {}, -- { session_id, label, cwds = { ... } } in server order
    lister = nil, -- { session_id, block_id } of a terminal for list_dir
  }

  for _, session in ipairs((rex.call("session.list") or {}).sessions or {}) do
    local entry = { session_id = session.session_id, label = session.label, cwds = {} }
    local seen_cwds = {}
    local view = session.session_id == state.current_id and current
      or rex.call("session.view", { session_id = session.session_id })

    for _, window in ipairs((view or {}).windows or {}) do
      for _, layer in ipairs(window.layers or {}) do
        for _, block in ipairs(layer.blocks or {}) do
          if block.creator_name == terminal_creator then
            local target = { session_id = session.session_id, block_id = block.block_id }
            -- Prefer a terminal in the current session for listing.
            local lister = state.lister
            if not lister or (session.session_id == state.current_id and lister.session_id ~= state.current_id) then
              state.lister = target
            end
            local proc = rex.call("block.method", {
              session_id = session.session_id,
              block_id = block.block_id,
              method = "process",
            })
            if proc then
              for _, p in ipairs({ proc.foreground or {}, unpack(proc.ancestors or {}) }) do
                if p.cwd and not seen_cwds[p.cwd] then
                  seen_cwds[p.cwd] = true
                  entry.cwds[#entry.cwds + 1] = p.cwd
                end
              end
            end
          end
        end
      end
    end
    state.sessions[#state.sessions + 1] = entry
  end
  return state
end

-- Subdirectories of `path` (hidden ones included), or nil if it isn't a
-- readable directory.
local function list_dir(state, path)
  if not state.lister then
    rex.log("warn", "sessionizer: no terminal block to list directories with")
    return nil
  end
  local result = rex.call("block.method", {
    session_id = state.lister.session_id,
    block_id = state.lister.block_id,
    method = "list_dir",
    args = { path = path },
  })
  if not result or result.status ~= "ok" then
    return nil
  end
  local names = {}
  for _, entry in ipairs(result.entries or {}) do
    names[#names + 1] = entry.name
  end
  return names
end

local function is_dir(state, path)
  return list_dir(state, path) ~= nil
end

-- Expand a path that may contain glob segments into existing directories.
local function expand_glob(state, pattern)
  if not has_glob(pattern) then
    return is_dir(state, pattern) and { pattern } or {}
  end
  local paths = { "" }
  for segment in pattern:gmatch("[^/]+") do
    local next_paths = {}
    for _, base in ipairs(paths) do
      local dir = base == "" and "/" or base
      if has_glob(segment) then
        local lua_pattern = glob_to_pattern(segment)
        local names = list_dir(state, dir) or {}
        table.sort(names)
        for _, name in ipairs(names) do
          if name:match(lua_pattern) and (name:sub(1, 1) ~= "." or segment:sub(1, 1) == ".") then
            next_paths[#next_paths + 1] = base .. "/" .. name
          end
        end
      else
        next_paths[#next_paths + 1] = base .. "/" .. segment
      end
    end
    paths = next_paths
  end
  local found = {}
  for _, path in ipairs(paths) do
    if is_dir(state, path) then
      found[#found + 1] = path
    end
  end
  return found
end

-- Projects -------------------------------------------------------------------

local function read_workspaces()
  local file = io.open(workspaces_file, "r")
  if not file then
    file = io.open(workspaces_file, "w")
    if file then
      file:write(table.concat(default_workspaces, "\n"), "\n")
      file:close()
    end
    return default_workspaces
  end
  local text = file:read("*a")
  file:close()
  return lines(text)
end

local function projects(state)
  local found, seen = {}, {}
  local function add(path)
    path = strip_slash(path)
    if not seen[path] then
      seen[path] = true
      found[#found + 1] = path
    end
  end

  for _, raw in ipairs(read_workspaces()) do
    local line = trim(raw)
    if line == "" or line:sub(1, 1) == "#" then
      -- skip
    elseif line:sub(1, 1) == "@" then
      for _, path in ipairs(expand_glob(state, strip_slash(expand_home(trim(line:sub(2)))))) do
        add(path)
      end
    else
      for _, root in ipairs(expand_glob(state, strip_slash(expand_home(line)))) do
        local names = list_dir(state, root) or {}
        table.sort(names)
        for _, name in ipairs(names) do
          if name:sub(1, 1) ~= "." then
            add(root .. "/" .. name)
          end
        end
      end
    end
  end
  return found
end

local function clean_label(name)
  return (name:gsub("%.", "-"))
end

-- Session labels for each project. A folder name is used on its own unless two
-- projects share it, in which case the parent folder is prepended
-- (e.g. Work/api and Developer/api).
local function project_labels(paths)
  local count = {}
  for _, path in ipairs(paths) do
    local name = basename(path)
    count[name] = (count[name] or 0) + 1
  end
  local labels = {}
  for _, path in ipairs(paths) do
    local name = basename(path)
    if count[name] > 1 then
      labels[path] = clean_label(basename(dirname(path)) .. "/" .. name)
    else
      labels[path] = clean_label(name)
    end
  end
  return labels
end

-- Assign each open session to at most one project. A session belongs to the
-- deepest project that contains one of its terminals' working directories, so
-- renamed sessions are still found. Sessions without a usable directory fall
-- back to matching by label.
local function match_sessions(state, paths, labels)
  local by_label = {}
  for _, path in ipairs(paths) do
    by_label[labels[path]] = path
  end

  local session_for, project_of = {}, {}
  for _, session in ipairs(state.sessions) do
    local best
    for _, cwd in ipairs(session.cwds) do
      for _, path in ipairs(paths) do
        if is_inside(cwd, path) and (not best or #path > #best) then
          best = path
        end
      end
    end
    best = best or by_label[session.label]
    if best and not session_for[best] then
      session_for[best] = session
      project_of[session.session_id] = best
    end
  end

  -- A session labelled after a project wins over one that merely sits inside
  -- it, so an explicitly named session is the one that's reopened.
  for _, session in ipairs(state.sessions) do
    local path = by_label[session.label]
    if path and session_for[path] ~= session and not project_of[session.session_id] then
      local previous = session_for[path]
      if previous then
        project_of[previous.session_id] = nil
      end
      session_for[path] = session
      project_of[session.session_id] = path
    end
  end
  return session_for, project_of
end

-- History --------------------------------------------------------------------

-- Most recently used session IDs, newest first. Kept on disk so it survives
-- config reloads. It only learns about switches made through this picker and
-- the session you're in whenever the picker opens.
local function read_history()
  local file = io.open(history_file, "r")
  if not file then
    return {}
  end
  local text = file:read("*a")
  file:close()
  return lines(text)
end

local function push_history(session_id)
  if not session_id then
    return
  end
  local history = { session_id }
  for _, id in ipairs(read_history()) do
    if id ~= session_id and #history < history_size then
      history[#history + 1] = id
    end
  end
  local file = io.open(history_file, "w")
  if file then
    file:write(table.concat(history, "\n"), "\n")
    file:close()
  end
end

-- Opening --------------------------------------------------------------------

local function select_session(session_id)
  push_history(session_id)
  rex.client.queue("session.select", { session_id = session_id })
end

-- `choice` is a session ID, or "project:<label>:<path>" for a project without
-- a session.
local function open(state, choice)
  if choice:sub(1, 8) == "session:" then
    select_session(choice)
    return
  end

  local label, path = choice:match("^project:([^:]*):(.*)$")
  if not path then
    return
  end
  if not is_dir(state, path) then
    rex.log("warn", "sessionizer: " .. path .. " no longer exists")
    return
  end

  local created = rex.call("session.create", {
    label = label,
    initial_windows = {
      {
        layout = {
          block = {
            flavor = "com.superlogical.terminal.shell",
            options = { cwd = path },
          },
        },
      },
    },
  })
  if created then
    select_session(created.session_id)
  end
end

-- Worktrees -----------------------------------------------------------------

local function read_file(path)
  local file = io.open(path, "r")
  if not file then
    return nil
  end
  local text = file:read("*a")
  file:close()
  return text
end

-- Linked git worktrees of the repository at `path`, read straight from
-- .git/worktrees/<name>/{gitdir,HEAD}. Stale entries (the checkout is gone)
-- and hidden checkouts (e.g. .spare) are skipped.
local function worktrees(state, path)
  local admin = path .. "/.git/worktrees"
  local names = list_dir(state, admin)
  if not names then
    return {}
  end
  local found = {}
  for _, name in ipairs(names) do
    local gitdir = read_file(admin .. "/" .. name .. "/gitdir")
    local checkout = gitdir and trim(gitdir):gsub("/%.git$", "")
    if checkout and basename(checkout):sub(1, 1) ~= "." and read_file(checkout .. "/.git") then
      local head = trim(read_file(admin .. "/" .. name .. "/HEAD") or "")
      found[#found + 1] = {
        path = checkout,
        name = basename(checkout),
        branch = head:match("^ref: refs/heads/(.+)$") or (head ~= "" and head:sub(1, 8) .. " (detached)") or nil,
      }
    end
  end
  table.sort(found, function(a, b)
    return a.name < b.name
  end)
  return found
end

-- Picking --------------------------------------------------------------------

local function ask(title, items)
  local choice = rex.ui.pick({ title = title, confirm = "Open", items = items })
  -- Single-choice picks give back the chosen ID. Accept a list too, in case
  -- that changes, and nil when the prompt was closed.
  if type(choice) == "table" then
    choice = choice[1]
  end
  return choice
end

-- Everything the pickers need, gathered once per opening.
local function gather()
  local state = snapshot()
  push_history(state.current_id)

  local paths = projects(state)
  local labels = project_labels(paths)

  -- Worktrees are matched against sessions like projects, so a session in a
  -- worktree belongs to that worktree rather than the main checkout.
  local trees, worktree_of, all_paths = {}, {}, {}
  for _, path in ipairs(paths) do
    all_paths[#all_paths + 1] = path
    trees[path] = worktrees(state, path)
    for _, tree in ipairs(trees[path]) do
      tree.project = path
      worktree_of[tree.path] = tree
      labels[tree.path] = labels[path] .. "/" .. clean_label(tree.name)
      all_paths[#all_paths + 1] = tree.path
    end
  end

  local session_for, project_of = match_sessions(state, all_paths, labels)
  local rank = {}
  for i, id in ipairs(read_history()) do
    rank[id] = i
  end

  return {
    state = state,
    paths = paths,
    labels = labels,
    trees = trees,
    worktree_of = worktree_of,
    session_for = session_for,
    project_of = project_of,
    rank = rank,
  }
end

local function status(ctx, session)
  if not session then
    return nil
  end
  return session.session_id == ctx.state.current_id and "current" or "open"
end

-- How a project or worktree path looks in a list.
local function describe(ctx, path)
  local tree = ctx.worktree_of[path]
  if tree then
    return {
      title = basename(tree.project) .. " / " .. tree.name,
      subtitle = tree.branch or tildify(dirname(path)),
      icon = "branch",
    }
  end
  return { title = basename(path), subtitle = tildify(dirname(path)), icon = "folder" }
end

-- An item that opens `path`: its session if it has one, else a new one.
local function path_item(ctx, path, overrides)
  local session = ctx.session_for[path]
  local item = describe(ctx, path)
  item.id = session and session.session_id or ("project:" .. ctx.labels[path] .. ":" .. path)
  item.detail = status(ctx, session)
  for k, v in pairs(overrides or {}) do
    item[k] = v
  end
  return item
end

local function top_items(ctx)
  -- Open sessions, one per project/worktree (or label), most recent first and
  -- the current session last.
  local open_items, shown = {}, {}
  for index, session in ipairs(ctx.state.sessions) do
    local path = ctx.project_of[session.session_id]
    local key = path or session.label
    if not shown[key] then
      shown[key] = true
      local item = path and describe(ctx, path)
        or { title = session.label, subtitle = "session", icon = "terminal" }
      item.id = session.session_id
      item.detail = status(ctx, session)
      item.sort = item.detail == "current" and math.huge
        or (ctx.rank[session.session_id] or (history_size + index))
      open_items[#open_items + 1] = item
    end
  end
  table.sort(open_items, function(a, b)
    return a.sort < b.sort
  end)

  local items = {}
  for _, item in ipairs(open_items) do
    item.sort = nil
    items[#items + 1] = item
  end

  -- Projects. One with worktrees always gets a row that opens the second
  -- layer; one without gets a row only if it has no open session.
  for _, path in ipairs(ctx.paths) do
    local count = #ctx.trees[path]
    if count > 0 then
      items[#items + 1] = path_item(ctx, path, {
        id = "worktrees:" .. path,
        detail = count .. (count == 1 and " worktree ›" or " worktrees ›"),
      })
    elseif not ctx.session_for[path] then
      items[#items + 1] = path_item(ctx, path)
    end
  end
  return items
end

local function worktree_items(ctx, path)
  local items = {
    path_item(ctx, path, { title = basename(path) .. " (main)", subtitle = tildify(path) }),
  }
  for _, tree in ipairs(ctx.trees[path]) do
    items[#items + 1] = path_item(ctx, tree.path, { title = tree.name })
  end
  return items
end

M.pick = function()
  local ctx = gather()
  while true do
    local items = top_items(ctx)
    if #items == 0 then
      return
    end
    local choice = ask("Open project", items)
    if not choice then
      return
    end

    local project = choice:match("^worktrees:(.*)$")
    if not project then
      return open(ctx.state, choice)
    end
    -- Second layer. Closing it goes back to the first.
    choice = ask(basename(project) .. " worktrees", worktree_items(ctx, project))
    if choice then
      return open(ctx.state, choice)
    end
  end
end

rex.action({
  name = "sessionizer",
  title = "Sessionizer",
  run = function()
    M.pick()
    return true
  end,
})

-- Exposed for testing with `rex do`.
M._internal = {
  gather = gather,
  top_items = top_items,
  worktree_items = worktree_items,
  worktrees = worktrees,
  glob_to_pattern = glob_to_pattern,
}

return M
