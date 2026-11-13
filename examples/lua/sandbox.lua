-- A sandbox to start from. Jig has no sandbox until init.lua calls
-- jig.sandbox, and adds no rule of its own: every rule is here.

local writable = { ".", "/tmp", "/private/tmp", "/var/tmp", "/dev" }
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
  -- Commands do not see the keys that jig uses to reach the model.
  env = { hide = { "CLOUDFLARE_API_TOKEN", "*_SECRET*" } },
}
