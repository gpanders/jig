# The sandbox

There is no sandbox until you set `jig.sandbox`. Then commands can write only where a rule allows, and they get only the variables you list.

```lua
jig.sandbox = {
  write = {
    allow = { ".", "/tmp" },
    deny = { "**/.env", ".git/hooks", jig.paths.config },
  },
  read = { deny = { "~/.ssh", "~/.aws" } },
  env = { allow = { "TERM", "EDITOR", "USER" } },
}
```

- With the sandbox on, reads are allowed and writes are not, unless a rule says otherwise.
- A path is absolute, from `~`, or from the working directory. `*` and `?` match inside one part of a path, and `**` matches across parts. A rule also covers everything below the path.
- When two rules match, the one with the longer path before its first wildcard wins. Of two equal rules, the deny wins.
- Commands always get `PATH`, `HOME`, `TMPDIR` and the locale. Every other variable needs `env.allow`, so the key jig uses for the model stays out of commands.
- `network = "none"` cuts commands off from the network.

Denying writes to `jig.paths.config` stops the agent from changing your `init.lua`. Leave it out if you want the agent to help with your config, and read what it changes before you restart.

`examples/lua/sandbox.lua` is a fuller policy to start from.
