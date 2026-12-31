# Terminal UI

The bundled terminal UI attaches with the name `"tui"`.

Run `jig` to start a new session in the terminal UI. `jig -c` resumes the most recent non-empty session in the working directory, and `jig attach <session>` attaches to a live core or resumes a saved session. [Command line](cli.md) lists every option.

## Sessions

Open the command palette (`ctrl+shift+p`) to start a new session or switch to another session without leaving Jig. To switch, the TUI opens or attaches to another core process, so an active turn never stops when you switch away. When you switch back to one of the last eight sessions, the TUI shows its tabs and panes again. The TUI keeps connections to opened cores alive until you quit.

The session picker lists saved sessions and live cores with their state (`running`, `idle`, or `waiting on a dialog`). A saved session locked by an older core without a socket is marked `held by an older core`. The picker defaults to the current working directory. Press `alt+a` inside the picker to toggle between the current directory and all directories.

To close the TUI while another UI, such as the web UI, continues with the session, press `ctrl+s>d` to detach. An active turn continues. `ctrl+c` interrupts the turn instead.

Quitting and detaching both close the TUI's core connections without sending `stop`. Any core with another connected UI stays running. Any core started with `--stdio` and no remaining UIs exits, which ends its turn. Its session file stays on disk. When the TUI closes a saved session, it prints the `jig attach <id>` command to resume it.

If the core stops unexpectedly during a saved session, the TUI starts a new core and resumes from the session file. If the core stops twice in quick succession, or stops under `--no-session`, Jig exits.

### Restart

Press `ctrl+shift+r` to reload or restart Jig. A restart replaces the TUI as well as the core. [Sessions and restarts](getting-started.md#sessions-and-restarts) describes when Jig reloads in place and when it restarts.

When a turn is active, Jig waits for the agents to pause before it restarts. Press `esc` while the restart is pending to cancel it and run any queued prompts. Press `ctrl+shift+r` a second time to interrupt live work (`interrupted by restart`) and restart immediately. Other sessions keep running across the restart. Under `--no-session`, a restart loses the session and any unsent text in the editor.

## Default keys

| Key | Action |
| --- | --- |
| `enter` | Send the prompt (queues if a turn is active). |
| `alt+enter` | Interrupt the active step and send the prompt now (or send queued prompts if the editor is empty). |
| `shift+enter`, `ctrl+j` | Insert a new line. |
| `esc` | Stop the active turn or any running extension action. |
| `alt+up` | Return your queued prompts to the editor without stopping the turn. |
| `ctrl+c` | Stop the turn, or clear the editor if idle, or quit if the editor is empty. |
| `ctrl+shift+p` | Open the command palette. |
| `ctrl+l` | Open the model picker. |
| `ctrl+p` | Switch to the next model. |
| `ctrl+t` | Switch to the next thinking level. |
| `ctrl+o` | Cycle the tools display: grouped calls, one row for each call, or every call open. |
| `shift+tab` | Cycle thinking blocks: hidden, one label each, or in full. |
| `alt+b` | Move a running call to the background. When several calls offer this, pick one. |
| `alt+x` | Stop a running call. When several calls offer this, pick one. |
| `ctrl+shift+r` | Restart Jig and reload `init.lua`. |
| `ctrl+z` | Suspend Jig and return to the shell. Run `fg` to resume it. |
| `ctrl+s>t` | Enter `transcript` mode (navigate, expand, and copy transcript items). |
| `ctrl+s>b` | Enter `jobs` mode (inspect and stop background jobs). |
| `ctrl+s>v`, `ctrl+s>s` | Split the focused pane to the right or below. |
| `ctrl+s>a` | Switch the focused pane to another agent. |
| `alt+h`, `alt+j`, `alt+k`, `alt+l`, `ctrl+s>h/j/k/l/w` | Move focus to the pane on the left, below, above, on the right, or next. |
| `ctrl+s>q`, `ctrl+s>o` | Close the focused pane, or every other pane. |
| `ctrl+s>z` | Zoom the focused pane to fill the screen, or show every pane again. |
| `ctrl+s>c` | Open a new tab on the focused pane's agent. |
| `alt+tab`, `alt+1` to `alt+9`, `ctrl+s>n/p/1-9` | Switch to the next tab, previous tab, or numbered tab. |
| `ctrl+s>x` | Close the current tab. |
| `ctrl+s>d` | Close the TUI and leave the session to other connected UIs, even during a turn. |
| `pageup`, `pagedown` | Scroll the transcript. |
| `shift+up`, `shift+down` | Jump to your previous or next prompt. |
| `ctrl+y` | Quote the selected transcript text in the prompt. |

See [Keys and actions](keys.md) to change bindings or add custom actions.

## Queued prompts

Press `alt+enter` with a prompt in the editor to interrupt the current step and send it immediately without an interrupted notice. With prompts already queued, press `alt+enter` (with an empty editor) to send them now, press `alt+up` to move them back into the editor while the turn continues, or press `esc` to stop the turn and return them to the editor.

## Prompt completion and attachments

Typing a registered attachment prefix (such as `@` for files) at the start of the prompt or after whitespace opens a non-modal completion menu above the editor while keyboard focus stays in the editor.

- `up`, `down`, `ctrl+p`, and `ctrl+n` move the selection. `enter` or `tab` accepts the selected item. Clicking a row also accepts it.
- Selecting an entry that ends with a separator (such as a directory ending in `/`) inserts it and fetches the next level without creating an attachment.
- `esc` dismisses the menu and leaves plain text.
- Accepted references are styled in the editor. Editing inside an accepted reference removes its annotation. When a provider is removed during reload, its existing annotations stay visible and block submission until removed or replaced.
- Submitted reference attachments appear as expandable rows beneath the user prompt showing the reference identifier, optional summary, and `Path only` when file contents were omitted. Expand a row to view its custom body or formatted content, toggle `[Raw]` to inspect the captured model text, or use the copy control to copy the underlying model text.

## Transcript

- Incoming agent messages start collapsed. Click the sender label or chevron to show the full message. Click the adjacent ↗ to open the sender. In transcript mode, `enter` and `space` toggle the focused incoming agent message. Press `o` to open the sender.
- Click the first row of a tool call or thinking block to expand or collapse it. The pointer changes to a hand over that row.
- Each completed tool call shows its recorded duration. Group headers show only the call count and any failures.
- Jig waits 200 ms before showing a running call. In the default mode, results appear as soon as calls finish.
- The default `tools` mode groups consecutive calls when at least `tool_group_min` (default `4`) completed calls accumulate. During a turn, the three most recent visible calls stay separate. Once `3 + tool_group_min` visible calls appear, older completed calls form a group. Running calls and calls you open stay separate. Failed calls join the group once they move past the three most recent visible calls, and the group header shows the failure count. A call whose background job still runs can join a group. Visible transcript items split groups.
- When the assistant resumes writing or the turn ends, the UI groups any run of at least `tool_group_min` consecutive results. Shorter runs stay separate. The group shows the total and any failure count. Click to inspect calls in order. Calls and groups you open stay open.
- An expanded tool call renders in a box showing at most 20 rows (configurable via the `open_call_rows` TUI option). Short call headers, such as a `bash` command, stay pinned in a top section while only the result scrolls. When the body exceeds the limit, a thicker part of the right border marks the visible slice, and the bottom border shows the output's line count (except for diffs) and `show all ↕`. Use the mouse wheel over the box to scroll the body; scrolling up at the top or down at the end scrolls the transcript instead. Click `show all ↕` to show the full body. Click `show less ↕` on the bottom border, or `↕` on the call's header row, to return to the row limit.
- Each section of an expanded call has a copy icon (`⧉`) at its top right. Click it to copy that section. A copied command leaves out the `$` prompt and notes such as the working directory. Finished output of type `text/markdown` copies like selected Markdown in the transcript, with HTML for rich text editors. Other output, and the output of a running call, copies as plain text.
- An expanded running call shows its output as it comes, such as the output of `bash`. The body follows the end of the output until you scroll it up. Scroll it down to the end to follow the end again.
- An expanded `read` shows the lines read with line numbers. An expanded `write` shows the written content with line numbers. An expanded `edit` shows changes as hunks with three lines of context, like `git diff`.
- Hold `ctrl` or `alt` and click anywhere on a tool call or thinking block to expand or collapse it. Agent messages use their header controls even when you hold `ctrl` or `alt`.
- Drag across the transcript to select text and copy it on release. Copied text omits gutter marks and joins wrapped lines. Scroll with the mouse wheel while dragging to select across screens. The selection stays after the copy, so `ctrl+y` can quote it in the prompt, even after it scrolls off screen. While a selection exists, new output does not scroll the transcript. `esc` clears the selection before it interrupts a turn.
- Rendered Markdown, such as a reply or tool output of type `text/markdown`, copies as Markdown source. If the selection covers an entire element (bold text, a link, a list item, or a code block), the copy includes its markup. Other tool output copies as displayed.
- In terminals that support the Kitty clipboard protocol (OSC 5522), such as Kitty and Ghostty, a transcript copy that includes rendered Markdown puts three formats on the clipboard: the copied text as `text/markdown` and `text/plain`, and HTML as `text/html`. The HTML shows the Markdown as formatted text and the rest of the copy as code blocks. Rich text editors paste the formatted text. Plain text fields paste the copied text. A copy of only other tool output, and a copy in other terminals, puts only the copied text on the clipboard.
- Each copy to the clipboard shows a short message, such as "Copied to clipboard", for 1.5 s. In terminals that support the Kitty clipboard protocol, a copy of transcript text or tool output shows the message only after the terminal reports that the copy succeeded. The message is a pill at the bottom of the focused transcript, above the "Jump to bottom" pill when that shows.
- Short messages about your last action show in the same place and do not stay in the transcript, such as "No background jobs". Warnings and errors, such as "The agent is busy; try again", show for 4 s. These messages fade in and out when the terminal supports 24-bit color and reports its colors. Notices from the core and from `jig.notify` stay in the transcript, as do errors that you need to read and fix, such as an error in the configuration or a missing model.
- The scrollbar marks each compaction in the `decoration` color of the [theme](#themes), when compactions are at most half as many as the scrollbar rows. Click a mark to scroll to its compaction. While searching the transcript, the scrollbar marks only the search matches in the `search_match` and `search_current` colors instead. Click a mark to jump to that match. The thumb covers the marks beneath it.
- The transcript loads older history when you scroll to it. It unloads the history that you viewed least recently when an agent's transcript takes more than 16 MiB. "Loading..." shows in its place until it loads again.
- When you scroll up, a "Jump to bottom" pill appears at the bottom of the transcript. It changes to "New output" when output arrives. Click the arrows at its ends to jump to your previous or next prompt. A narrow pane leaves out the arrows.
- Double-click to copy a word. Triple-click to copy a paragraph, code block, table cell, or diagram node.
- Fenced `mermaid` blocks in Markdown and `text/vnd.mermaid` bundles render as diagrams. Jig supports `flowchart` (or `graph`), `stateDiagram-v2` (or `stateDiagram`), and `sequenceDiagram`. Other Mermaid diagram types, and flowcharts with syntax that Jig does not support, show as a code block. Each text of a diagram is a separate selection region. A `click` statement with a URL makes its box a link. The `fill`, `stroke`, and `color` that a flowchart or state diagram sets with `classDef`, `style`, or `linkStyle` replace the colors of the theme. A `fill` without a `color` has black or white text. Terminals with Kitty graphics support draw anti-aliased shapes beneath the terminal text. Other terminals and placeholder modes draw Unicode box characters.
- A fenced code block shows as a picture, a diagram, or text when an extension registers a [converter](tools-and-hooks.md#converters-jigconverter) for its language. The TUI requests the conversion when the block is complete and visible, and shows the code until the result arrives. Pictures need a terminal with Kitty graphics. A converted block copies as its source. The converter receives the [colors](tools-and-hooks.md#converter-colors) that the theme sets or that the terminal reports. `theme_mode` is `"dark"` when the background color is unknown.

## Terminal status

In terminals that support the [program status protocol](https://www.superlogical.com/rex/docs/build/program-status) (OSC 7501), Jig reports its state:

- Working, with the current activity and progress when known
- Blocked, when a dialog waits for input during a turn
- Error, when a turn fails
- Done, when a turn finishes cleanly, until user input or the next turn

## Options

`share/jig/types/tui.lua` declares the TUI options for the Lua language server. Change them in a `ui_attach` hook (see [User interface](ui.md#options)):

```lua
jig.on("ui_attach", function(_, event)
  if event.name ~= "tui" then return end
  local options = event.options --[[@as jig.ui.TuiOptions]]
  options.cursor = { style = "block", blink = false }
  options.marks.user = { "›", { role = "accent", bold = true } }
  options.marks.running = { "⠋\n⠙\n⠹\n⠸", { spinner = 0.08 } }
end)
```

Unknown option keys emit a notice while keeping valid options. An invalid option value emits a notice and reverts all TUI options to their defaults.

| Option | Default | Description |
| --- | --- | --- |
| `marks.user` | `┃` | Gutter mark for user prompts. Vertical bar glyphs span every row of the prompt. |
| `marks.assistant` | `" "` | Gutter mark for assistant replies. |
| `marks.aside` | `◆` | Gutter mark for posted asides. |
| `marks.pending` | `○` | Gutter mark for pending or argument-streaming tool calls. |
| `marks.running` | `◔`, filling | Gutter mark for running tool calls. The ring fills and empties once in 2 seconds. |
| `marks.background` | `◔`, filling | Mark for running background jobs in the transcript and jobs strip. It uses the `muted` role. |
| `marks.done`, `marks.failed` | `✓`, `✗` | Gutter mark for completed or failed tool calls. |
| `marks.focus` | `▎` | Indicator mark for the focused transcript item. |
| `cursor.style` | `"beam"` | Editor cursor shape: `"block"`, `"beam"`, or `"underline"`. |
| `cursor.blink` | `true` | Whether the editor cursor blinks. |
| `open_call_rows` | `20` | Maximum rows shown in an expanded tool call body (`0` shows all). |
| `thinking` | `"hidden"` | How thinking blocks show: `"hidden"`, `"collapsed"` to one label each, or `"expanded"` in full. `tui.cycle_thinking` changes it until the option changes. |
| `tool_presentation` | `"icon"` | [Tool icons and names](ui.md#options) in individual rows. Choose `"icon"`, `"name"`, `"both"` or `"neither"`. |
| `tools` | `"coalesced"` | How tool calls show: `"coalesced"` groups consecutive calls, `"collapsed"` shows one row for each call, and `"expanded"` opens every call. `tui.cycle_tools` changes it until the option changes. |
| `tool_group_min` | `4` | Minimum number of consecutive completed tool calls collapsed into a group when `tools` is `"coalesced"` (at least `2`). |
| `divider` | `900` | Seconds. A prompt that comes more than this long after the latest time above it has a dim rule with its local time, and the date when the day changed. `0` shows no rules. |
| `timestamps` | `false` | Whether each prompt, reply and tool call shows its local time at the right edge of its first row. A group of calls shows its first call's time. `tui.toggle_timestamps` changes it until the option changes. |
| `footer` | `{}` | Rows below the editor. Empty by default. `nil` resets to the default. |
| `editor` | Activity on top | Editor borders. Defaults to activity and spinner on top, empty bottom. `nil` resets to the default. |
| `window_title` | `"$title"` | Terminal window title template (OSC 2). Falls back to the working directory basename when a non-empty template expands to empty. `""` disables title updates. |
| `syntax.grammars` | `{}` | List of grammar directories searched before installed defaults. An empty list searches `$XDG_DATA_HOME/jig/grammars` (or `~/.local/share/jig/grammars`) first. |
| `theme` | 16-color defaults | Grouped color and style overrides (`roles`, `syntax`, `markdown`, `ui`, `modes`). See [Themes](#themes). |
| `icons` | Built-in icons | Map of icon names to `<svg>` markup, bare SVG path `d` strings, or `false` to disable one icon. Set `icons = false` to disable all vector icons. |
| `keys` | Default TUI and core bindings | Ordered list (oldest first) of `{ key, action?, args? }` entries. Omit `action` or set it to `nil` to block a key. |
| `modes` | `{ transcript = { exclusive = true }, jobs = { exclusive = true }, search = { exclusive = true } }` | Map from mode name to `{ exclusive? }`. |
| `jobs.max_rows` | `1` | Running background job rows shown directly above a pane's editor before they collapse into one expandable summary row. Each job row shows clickable open (`↗`) and stop (`■`) buttons, and `jobs` mode shows the bound open and stop keys on the selected row. Set to `0` to hide the automatic strip. |
| `key_hints` | `500` | Milliseconds before a pending key sequence opens a popup listing the next keys. `0` turns the popup off. |

Each mark is a span one cell wide and uses the default color for its kind unless `role` is set. Static marks also accept `{ icon = "check", text = "✓", role? }` to render a named vector icon when the terminal supports the Kitty graphics protocol, falling back to `text` otherwise. `marks.pending`, `marks.running`, and `marks.background` animate when `spinner`, `pulse`, or `rotate` is set.

A span in the TUI options can set `spinner` (seconds from `0.05` to `60`, showing each line of text as a frame), `pulse` (seconds from `0.2` to `60`, modulating the span's color across a breathing cycle), or `rotate` (seconds from `0.5` to `60`, turning the ring `◌` or filling the ring `◔` once in that time). Setting more than one animation on the same span is an error.

## Footer and editor borders

The `footer` option is a list of rows, where each row is a list of segments. The TUI distributes segments evenly across the width (two segments align to the left and right edges).

The `editor` option is `{ top = segments, bottom = segments }`. The TUI fills each border with `─` and keeps one cell of `─` at each end. Include leading and trailing spaces in segment text.

### Templates

`footer` and `editor` start with plain template strings in `event.options`. The TUI expands them against the session state whenever it renders:

- `$name` or `${name}` inserts a variable value (or empty when absent).
- `(...)` is a conditional group. If it contains at least one variable, it renders only when at least one variable inside it is non-empty. A parenthesized group with no variable inside, such as `(12s)`, stays literal.
- `\` escapes `$`, `(`, `)`, and `\`.
- A span's `role` attribute can also be a `$name` variable, such as `{ "($usage.context.percent%/$usage.context.window)", { role = "$usage.context.role" } }`.

The table lists the template variables. In an editor border, per-agent variables come from the pane's agent. In the footer, they come from the focused pane's agent. `$keys` and `$mode` are shared across all panes.

| Variable | Value |
| --- | --- |
| `$cwd` | The agent's working directory, with `~` for `$HOME`. |
| `$title` | The agent's title, or empty when unset. |
| `$model` | The agent's model (`"provider/name"`). |
| `$thinking` | The agent's thinking level, or empty when its model does not reason. |
| `$usage.input`, `$usage.output`, `$usage.cache_read`, `$usage.cache_write` | Formatted token counts for the agent and its child agents, or empty when zero. |
| `$usage.cache_hit` | Integer cache hit percentage, or empty with no prompt tokens. |
| `$usage.cost` | USD cost for the agent and its child agents (`"0.012"` or `"0.012+"` with unpriced steps), or empty when zero. |
| `$usage.context.tokens`, `$usage.context.window`, `$usage.context.percent`, `$usage.context.pill`, `$usage.context.ring` | The agent's context size after its last request, its model's window, the percentage, a horizontal progress pill icon, and a radial progress ring icon. |
| `$usage.context.role` | `"normal"`, `"warning"` (>70%), or `"error"` (>90%). |
| `$activity.text`, `$activity.progress` | Current activity label and integer progress percentage. |
| `$spinner` | Default activity spinner while active, or empty when idle. |
| `$keys` | Pending key prefix typed so far (such as `ctrl+s`), or empty when none. |
| `$mode` | Active mode stack separated by spaces with the top mode last (such as `transcript`), or empty when none. |
| `$jobs` | Number of running background jobs started by the agent, or empty when zero. |
| `$var.name` | The agent's value of `name` set with `jig.vars.set(name, value, { agent = id })`, or, if unset, the session's value set with `jig.vars.set(name, value)`. |

`$var.name` inserts the text of a string, number or boolean. A segment inserts its styled spans. A value that is missing, nil or an empty string inserts nothing. The TUI does not expand templates in the value.

```lua
jig.vars.set("branch", "main")
jig.vars.set("checks", { "1 failing", { role = "warning" } })
```

The footer can then show `$var.branch( • $var.checks)`.

Set `event.options.footer` or `event.options.editor` in a `ui_attach` hook:

```lua
jig.on("ui_attach", function(_, event)
  if event.name ~= "tui" then return end
  event.options.footer = {
    { "$cwd", "$model( • $thinking)" },
  }
  event.options.editor.bottom = {
    { "( $mode )", { role = "accent", bold = true } },
    { "( $keys )", { role = "hint" } },
  }
end)
```

More examples:

- [examples/tui/footer.lua](../examples/tui/footer.lua) sets a two-row footer with directory, usage, cache hit rate, and model.
- [examples/tui/editor.lua](../examples/tui/editor.lua) adds the turn time to the editor's top border with an agent variable.

## Panes

Each pane shows one agent's transcript and prompt box, or one persistent surface. Use `tui.open_pane` to open splits or tabs, `tui.pick_agent` to switch a pane's agent, and `tui.pick_surface` to switch or open a surface (see [Keys and actions](keys.md#ui-actions)). When the bar row of a surface is wide enough, it has a trash can button that removes the surface. While the session has more than one surface, it also has a button after the title that opens the surface picker.

While more than one pane is open, a bar row sits above each pane. The left side shows the agent's title (falling back to its name or ID). The right side shows the agent's name, state, and run elapsed time. The state is one of these:

- `waiting`: a dialog waits for you.
- `running`: the agent has a turn.
- `failed`: the last turn failed.
- `idle with jobs running`: the agent has no turn, but a job that it started still runs, or input waits for it.
- `idle`: the agent has nothing left to do. The bar shows this state in a muted color.

`tui.pick_agent` shows the same states for each agent. The bar uses the `footer` theme slot. The focused pane's bar draws in reverse.

The row of a call that started a child agent shows that agent's state and the number of calls that its model made in its current or last turn, such as `idle · 3 calls`. While the agent runs, its current activity shows in place of `running`. In `transcript` mode, `o` opens a pane on the agent of the focused call.

Panes can also live in tabs, each with its own panes, focus, and zoom. While more than one tab is open, a tab bar fills the top row with each tab's number and its focused pane's agent title. A `•` mark appears while an agent in the tab is running. The current tab draws in reverse. The footer and dialogs are shared across tabs.

## Themes

The TUI uses a 16-color terminal-palette theme by default. Override individual slots or assign a Lua module in a `ui_attach` hook:

```lua
jig.on("ui_attach", function(_, event)
  if event.name ~= "tui" then return end
  event.options.theme = require("themes.nord")
end)
```

Or tweak single slots on the default theme:

```lua
jig.on("ui_attach", function(_, event)
  if event.name ~= "tui" then return end
  event.options.theme.roles.accent = "#88c0d0"
  event.options.theme.ui.editor_border = 4
end)
```

A theme table has five optional groups:

- `roles`: `normal`, `muted`, `accent`, `added`, `removed`, `warning`, `error`, `hint`. Setting `fg` or `bg` on `normal` sets the TUI canvas foreground and background (RGB colors use OSC 10/11 and restore the terminal defaults on exit or suspend; palette indexes paint cells directly); leaving them unset uses the terminal default.
- `syntax`: `keyword`, `string`, `comment`, `number`, `type`, `function`, `operator`, `punctuation`.
- `markdown`: `heading`, `code`, `code_block`, `link`, `emphasis`, `strong`, `strike`.
- `ui`: `user`, `user_mark`, `reference`, `reference_unavailable`, `agent_marks`, `assistant_mark`, `thinking`, `caption`, `queued`, `decoration`, `running`, `done`, `failed`, `tool_running`, `tool_running_name`, `tool_running_icon`, `tool_done`, `tool_done_name`, `tool_done_icon`, `tool_failed`, `tool_failed_name`, `tool_failed_icon`, `tool_group`, `tool_group_running`, `tool_group_failed`, `aside`, `notice_error`, `notice_warning`, `notice_info`, `border`, `editor_border`, `editor_border_unfocused`, `spinner`, `footer`, `tab_bar`, `tab_active`, `tab_inactive`, `tab_accent`, `scrollbar`, `scrollbar_drag`, `focus`, `selection`, `selected`, `match`, `search_match`, `search_current`.
- `modes`: the style of the prompt's border while a [key mode](keys.md) is active, keyed by mode name, such as `transcript`. The border keeps its color in a mode without an entry.

Each slot accepts either a color shorthand (setting `fg`) or a style table `{ fg?, bg?, bold?, italic?, dim?, underline?, strikethrough?, reverse? }`. Colors accept a `0` to `255` palette index, a `#rrggbb` hex string, or `"default"`. `ui.agent_marks` accepts a list of up to 16 styles rotated by sender agent number for agent-sent message gutters and sender headers, and defaults to 9 distinct colors (or distinct colors derived from custom `roles` and `syntax` slots). Set `ui.agent_marks = {}` to use `user_mark` for all senders.

Omitted `markdown` and `ui` slots derive from `roles` (for example, `done` uses `added`, `failed` and `notice_error` use `error`, `decoration`, `border`, `scrollbar`, `tool_done`, `tool_done_name`, `tool_done_icon`, and `tool_group` use `muted`, `tool_running_name` and `tool_failed_name` inherit `tool_running` and `tool_failed` when set, `tool_<state>_icon` inherits `tool_<state>_name`, `tool_group` inherits `tool_done`, `reference` uses `accent`, `reference_unavailable` uses `warning` with strikethrough, and `heading`, `link`, `focus`, and `footer` use `accent`). A minimal theme only needs `roles` and `syntax`.

## Searching the transcript

`ctrl+shift+f` searches the focused agent's transcript, including history that is not loaded. The prompt becomes the search field and keeps its draft. The view moves to the latest match, and the prompt's border shows the position of the current match.

- `down` and `up` go to the next match below and above. `enter` and `shift+enter` go to the older and the newer match.
- `tab` and `shift+tab` limit the search to prompts, replies, or tool calls. `backspace` in an empty search removes the limit.
- `ctrl+l` shows or hides the list of matches beside the transcript. Drag the separator to resize it.
- `ctrl+shift+f` again searches every agent in the session, and always shows the list. Typing does not move the transcript. `up` and `down` show each match in its agent's transcript.
- `ctrl+g`, or the buttons above the list, groups the matches by agent or sorts them by time. Click an agent's name to collapse or expand its matches.
- `esc` closes the search. In a search of one agent, the view stays at the match. In a search of every agent, `enter` stays at the match, and `esc` returns to the agent and the place where the search started.

Matches are listed in transcript order, with the latest last. An empty search with no limit lists your recent prompts. A search skips thinking while it is hidden.

The keys belong to the `search` [mode](keys.md). The theme slots are `ui.search_match`, `ui.search_current`, and `modes.search`.

## Dialogs

In the TUI, these keys work in a dialog:

- The arrow keys, `tab`, `shift+tab`, `ctrl+p`, and `ctrl+n` move in a list. `enter` answers.
- In a list without question text, typing filters the options.
- In a question with text, a digit or the first letter of a label picks that option. For example, `y` picks `Yes`.
- When the user can choose more than one option, `space` turns an option on or off.
- When an option takes text, typing goes to that option while it is selected.
- In a dialog with several questions, `left` and `right` move between them. `enter` goes to the next question without an answer, and on the last question it sends all answers.
- `esc` or `ctrl+c` cancels a dialog.

## Images

In a terminal that supports the Kitty graphics protocol, such as kitty or Ghostty, an open tool call shows the PNG images in its result below its text. For example, an open `read` call of a PNG file shows the image. An image keeps its size when it fits. A larger image shrinks to fit the call's width, 100 columns, and 36 rows. Other terminals show the text of the result only.

Inline `display` items start open in the transcript and toggle open or closed when clicked or focused. The TUI requests deferred `display` and surface parts lazily via `content_read` when they become visible, forwarding the active [theme colors](tools-and-hooks.md#converter-colors) and reserving image height from `deferred.image_size` while loading. When a part resolves to a PNG image (directly or via a registered [`jig.converter`](tools-and-hooks.md#converters-jigconverter)), the TUI renders it centered inline via the Kitty graphics protocol. Otherwise, it renders Markdown, styled segments, or plain text.

## Syntax highlighting

The TUI highlights `read`, `write`, `edit`, `bash`, and `lua` tool bodies (plus Lua tool parts with a code MIME type, a `file`, or a `text/x-diff` entry) using tree-sitter grammars loaded dynamically at run time.

Installed builds ship default grammars for `bash`, `c`, `cpp`, `css`, `go`, `html`, `java`, `javascript`, `json`, `lua`, `markdown`, `python`, `ruby`, `rust`, `sql`, `toml`, `tsx`, `typescript`, `yaml`, and `zig` under `share/jig/grammars/` next to the `jig` binary. Each language lives in `<dir>/<language>/` with two files:

- `parser.dylib` on macOS or `parser.so` on Linux (exporting `tree_sitter_<language>`)
- `highlights.scm` (tree-sitter highlight queries)

### Adding or overriding grammars

By default, the TUI checks `$XDG_DATA_HOME/jig/grammars` (or `~/.local/share/jig/grammars`) before the installed `share/jig/grammars` directory. The first matching directory wins. To search additional directories, set `event.options.syntax.grammars` in a `ui_attach` hook:

```lua
jig.on("ui_attach", function(_, event)
  if event.name ~= "tui" then return end
  event.options.syntax.grammars = { "~/grammars", "/opt/tree-sitter-grammars" }
  event.options.theme.syntax.keyword = { fg = 5, bold = true }
end)
```

To build a grammar from its upstream repository (for example `tree-sitter-rust` or `tree-sitter-python`):

```sh
mkdir -p ~/.local/share/jig/grammars/rust
zig cc -O2 -shared -I src src/parser.c src/scanner.c -o ~/.local/share/jig/grammars/rust/parser.dylib
codesign -s - ~/.local/share/jig/grammars/rust/parser.dylib  # macOS only
cp queries/highlights.scm ~/.local/share/jig/grammars/rust/highlights.scm
```

Omit `src/scanner.c` if the grammar has no external scanner. On Linux, name the shared library `parser.so` and skip `codesign`.

Compiled parsers from Neovim work directly. Neovim's query files often use `#lua-match?`. Patterns with unsupported predicates are skipped while the rest of the query still runs.

The grammar folder is outside the default sandbox write rules, so sandboxed commands cannot write to it unless your [sandbox configuration](sandbox.md) allows writes there.
