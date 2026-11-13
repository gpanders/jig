-- A sandbox to start from. Jig has no sandbox until init.lua calls
-- jig.sandbox. Then it adds only what commands cannot work without: writes
-- to /dev/null, and the variables PATH, HOME and TMPDIR. Every other rule
-- is here.

local writable = { ".", "/tmp", "/private/tmp", "/var/tmp" }
local tmpdir = os.getenv("TMPDIR")
if tmpdir then writable[#writable + 1] = tmpdir end

-- The places of jig: code that runs with your rights, the record of your
-- sessions, and the program itself. Leave out jig.paths.config to let the
-- agent help with init.lua, and read what it writes before you restart.
local closed = { "**/.env", ".git/hooks" }
for _, place in ipairs({ "config", "sessions", "program" }) do
  if jig.paths[place] then closed[#closed + 1] = jig.paths[place] end
end

jig.sandbox {
  -- With the sandbox on, a write needs a rule and a read does not. A deny
  -- with a longer path before its first wildcard wins over an allow, and
  -- also stops a rename of each directory above it.
  write = { allow = writable, deny = closed },
  read = { deny = { "~/.ssh", "~/.aws" } },
  -- A command gets only these variables, so a key in your environment,
  -- such as the one jig uses to reach the model, stays out of it.
  env = {
    allow = {
      "COLORTERM", "COMMAND_MODE", "CPATH", "EDITOR", "LANG",
      "LD_LIBRARY_PATH", "LIBRARY_PATH", "LOGNAME", "MANPATH", "NODE_PATH",
      "NO_COLOR", "PKG_CONFIG_PATH", "SHELL", "TERM", "TERMINFO",
      "TERM_PROGRAM", "TERM_PROGRAM_VERSION", "USER", "VIRTUAL_ENV",
      "VISUAL", "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "XDG_DATA_DIRS",
      "XDG_DATA_HOME", "XDG_STATE_HOME",
      "LC_ALL", "LC_COLLATE", "LC_CTYPE", "LC_MESSAGES", "LC_MONETARY",
      "LC_NUMERIC", "LC_TIME",
    },
  },
}
