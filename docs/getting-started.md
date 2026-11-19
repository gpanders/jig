# Getting started

## Install

```sh
zig build -Doptimize=ReleaseSafe --prefix ~/.local
```

This puts `jig` in `~/.local/bin`, and its docs and Lua types in `~/.local/share/jig`.

## First run

Give a provider its key. jig starts with the first model it can use, or with the one you name. With one of the [built-in providers](configuration.md#providers):

```sh
export CLOUDFLARE_ACCOUNT_ID=...
jig auth login workers-ai     # asks for the key, keeps it in a file only you can read
jig --model workers-ai/deepseek-v4.1-flash
```

A provider also takes its key from a variable; see [Providers](configuration.md#providers). To set the model in `init.lua`, or to add a provider, see [Configuration](configuration.md).

## Flags

```sh
jig                         # a new session
jig -c                      # go on with the last session in this directory
jig --session <id>          # go on with one session
jig --no-session            # keep nothing
jig --model <name>          # start with this model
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
| alt+up | take back the prompts that wait |
| ctrl+c | stop the run, else clear the prompt, else quit |
| ctrl+l | pick a model |
| ctrl+p | next model |
| ctrl+t | next thinking level |
| ctrl+o | open or close all tool calls |
| shift+tab | show or hide all thinking |
| alt+b | move a running command to the background |
| alt+x | stop a running command |
| ctrl+shift+r | restart jig and keep the session |
| pageup, pagedown | scroll |

A click on a tool call or a thinking block opens or closes it. The calls of one reply share a row, such as `read ×2 · bash`, and a click on it shows each call. The mouse pointer is a hand on its first row. A drag over the transcript selects text and copies it to the clipboard when you let go, without the marks and gutters beside it. A wrapped line copies as one line. A double click copies the word under it, and a triple click its whole paragraph, code block or table cell. The selection stays with its text when you scroll with the wheel, so you can scroll while you drag to select more than one screen.

A terminal that knows the [program status protocol](https://www.superlogical.com/rex/docs/build/program-status) (OSC 7501) can show what jig does: working, with the activity and its progress, waiting for an answer in a dialog, failed with an error, or done while the terminal was in the background.

With `--no-session`, a restart loses the conversation. When the core stops by itself, jig starts a new one that goes on from the session file.

A prompt you send during a run waits in a queue. The model gets it with the results of its tool calls, or, when its reply has none, the prompt starts the next run. Esc stops the run and puts the waiting prompts back in the editor. To change the keys, see [Keys and actions](keys.md).
