# Getting started

## Install

```sh
zig build -Doptimize=ReleaseSafe --prefix ~/.local
```

This puts `jig` in `~/.local/bin`, and its docs and Lua types in `~/.local/share/jig`.

## First run

jig starts with Cloudflare Workers AI. Give it your account and a key:

```sh
export CLOUDFLARE_ACCOUNT_ID=...
jig auth login workers-ai     # asks for the key, keeps it in a file only you can read
jig
```

Or set `CLOUDFLARE_API_TOKEN` in place of `jig auth login`. To use another provider, see [Configuration](configuration.md).

## Flags

```sh
jig                         # a new session
jig -c                      # go on with the last session in this directory
jig --session <id>          # go on with one session
jig --no-session            # keep nothing
jig --model kimi-k2.6       # start with this model
jig --thinking high         # off, low, medium, high or max
jig --no-init               # skip init.lua
```

Sessions are kept in `~/.local/state/jig/sessions`.

## Keys

| Key | Does |
| --- | --- |
| enter | send the prompt |
| shift+enter, alt+enter | new line |
| esc | stop the run |
| ctrl+c | stop the run, else clear the prompt, else quit |
| ctrl+l | pick a model |
| ctrl+p | next model |
| ctrl+t | next thinking level |
| ctrl+o | open or close all tool calls |
| shift+tab | show or hide thinking |
| alt+b | move a running command to the background |
| alt+x | stop a running command |
| ctrl+shift+r | restart jig and keep the session |
| pageup, pagedown | scroll |

A prompt you send during a run waits until the run ends. To change the keys, see [Keys and actions](keys.md).
