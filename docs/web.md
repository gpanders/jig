# Web UI

`jig web` serves Jig's web UI and its protocol over HTTP. The web UI attaches with the name `"web"`. [User interface](ui.md#options) lists its options. Another web UI can use the same [HTTP API](#http-api).

## Run

```sh
jig web
jig web --port 7419 --token-file ~/.local/state/jig/web-token
jig web -- --no-session
```

`jig web` listens on `127.0.0.1` and prints a URL with a token. Open the full URL, because the page cannot show any sessions without the token. Use it to attach to any live core on the machine, resume a saved session, or start a new session. Arguments after `--` go to the cores that `jig web` starts.

To limit `jig web` to one session or core socket, use `--attach`. `jig web` then exits when that core stops:

```sh
jig web --attach <session-id> --port 0
jig web --attach unix:///path/to/sock --port 0
```

- `--port PORT` sets the port. The default is `7419`. `0` picks a free port.
- `--attach TARGET` attaches to a session ID or a core socket (`unix://PATH`). A session without a live core resumes from disk.
- `--jig PATH` sets the `jig` binary that starts cores. The default is the running `jig` executable.
- `--token-file PATH` reads the token from a private (`0600`) file, or writes a new token to it. The URL then stays the same across restarts.
- `--assets-dir DIR` serves the files in `DIR` instead of the bundled UI.

Close the terminal or press Ctrl+C to stop `jig web`. To keep it running after the terminal closes, start it with `nohup`.

Send `SIGUSR1` to `jig web` to restart it in place with the same port and token. Connected pages then reload. If the `jig` file is missing or cannot run, `jig web` prints an error and keeps running.

## Use

The sidebar groups sessions by the persisted session variable configured in the `group_by` [UI option](ui.md#options) (default `"project"`, falling back to the session's working directory; see [examples/hooks/project.lua](../examples/hooks/project.lua) to resolve jj workspaces and git worktrees to their main checkout) and lets you pin projects to the top, collapse, expand or fold (`Show more` / `Show less`), search projects and transcript contents (showing matching excerpts), or sort projects and sessions (by creation time by default for stable order, or by last update time or project name, with a reverse toggle). Hover a session to open it in a new tab or split, pin it to the top of its project, archive it from the sidebar (toggle archived sessions back into view at the bottom of the list), unload a live session, or permanently delete an inactive session. Click a session to focus its existing tab or pane if it is already open (or open it in the focused pane otherwise), middle-click (or Cmd/Ctrl-click) to open it in a new tab, or Alt-click to open it in a split. Loaded sessions render in normal text while unloaded sessions render dimmer. A status dot mirrors the TUI's program status: pulsing blue while an agent works, orange while it waits for you, red after a turn fails, and green when a reply finished unread. A gray ring marks an idle session whose background jobs still run. The number of jobs shows under its name. Other idle sessions with no unread reply show no mark. A collapsed project keeps the mark of its highest-priority session. The current activity shows under the name, and sessions in a workspace or subdirectory show their relative path. If the session has a live core, the page attaches to that core. If not, `jig web` starts `jig serve --stdio --session ID` in the session's directory. Drag the sidebar's right edge to resize it, or double-click the edge to reset its width. The `+` button starts a new session in the current directory, each project header has its own `+` button, and the folder-plus button (or `New session in directory…` in the command palette) opens a directory picker with path completion. The open session's active child agents (running, waiting, failed, with running jobs, or currently viewed) show under it as a tree, which its arrow folds. Finished child agents collapse behind a `N finished` toggle (newest first, with `Show more` / `Show less` when expanded). Each agent has a mark and an activity line, as a session does. The ring marks an idle agent while a job that it started still runs. A gray dot marks an agent that is idle and has nothing left to do. Click an agent in the sidebar, or click the open icon on its `agent.spawn` tool call in the transcript, to show its transcript in the pane. Alt-click a session, agent, or open icon to show it in a new pane beside the pane. The URL's fragment holds the focused pane's agent ID, so a copied link opens the same session and agent.

### Panes and tabs

The page shows one pane at first. A pane shows one agent: its transcript, its queue, its background jobs, its usage and its own prompt box. Prompts, actions, Stop, the model and the thinking level in a pane go to that pane's agent. Any pane can show any agent of any session, and several panes can show the same agent. A click in a pane focuses it. The header's title and the sidebar follow the focused pane.

- The top header has buttons to split the focused pane right or down (on wide screens) and open a new tab.
- While a tab has more than one pane, each pane has a header with the agent's name, title, state (`waiting`, `running`, `failed`, `idle with jobs running`, or `idle`) and run time, and buttons to split it right or down, zoom it and close it.
- Panes in a split start with equal sizes; drag a divider to resize panes or double-click it to equalize them. Splits in the other direction nest.
- Zoom shows the focused pane over the whole tab, until you zoom again or split.
- Closing a tab's last pane closes the tab. The last pane of the last tab does not close.
- Each tab has its own panes and focused pane. A tab bar shows while there is more than one tab: each tab's number, its focused pane's agent, a program-status dot (orange when waiting for you, pulsing blue while working, red after a failed run, or green for an unread reply) or a gray ring while its idle agent has background jobs running, and a `+` button to open another tab. Drag a tab along the bar to reorder it.
- To move a pane, drag its header. To move a surface, drag its pane or its entry in the `Surfaces` menu. To move a tab into a split, drag it down out of the tab bar. Over a pane, the panes show the layout after the drop. Over the tab bar, a mark shows where the new tab goes. Press `Escape` to cancel the move.
  - Drop it on the tab bar to put it in a separate tab.
  - Drop it near an edge of a pane to split that pane. A tab moves with all of its panes.
  - Drop a pane in the middle of another pane of the same tab to swap them.
  - Hold a pane over a tab to open that tab.
- The command palette (`ctrl+k` / `cmd+k`) lists available core actions (such as `Stop` while an agent runs or has jobs) and extension actions. It also splits right or down or opens a new tab on the focused pane's agent, switches the focused pane's agent (showing each agent's state and current activity), and moves focus, closes, zooms, and switches panes and tabs.
- The layout and unsent prompt text stay after a reload of the browser tab.
- The page keeps one connection for each session that a pane shows. It closes the connection when the last pane on that session closes.
- While the panes show more than one session, each question dialog names its session.
- On a narrow screen, a tab shows only its focused pane. See [On a phone](#on-a-phone).

The command palette lists the core's actions and the page's commands, such as a new session, session info, a model or a thinking level. Open it with Ctrl+K, Ctrl+Shift+P (Cmd on macOS), or the `>_` icon. Type to filter the list. Press Enter to run the selected command. Click the `i` icon in the header (or run `Session info` from the command palette) to view and copy the session ID, directory, journal file, socket path, process ID, message counts, and token/cost usage.

The settings (the gear icon) choose the theme, the fonts, the column width, the footer, the [notifications](#push-notifications), and how the transcript shows [tool icons and names](ui.md#options), [grouped calls](tui.md#transcript), thinking, and timestamps. The browser keeps each value that you change. See [Options](#options) for the values and for their defaults in `init.lua`.

- In the prompt box, press `Enter` to send, `Shift+Enter` for a newline, and `Alt+Enter` to interrupt an active turn and send immediately.
- When you scroll up, a "Jump to bottom" pill appears over the transcript. It changes to "New output" when output arrives. The arrows at its ends jump to your previous or next prompt. A narrow pane hides the arrows.
- On a touch screen, `Enter` adds a newline. Tap the send button to send.
- A prompt sent during a turn waits in a queue and shows dimmed above the prompt box. `Send now` interrupts the turn and sends it. The pencil button puts it back in the prompt box.
- Paste, drag-and-drop, or attach images from the composer. The images go to the model with the prompt and show in the transcript.
- Typing a registered attachment prefix (such as `@` for files) at the start of the prompt or after whitespace opens a completion list above the prompt box. Use `ArrowUp`/`ArrowDown` and `Enter`/`Tab` (or click/tap) to accept, or `Escape` to dismiss. Selecting a separator-terminated entry navigates into the next level without attaching it. Accepted references are highlighted in the prompt box and saved with the draft across reloads. On a touch screen, tapping a suggestion inserts it without submitting, and `Enter` with no open list still inserts a newline.
- Submitted reference attachments appear as expandable rows beneath the prompt bubble showing the reference identifier, optional summary, and `Path only` when file contents were omitted. Expand a row to view its custom body or formatted content, toggle `Raw` to inspect captured model text, or use the copy button to copy the underlying model text.
- Record a voice prompt with the microphone button or `Ctrl+M`, which are available when a [transcription model](configuration.md#transcription-model) is available. While you record, a live waveform of the microphone's volume replaces the text box. Text that you typed before shows dimmed above it. Press `Enter` or the send button to send the recording at once, or press `Ctrl+M` or the stop button to attach it and add text or images. `Esc` discards the recording. The sent recording shows as an animated waveform until its text replaces it. The model and the transcript receive the transcribed text. If the prompt fails, the recording returns to the prompt box so that you can send it again.
- Click the text or the chevron of a tool call to expand or collapse it.
- An expanded tool call shows its input above its output in one card. A call whose input is only the text of its row, such as `read`, shows only its output. The input and the output each show at most 20 lines and scroll when they are taller. `Show all` below the text shows all of it. The output of a running call follows its end until you scroll up. Scroll down to the end to follow it again.
- The copy buttons in the card copy the input or the output as plain text. Markdown copies as its source.
- Hover over the text of a tool call to see the tool's full name.
- Inline `display` items render `text/html` and `image/svg+xml` in sandboxed iframes (`sandbox="allow-scripts"` without `allow-same-origin`) with synced theme variables, auto-sizing height (`Expand` / `Fit`), and `Open` in a sandboxed browser tab. Tool call and result boxes continue highlighting HTML as source code.
- An image in Markdown shows only when its data is in the text as a `data:` URL. Any other image is a link, so that a reply cannot send a request without a click.
- Fenced `mermaid` blocks in Markdown and `text/vnd.mermaid` bundles render as diagrams. The web UI supports the same diagram types as the [TUI](tui.md) and shows other diagrams as code. A `click` statement with a URL makes its box a link. It also draws the colors that a diagram sets. A diagram that is wider than its pane scrolls sideways.
- A fenced code block shows as a picture, a diagram, a sandboxed HTML page, or text when an extension registers a [converter](tools-and-hooks.md#converters-jigconverter) for its language. The web UI requests the conversion when the block is complete and visible, and shows the code until the result arrives. A converted block copies as its source. The converter receives the [colors](tools-and-hooks.md#converter-colors) of the theme.
- The web UI requests the content of a `display` item, or of a surface part that needs a converter, when it becomes visible. The caption shows until the content arrives. An updated surface part keeps its old content until the new content arrives.
- Each browser tab is a separate UI client, so several tabs can be open at once on the same or different sessions.
- When the core restarts, each browser tab reconnects and attaches to the new core. A page that lost its connection also reconnects when it becomes visible or the network returns.
- `Reload` in Settings or `Restart` in the command palette reloads configuration and extensions in place when the binary is unchanged, or restarts the active core and `jig web` at the next safe point (use `Cancel restart` or `Force restart` while pending; see [Sessions and restarts](getting-started.md#sessions-and-restarts)).

### Search

`web.search` (`ctrl+shift+f` or `super+shift+f`), or "Search transcript" in the command palette, searches the focused pane's transcript, including history that is not loaded. A find bar opens and the transcript moves to the latest match.

- `up` and `down` go to the previous and the next match in the transcript. `enter` and `shift+enter` do the same, but `enter` first shows the selected match if the transcript does not. They also work as `f3` and `shift+f3` outside the search field.
- **Prompts**, **Replies**, and **Tools** limit which entries match.
- The list button expands the find bar to a side pane that lists the matches in transcript order, with the latest last. Click a match to show it. Drag the pane's edge to resize it, or double-click it to reset its width.
- **All agents**, or the key again, searches every agent in the session. Typing then updates only the list. A match shows in its agent's transcript. The list groups the matches by agent or sorts them by time.
- `esc` closes the search and leaves the transcript where it is.

A search skips thinking while it is hidden.

### On a phone

On a narrow screen, the session list covers the page. The sessions that need you, the ones that are working, and the pinned ones come first. The rest are grouped by project, as in the sidebar. Each group lists loaded sessions before unloaded ones, which render dimmer. Projects and sessions otherwise list the latest change first, and pinned projects come before the others. An idle session whose background jobs still run stays in its project, with a gray ring and the number of jobs. Tap a project to collapse or expand it.

- Tap a session to open it. The back button, or the system's back gesture, returns to the list. A child agent opens as another screen after its session.
- Swipe a session to the left to pin it, archive it, or show more actions, such as unload and delete.
- `New` starts a session in a recent project or in another directory.
- The header of a session shows the session's directory, or the number of running jobs. Tap the jobs to list them, open them in the transcript, or stop them. Tap the title for the session info. The `…` button has more actions, such as rename and settings.
- The `>_` button in the prompt box opens the commands in a sheet. Type to filter them.
- Drag a sheet down to close it.
- A question opens as a sheet over the transcript. Close the sheet to read the transcript. `Answer` opens the sheet again.
- There are no splits and no tab bar.

In a long session, the page first shows the newest messages and adds older ones as you scroll up. The browser's find command searches only the messages already shown.

### Install as an app

Add the page to a phone's home screen, or use the browser's install command. Install it from the URL that `jig web` prints, because the app opens the URL that it was installed from. Use `--token-file` so that the token in that URL stays valid after `jig web` restarts. The app reopens its last layout and unsent prompt text.

If the page cannot load because `jig web` is unreachable, a screen with a `Try again` button shows instead. The screen also checks the connection every few seconds and opens the page when `jig web` answers. This needs an `https` or `localhost` URL, and the page must have loaded once before.

### Options

Set the web UI's defaults in `init.lua`:

```lua
jig.on("ui_attach", function(_, event)
  if event.name ~= "web" then return end
  event.options.scheme = "dark"
  event.options.font = { reply = "Charter", size = 18 }
  event.options.footer = {
    "cwd", "var.branch", "spacer", "model", "thinking",
    { part = "context", as = "ring" },
  }
end)
```

| Option | Default | Description |
| --- | --- | --- |
| `theme` | `"neutral"` | Colors: `"neutral"` or `"warm"`. |
| `scheme` | `"system"` | `"system"`, `"light"`, or `"dark"`. |
| `width` | `"medium"` | Column width: `"narrow"`, `"medium"`, or `"full"`. |
| `font` | | `reply`, `interface`, and `code` are font names, or `"system"`. `size` is the size of replies in pixels, from `12` to `28`, defaulting to `16`. A device without the font uses its system font. |
| `footer` | | The parts next to the message box, from left to right. See [Footer parts](#footer-parts). |
| `thinking` | `"hidden"` | `"hidden"`, `"collapsed"`, or `"expanded"`. |
| `tools` | `"coalesced"` | `"coalesced"`, `"collapsed"`, or `"expanded"`. |
| `tool_group_min` | `4` | Minimum number of consecutive completed tool calls collapsed into a group when `tools` is `"coalesced"` (at least `2`). |
| `tool_presentation` | `"icon"` | [Tool icons and names](ui.md#options): `"icon"`, `"name"`, `"both"`, or `"neither"`. |
| `divider` | `900` | Seconds between two prompts that put a divider between them. |
| `timestamps` | `false` | Whether messages show their time. |
| `group_by` | `"project"` | Persisted session variable that groups the sidebar's sessions. `""` groups by working directory. |
| `keys` | | Key bindings, oldest first. The table holds the default bindings when hooks run. See [Key bindings](#key-bindings). |
| `icons` | `{}` | Maps icon names to `<svg>` markup, bare SVG path `d` strings, or `false`. `icons = false` disables all icons. |

An invalid value emits a notice and keeps that option's default.

The settings change these options for one device, except `tool_group_min`, `divider`, `group_by`, `keys`, and `icons`. A value from the device wins over `init.lua`. The settings mark each value that the device changes or that `init.lua` sets. `Reset` removes the device's values. `Copy as Lua` copies them as a hook for `init.lua`.

#### Key bindings

Each entry in `event.options.keys` is `{ key, action?, args? }`, as in the TUI. See [Bind keys](keys.md#bind-keys) for the key names and the order of bindings.

```lua
jig.on("ui_attach", function(_, event)
  if event.name ~= "web" then return end
  local keys = event.options.keys
  table.insert(keys, { key = "alt+r", action = "web.record" })
  table.insert(keys, { key = "ctrl+shift+e", action = "compact" })
  table.insert(keys, { key = "ctrl+k" })
end)
```

The web UI has these actions, with their default keys:

- `web.command_palette` (`ctrl+k`, `super+k`, `ctrl+shift+p`, `super+shift+p`): opens or closes the command palette
- `web.search` (`ctrl+shift+f`, `super+shift+f`): opens the [search](#search). While it is open in the focused pane, switches between the pane's agent and all agents. Otherwise it moves to the focused pane.
- `web.record` (`ctrl+m`): starts a voice recording, or stops it and attaches it to the prompt. Available when a [transcription model](configuration.md#transcription-model) is available and no recording is attached.
- `web.prev_prompt` (`alt+up`), `web.next_prompt` (`alt+down`): scroll to your previous or next prompt. After the last prompt, `web.next_prompt` jumps to the bottom. `web.next_prompt` is available while the transcript does not follow new output.

A key can also run a [core action](keys.md#core-actions) or an [extension action](keys.md#extension-actions) of the focused pane's agent. If the action needs a parameter that `args` does not set, the command palette asks for it.

- Key sequences, modes, and actions of a single tool call are not supported.
- While the settings or another window covers the page, only `web.command_palette` runs. An agent's question on a wide screen does not cover the page.
- In a text field, a key that types a character does so and does not run its binding. Use `ctrl`, `alt`, or `super` in keys that must work there.
- The browser or the operating system can reserve a key. The page does not receive it.

An invalid binding emits a notice. The other bindings still apply.

#### Footer parts

- `"cwd"`: the working directory
- `"spacer"`: takes up free space. Several spacers share it equally.
- `"title"`: the session's title
- `"model"` and `"thinking"`: menus that change the model and the thinking level
- `"context"`: how full the context is. Use `{ part = "context", as = "ring" }` to choose `"bar"`, `"ring"`, `"percent"`, or `"tokens"`. The default is a ring on a phone and a bar elsewhere.
- `"usage.cost"`, `"usage.input"`, `"usage.output"`, and `"usage.cache_hit"`: the session's estimated cost, tokens, and cache hit rate
- `"var.NAME"`: a variable that a script sets with `jig.vars.set`
- `{ text = "..." }`: fixed text

A part without a value is hidden. On a phone, the default footer leaves out the working directory.

### Push notifications

`jig web` can notify you when no page is open. It sends a notification when:

- a session waits for your answer
- a turn fails
- a turn of 30 seconds or more finishes, if you turn on `Finished runs`
- a Lua script calls `jig.notify` with an [`alert`](tools-and-hooks.md#notices)

This includes sessions that run in a terminal.

Turn on `Notifications` in the settings, then choose the events for this device. This needs:

- a browser with Declarative Web Push, such as Safari. On an iPhone or iPad, first [install the page as an app](#install-as-an-app).
- a page with an `https` URL. Use a proxy with a certificate.

A notification shows the session's title and the question or error. An alert shows its own title and text. Turn off `Show session details` to show only the kind of event. Tap a notification to open its session. The badge on the app's icon is the number of sessions that wait for you.

The notifications go through the browser vendor's push service, encrypted for your device. Jig keeps the subscriptions in `~/.local/state/jig/web-push.json`, or under `$XDG_STATE_HOME/jig`. Alerts from before `jig web` started are not sent. Only one `jig web` process sends notifications: the first one that starts without `--attach`.

### Open from another device

`jig web` listens only on `127.0.0.1`. To open it from another device, put a proxy in front of it that sets the `Host` header to `127.0.0.1:PORT` or `localhost:PORT`. Anyone who has the URL can control Jig, so restrict who can reach the proxy.

## Serve another web UI

Put the UI's files in a directory and start `jig web --assets-dir DIR`. A request for a path serves the file at that path in `DIR`. A path that ends in `/` serves the `index.html` file in that directory. The file extension sets the content type.

To build Jig without the bundled UI, add `-Dweb-ui=false` to `zig build`. This build does not need Node.js. Without `--assets-dir`, `jig web` then serves only the HTTP API.

## HTTP API

`jig web` accepts only requests with a `Host` of `127.0.0.1:PORT` or `localhost:PORT`. All API requests need the `token` query parameter. Files of the UI and of the docs do not need it. `jig web` also refuses API requests that a browser sends for another web page or for an artifact. These checks stop other web pages and artifacts from sending prompts to an agent.

| Request | Does |
| --- | --- |
| `GET /connect` | Connects one UI client to a core over a WebSocket. |
| `POST /open` | Makes sure that a core runs a session. |
| `POST /unload` | Stops the live core for a session. |
| `GET /sessions` | Lists saved and live sessions. |
| `DELETE /sessions` | Permanently removes a saved, inactive session. |
| `GET /search` | Searches saved session transcripts by text. |
| `GET /status` | Gets the state of each live core. |
| `GET /push` | Gets the server key for push subscriptions. |
| `POST /push` | Adds or replaces a push subscription. |
| `POST /push/remove` | Removes a push subscription. |
| `GET /doc/PATH` | Gets a file of the installed docs, such as `/doc/index.md`. |
| `GET /dirs` | Lists local subdirectories matching a path prefix. |
| `POST /reload` | Restarts `jig web` in place with the same port and token. Returns 503 if the `jig` file is missing or cannot run. |

### Connections

`GET /connect?token=TOKEN&session=ID` opens a WebSocket that connects a new UI client to the core of session `ID`. If no core runs the session, `jig web` starts one. Without `session`, it connects to the core of the `--attach` target, or else to the newest live session. `jig web` compresses its messages if the client offers `permessage-deflate`.

Each text message holds one JSON object. The client sends [protocol](protocol.md) requests, and `jig web` passes them to the core in order. The client receives the core's responses and notifications, and these events from `jig web`:

- `{"event":"status","data":STATUS}`: the state of each live core, in the format of [`GET /status`](#sessions). It comes first and after each change.
- `{"event":"reload"}`: `jig web` is restarting. Reload the page when `/status` answers again.
- `{"event":"end"}`: the core stopped.

The client must attach before the core sends it messages. To skip a round trip, add `attach=PARAMS`, where `PARAMS` is the JSON params of the `attach` request. `jig web` then sends `attach` with ID 1, `subscribe` for the session with ID 2, and `replay` with ID 3. Add `limit=N` to limit the first page of the replay to `N` records.

If `jig web` cannot connect the client, it closes the WebSocket with one of these codes:

| Code | Cause |
| --- | --- |
| 4400 | `attach` is not a JSON object. |
| 4404 | There is no such session, or no session to connect to. |
| 4503 | The session's core does not answer. |

### Sessions

`POST /open?token=TOKEN` with the body `{"session":"ID"}` starts a core for session `ID` if none runs. Use `{"session":"new","cwd":"DIR"}` to start a new session in directory `DIR` (leading `~` expands to `HOME`; omit `cwd` to inherit `jig web`'s working directory). The body `{}` opens the session of the `--attach` core, or else the newest live session. The response is `{"session":"ID"}`, or `{"session":null}` when there is no session to open. The status is 503 when the session's core does not answer.

`POST /unload?token=TOKEN` with the body `{"session":"ID"}` stops the live core for session `ID`, ends any browser connections to it, releases its lock and socket, and returns `204 No Content`. It returns `404 Not Found` when no live core is running for `ID`.

`GET /dirs?token=TOKEN&path=PREFIX` lists up to 64 subdirectories matching `PREFIX` as a JSON array of absolute paths. A trailing `/` (or `~` or empty `path`) lists the subdirectories inside that directory; otherwise the last component filters by case-insensitive prefix. Hidden directories appear only when the prefix starts with `.`.

`GET /sessions?token=TOKEN&cwd=DIR` lists the saved sessions of directory `DIR`. Add `all=1` to list the sessions of all directories. Each entry has these fields:

- `id`, `cwd`, `vars`, `title` and `preview` (`vars` holds the session's persisted variables as a JSON object)
- `mtime_ms`: the time of the last change, in milliseconds since the epoch
- `locked`: whether a core holds the session
- `live`: `working`, `idle`, `blocked`, `error`, or `null` without a live core
- `activity`: the activity of the running agent or of the oldest open dialog, the error of a failed run, or `null`
- `jobs`: the number of running background jobs
- `older_core`: whether a core that `jig web` cannot reach holds the session

`GET /status?token=TOKEN` returns an object that maps the session ID of each live core to its `state`, `activity`, and `jobs`.

`GET /push?token=TOKEN` returns `{"key":"KEY"}`, the VAPID public key as unpadded base64url. Pass it as `applicationServerKey` when you subscribe. `POST /push?token=TOKEN` adds a subscription and returns `204 No Content`. The body has these fields:

- `endpoint`: the subscription's `https` URL
- `p256dh` and `auth`: the subscription's keys as unpadded base64url
- `page`: the `https` URL of the UI, without a fragment. A notification opens this URL with the session ID as its fragment.
- `details`: whether notifications show titles, questions, errors, and alerts. The default is `true`.
- `events`: the events to send notifications for, as booleans: `waiting`, `failed`, `finished`, and `alert`. Each is `true` by default, except `finished`.

`POST /push/remove?token=TOKEN` with the body `{"endpoint":"URL"}` removes a subscription.

`DELETE /sessions?token=TOKEN&session=ID` removes the saved journal and companion directory for session `ID` and returns `204 No Content`. It returns `409 Conflict` if a live core holds the session, or `404 Not Found` if no saved session matches `ID`.

`GET /search?token=TOKEN&q=QUERY` searches saved session transcripts for all whitespace-separated case-insensitive terms in `QUERY` (across titles, messages, thinking, and the calls and results that the transcript shows). It returns up to 50 matches sorted newest first as `[{"id":"ID","snippet":"..."}]`.

