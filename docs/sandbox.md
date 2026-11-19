# The sandbox

There is no sandbox until you set `jig.sandbox`. Then commands can write only where a rule allows, and they get only the variables you list. On systems other than macOS, only `read`, `write` and `edit` are limited.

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

- With the sandbox on, reads are allowed and writes are not, unless a rule says otherwise. The credential file of jig is closed to both.
- A path is absolute, from `~`, or from the working directory. `*` and `?` match inside one part of a path, and `**` matches across parts. A rule also covers everything below the path.
- When two rules match, the one with the longer path before its first wildcard wins. Of two equal rules, the deny wins.
- Commands always get `PATH`, `HOME`, `TMPDIR` and the locale. Every other variable needs `env.allow`, so the key jig uses for the model stays out of commands.
- `network = "none"` cuts commands off from the network.

When the sandbox denies a command something, the result that the model reads says so, with a hint when a command of `commands` may do it:

```
[sandbox denied a write to .jj/repo/op_heads by touch; jj may write there]
```

Denying writes to `jig.paths.config` stops the agent from changing your `init.lua`. Leave it out if you want the agent to help with your config, and read what it changes before you restart.

## Commands with their own rules

```lua
jig.sandbox = {
  write = { allow = { "." }, deny = { "~/**/.jj" } },
  commands = {
    jj = { write = { allow = { "~/**/.jj" } }, env = { allow = { "JJ_EDITOR" } } },
    curl = "deny",
    timeout = { "deny", { reason = "use the timeout of bash" } }, -- the reason goes to the model
  },
}
```

- A command's rules join the base. When two rules are equally long, the command's wins, so `jj` may write `.jj` while nothing else may. A broad rule of a command, such as `"~"`, never lifts a narrower deny of the base, such as `~/.ssh`.
- The rules hold for the process, not the command line: in `jj log | tee .jj/x`, `jj` gets its rules and `tee` gets the base.
- What a command starts gets the command's rules too.
- A command with its own rules runs through a copy of jig placed first on `PATH`. A call by full path, such as `/usr/bin/curl`, skips it.
- When the sandbox could write a command's program, the command gets no rules of its own, and jig says so.

## Ask, or decide each run

```lua
local jj = { write = { allow = { "~/**/.jj" } } }

jig.sandbox = {
  write = { allow = { "." }, deny = { "~/**/.jj" } },
  commands = {
    gh = "ask",
    jj = function(_, run)
      if run.args[1] == "git" and run.args[2] == "push" then return { "ask", jj } end
      return jj
    end,
  },
}
```

- `"ask"` shows a dialog each time the command starts, and the command waits for the answer. A yes runs it with the base, and `{ "ask", rules }` runs it with the rules. A no, or no UI to ask, denies it.
- When the command ends first, for example at the timeout of `bash`, the dialog closes.
- A function gets `run.args` (the arguments after the name) and `run.cwd`, and returns what an entry can be. `nil` means the base. An error denies the command, and you see the error.
- jig calls the function each time the command starts, also when a script or `xargs` starts it. So it sees the real arguments.

Commands start through a copy of jig that the sandbox cannot write, so a new build of jig takes effect at the next restart.

Allowing writes to `jig.paths.config` or `jig.paths.program` lets the agent change code that runs outside the sandbox the next time jig restarts. Do it when you want jig to change itself, and read the change before you restart.

`examples/sandbox.lua` is a fuller policy to start from.
