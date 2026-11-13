-- A sandbox to start from. Jig has no sandbox until init.lua calls
-- jig.sandbox, and adds no rule of its own besides `protect`.

local writable = { ".", "/tmp", "/private/tmp", "/var/tmp", "/dev" }
local tmpdir = os.getenv("TMPDIR")
if tmpdir then writable[#writable + 1] = tmpdir end

jig.sandbox {
  -- With the sandbox on, a write needs a rule and a read does not.
  write = {
    allow = writable,
    -- A deny with a longer path before its first wildcard wins over an allow.
    deny = { "**/.env", ".git/hooks" },
  },
  read = { deny = { "~/.ssh", "~/.aws" } },
  -- Commands do not see the keys that jig uses to reach the model.
  env = { hide = { "CLOUDFLARE_API_TOKEN", "*_SECRET*" } },
  -- The config directory, the session files and the jig program stay closed
  -- to writes. Leave out "config" to let the agent help with init.lua.
  protect = { "config", "sessions", "program" },
}
