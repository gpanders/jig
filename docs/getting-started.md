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

Or set `CLOUDFLARE_API_TOKEN` in place of `jig auth login`.

jig also has Cloudflare AI Gateway, as `cloudflare-ai-gateway`, with the same models and some of Anthropic and OpenAI. It takes the same variables, and `CLOUDFLARE_GATEWAY_ID` when the gateway is not `default`. It keeps its own key, so run `jig auth login cloudflare-ai-gateway` too, or set `CLOUDFLARE_API_TOKEN`. For Anthropic and OpenAI models, the gateway uses a key stored in it under `default`, or else bills your Cloudflare credits.

```sh
jig --model cloudflare-ai-gateway/kimi-k2.6
jig --model claude-opus-5.5
```

To use another provider, see [Configuration](configuration.md).

## Flags

```sh
jig                         # a new session
jig -c                      # go on with the last session in this directory
jig --session <id>          # go on with one session
jig --no-session            # keep nothing
jig --model claude-opus-5.5 # start with this model
jig --thinking high         # off, low, medium, high or max
jig --no-init               # skip init.lua
```

Sessions are kept in `~/.local/state/jig/sessions`. If jig stops in the middle of a call, the call's result is `result unknown: the core stopped`, and jig does not run it again.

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
