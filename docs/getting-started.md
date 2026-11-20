# Getting started

## Install

Build and install Jig from the repository root. Building Jig requires Zig 0.17.1 or later.

```sh
zig build -Doptimize=ReleaseSafe --prefix "$PREFIX"
```

For example, set `PREFIX="$HOME/.local"` for a user-local install. This installs:

- The `jig` binary in `$PREFIX/bin`
- Documentation in `$PREFIX/share/jig/doc`
- Lua type declarations in `$PREFIX/share/jig/types`

Add `$PREFIX/bin` to `PATH`, or run `$PREFIX/bin/jig`.

## Start a session

Configure a credential for a provider, then start Jig. For example, to use the built-in `workers-ai` provider:

```sh
export CLOUDFLARE_ACCOUNT_ID=your-account-id
jig auth login workers-ai
jig --model workers-ai/deepseek-v4.1-flash
```

`jig auth login` prompts for a credential and saves it in a file readable only by the current user. Providers also read credentials from environment variables or commands. See [Configuration](configuration.md#providers) to configure other providers or set a default model in `init.lua`.

## Command-line options

| Command | Behavior |
| --- | --- |
| `jig` | Start a new session in the working directory. |
| `jig -c`, `jig --continue` | Resume the most recent non-empty session for the working directory. |
| `jig --session <id>` | Resume a specific session for the working directory. |
| `jig --no-session` | Run without saving the session to disk. |
| `jig --model <name>` | Select the starting model (`provider/name` or unambiguous `name`). |
| `jig --thinking <level>` | Set the starting thinking level: `off`, `low`, `medium`, `high`, or `max`. |
| `jig --no-init` | Start without loading `init.lua`. |
| `jig --stdio` | Run only the core, for one UI on standard input and output. |
| `jig --log-file <path>` | Write the problems of the core to `<path>` instead of standard error. |
| `jig attach fd://<n> [options]` | Run the TUI for the core on the socket at file descriptor `<n>`. The options are for a new core when that core ends. |
| `jig auth login <provider>` | Store a credential for `<provider>`. |
| `jig auth logout <provider>` | Remove the stored credential for `<provider>`. |
| `jig docs [text...]` | Print the documentation directory, or search installed docs for `text`. |

## Sessions and restarts

Jig stores sessions under `$XDG_STATE_HOME/jig/sessions` (default: `~/.local/state/jig/sessions`). Only one Jig process can write to a session at a time.

Press `ctrl+shift+r` while Jig is idle to restart it. The interface and the core start again from the installed program, and `init.lua` loads again. Restarting preserves a saved session. A session started with `--no-session` is lost on restart, and so is a prompt that was not sent.

If the core stops unexpectedly during a saved session, the terminal UI starts a new core and resumes from the session file. Any unfinished tool call receives the result `result unknown: the core stopped` and does not run again. If the core stops twice in quick succession, or stops under `--no-session`, Jig exits.

## Default keys

| Key | Action |
| --- | --- |
| `enter` | Send the prompt. |
| `shift+enter`, `alt+enter` | Insert a new line. |
| `esc` | Stop the current run. |
| `alt+up` | Return queued prompts to the editor without stopping the run. |
| `ctrl+c` | Stop the run, or clear the editor if idle, or quit if the editor is empty. |
| `ctrl+l` | Open the model picker. |
| `ctrl+p` | Switch to the next model. |
| `ctrl+t` | Switch to the next thinking level. |
| `ctrl+o` | Expand or collapse all tool calls. |
| `shift+tab` | Show or hide all thinking blocks. |
| `alt+b` | Move a running `bash` command to the background. |
| `alt+x` | Stop a running `bash` command. |
| `ctrl+shift+r` | Restart Jig and reload `init.lua`. |
| `ctrl+z` | Suspend Jig and return to the shell. Run `fg` to resume it. |
| `pageup`, `pagedown` | Scroll the transcript. |

See [Keys and actions](keys.md) to change bindings or add custom actions.

## Queued prompts

Prompts submitted while a run is active wait in a queue. Jig sends queued prompts with the next tool results. If the reply has no tool calls, the queued prompts start the next run.

Press `alt+up` to move queued prompts back into the editor while the run continues. Press `esc` to stop the run and move queued prompts back into the editor.

## Transcript interactions

- Click the first row of a tool call or thinking block to expand or collapse it. The pointer changes to a hand over that row.
- An expanded tool call shows at most 20 rows of its body, which the TUI option `open_call_rows` sets. The body shows in a box. When the body is taller, a bar inside the right side of the box marks the rows it shows. A call of a few lines, such as the command of `bash`, has a part of its own at the top of the box, and only the result scrolls. Scroll the body with the mouse wheel over it. A turn of the wheel that starts at the top or the end of the body scrolls the transcript. Click `↕` on the row of the call to show all of its body, and click it again to show the limit.
- An expanded running call shows its output as it comes, such as the output of `bash`. The body follows the end of the output until you scroll it up. Scroll it down to the end to follow the end again.
- An expanded `read` shows the lines it read, and an expanded `write` shows the content it wrote, with line numbers. An expanded `edit` shows its changes as hunks with three lines of context, as `git diff` does.
- Hold `ctrl` or `alt` and click anywhere on a tool call or thinking block to expand or collapse it. Keep holding and drag to give every block the drag moves over the same state.
- Drag across the transcript to select text and copy it on release. Copied text omits gutter marks and joins wrapped lines. Scroll with the mouse wheel while dragging to select across screens.
- Double-click to copy a word. Triple-click to copy a paragraph, code block, or table cell.

## Terminal status

In terminals that support the [program status protocol](https://www.superlogical.com/rex/docs/build/program-status) (OSC 7501), Jig reports its state:

- Working, with the current activity and progress when known
- Blocked, when a dialog waits for input during a run
- Error, when an error notice occurs during a run
- Done, when a run finishes while the terminal is unfocused
