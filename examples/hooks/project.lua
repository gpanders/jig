-- Two project hooks: one finds the main workspace of a jj repository, the
-- other the main worktree of a git repository. The first that answers wins,
-- so the jj hook goes first for a jj repository that is colocated with git.

local path = jig.fs.path

-- A jj workspace has a .jj directory. In the main workspace .jj/repo is the
-- repository store. In another workspace .jj/repo is a file that holds the
-- store's path, absolute or relative to .jj.
jig.on("project", function(_, event)
  local dir = event.dir
  while true do
    local jj = path.join(dir, ".jj")
    local info = jig.fs.stat(jj)
    if info and info.type == "directory" then
      local repo = path.join(jj, "repo")
      local store = jig.fs.stat(repo)
      if store and store.type == "file" then
        local text = assert(jig.fs.read(repo))
        local main = path.resolve(jj, (text:gsub("%s+$", "")))
        return path.dirname(path.dirname(main))
      end
      return dir
    end
    local parent = path.dirname(dir)
    if parent == dir then return nil end
    dir = parent
  end
end)

-- The common directory of a git worktree is the main worktree's .git.
jig.on("project", function(_, event)
  local result = jig.exec({ "git", "-C", event.dir, "rev-parse", "--path-format=absolute", "--git-common-dir" })
  if not result or not result.ok then return nil end
  return path.dirname((result.stdout:gsub("%s+$", "")))
end)
