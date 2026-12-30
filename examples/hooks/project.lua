-- A Lua extension that resolves a directory to its project root using custom
-- events. Registers jj and git handlers on "project.resolve". The first
-- handler to set `event.root` wins, so jj runs before git for colocated repos.

local path = jig.fs.path

local M = {}

function M.resolve(dir)
  dir = dir or path.resolve(".")
  local event = jig.emit("project", "resolve", { dir = dir })
  if type(event.root) == "string" and path.isabsolute(event.root) then
    return event.root
  end
  return dir
end

-- A jj workspace has a .jj directory. In the main workspace .jj/repo is the
-- repository store. In another workspace .jj/repo is a file that holds the
-- store's path, absolute or relative to .jj.
jig.on("project.resolve", function(_, event)
  if event.root then return end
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
        event.root = path.dirname(path.dirname(main))
        return
      end
      event.root = dir
      return
    end
    local parent = path.dirname(dir)
    if not parent or parent == dir then return end
    dir = parent
  end
end)

-- The common directory of a git worktree is the main worktree's .git.
jig.on("project.resolve", function(_, event)
  if event.root then return end
  local result = jig.exec(
    { "git", "-C", event.dir, "rev-parse", "--path-format=absolute", "--git-common-dir" },
    { env = { GIT_DIR = false, GIT_WORK_TREE = false, GIT_COMMON_DIR = false } }
  )
  if not result or not result.ok then return end
  event.root = path.dirname((result.stdout:gsub("%s+$", "")))
end)

jig.on("session_start", function()
  local root = M.resolve()
  if root ~= path.resolve(".") then
    jig.vars.set("project", root, { persist = true })
  end
end)

return M
