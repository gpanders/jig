-- Starter sandbox policy. The sandbox is disabled until init.lua sets
-- jig.sandbox. When enabled, Jig allows writes to /dev/null, denies access
-- to its credential file (auth.json), and passes PATH, HOME, TMPDIR, LANG,
-- the seven POSIX LC_* variables, and JIG_SESSION_ID, JIG_MODEL, and
-- JIG_THINKING. Add all other rules here.

local writable = { ".", "/tmp", "/private/tmp", "/var/tmp" }
local tmpdir = os.getenv("TMPDIR")
if tmpdir and tmpdir ~= "" then writable[#writable + 1] = tmpdir end

-- Jig paths: configuration code that runs with user privileges, session
-- files, and the Jig binary. Omit jig.paths.config to allow the agent to
-- edit init.lua, and review changes before restarting.
local closed = { "**/.env", ".git/hooks" }
for _, place in ipairs({ "config", "sessions", "program" }) do
  if jig.paths[place] then closed[#closed + 1] = jig.paths[place] end
end

jig.sandbox = {
  -- With the sandbox on, a write needs a rule and a read does not. A deny
  -- with a longer path before its first wildcard wins over an allow, and
  -- also stops a rename of each directory above it.
  write = { allow = writable, deny = closed },
  read = { deny = { "~/.ssh", "~/.aws" } },
  -- Commands receive only these additional variables, keeping provider
  -- credentials out of shell commands.
  env = {
    allow = {
      "COLORTERM", "COMMAND_MODE", "CPATH", "EDITOR",
      "LD_LIBRARY_PATH", "LIBRARY_PATH", "LOGNAME", "MANPATH", "NODE_PATH",
      "NO_COLOR", "PKG_CONFIG_PATH", "SHELL", "TERM", "TERMINFO",
      "TERM_PROGRAM", "TERM_PROGRAM_VERSION", "USER", "VIRTUAL_ENV",
      "VISUAL", "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "XDG_DATA_DIRS",
      "XDG_DATA_HOME", "XDG_STATE_HOME",
    },
  },
}
