# Protocol

A Jig core runs a session. A client can display the conversation, send prompts and respond to dialogs. Several clients can use the same core.

This page explains the order of requests and messages. `protocol-reference.md` in the installed documentation directory lists every request, result, message, and field.

## Connect to a core

Start a standalone core with `jig serve` or connect to a running session. Use a Unix stream socket at `<runtime>/<session id>/sock`. The adjacent `pid` file contains the core's decimal process ID. A directory can remain after a crash. Check that the socket accepts a connection.

Use the core's environment to find the runtime directory.

- On Linux, use `$XDG_RUNTIME_DIR/jig`. If the variable is empty or unset, use `/tmp/jig-<uid>` with your numeric user ID.
- On macOS, resolve symlinks in `$TMPDIR` and append `/jig`. If the variable is empty or unset, use the per-user temporary directory from `getconf DARWIN_USER_TEMP_DIR`. If the resolved directory is `/private/tmp` or `/tmp`, append `/jig-<uid>` instead.

You can also start `jig serve --stdio`. Write requests to its standard input and read standard output.

## Read and write lines

Write one UTF-8 JSON object per line. End each line with a newline and flush it. Buffer partial lines across reads. Ignore unknown fields.

On a Unix socket, the first request must fit within 1 MiB including the newline. The core closes the connection if the first line exceeds the limit.

- A request has an unsigned 32-bit `id`, a `method` and, when needed, `params`. Choose a different ID for each outstanding request on the connection.
- Each valid request receives one response with the same `id` and either `result` or `error`. Match responses by ID. A successful command can return `null`. On failure, use `error.code` to decide how to proceed. Display `error.message` if it is nonempty.
- A message has a `method` and no top-level `id`. It can include `params` and an `agent` ID. Messages can arrive before a response. Process them while waiting for any request to finish.

## Attach and load the conversation

Send these requests in order. If you already have the session ID, you can send all three without waiting for the responses. If `attach` fails, ignore everything that the core sends for the other two requests.

1. Register the UI. Always send the protocol version.

   ```json
   {"id":1,"method":"attach","params":{"version":1,"name":"example"}}
   ```

   On `incompatible`, the UI remains unattached. Stop and use a compatible client. On success, initialize the UI from `result.snapshot`. Use `result.snapshot.session.id` as the root agent ID. Replace `SESSION` below with this string.

2. Subscribe to future changes before requesting history. Otherwise you can miss messages between the replay and the subscription.

   ```json
   {"id":2,"method":"subscribe","params":{"agent":"SESSION","stream":true}}
   ```

3. Request the transcript. The response confirms acceptance. Keep reading until `replay_ended` for this agent.

   ```json
   {"id":3,"method":"replay","params":{"agent":"SESSION","stream":true}}
   ```

   Each finished reply comes as one `reply` message with its complete `text` and `thinking`. With `stream:true`, a reply in progress comes as `reply_started`, `text_delta` and `thinking_delta`, as in live streaming. `replay_started` and `replay_ended` have the same `params`:

   - `from` and `to` are the first and last ID that the page covers. The page replaces the entries that you have for those IDs.
   - `last` is the agent's last ID. When `to` equals `last`, the active turn follows the entries. Replace everything after the page too.

   To load a page at a time, set `limit` on the first request. For the page before it, send `replay` with `to` set to one less than `from`. When `from` is 0, you have reached the beginning. For a page that starts at a given ID, set `from` and `limit`. The core extends each page to whole steps and can end a large page early.

## Send a prompt and stream the reply

For a first test, use an idle root agent with no queued prompts. Send this line after replay ends.

```json
{"id":4,"method":"prompt_send","params":{"agent":"SESSION","text":"ping"}}
```

The response `{"id":4,"result":null}` confirms acceptance. Keep reading. If the agent can take the prompt, `user_message` adds it to the transcript. Otherwise the prompt waits in the agent's queue, and `user_message` arrives twice:

1. With `queued: true`, a `queue_ref`, and the content. Show the prompt in the queue.
2. With the same `queue_ref`, an `id`, and a `time`, but no `queued` and no `text`. Move the prompt from the queue to the end of the transcript.

A `post` waits in the same way. `prompts_returned.params.queue_refs` lists the prompts that left the queue without entering the transcript. `prompts_returned.params` also carries the combined `text` and `attachments` with rebased UTF-8 byte ranges so editors restore pastes, images, and unresolved references in place. The core sends the messages that wait after `subscribe` and after `messages_dropped`.

Send up to 64 attachments in `prompt_send.params.attachments`. Each entry has a `kind` and a half-open UTF-8 byte range `[start, end)` in the original prompt. Offsets start at zero.

- `image` contains `media_type` and base64 `data`. Omit `range` for an image without a marker.
- `paste` contains the text behind a paste marker.
- `reference` contains the accepted `provider` and `value`. The core resolves it before accepting the prompt. Plain text never triggers resolution.

Read providers from `attach.snapshot.attachment_providers`. Replace the list on `attachment_providers`. To request candidates, send `action_run` with `name: "complete"` and `args: { provider, query }`. Both the query and each candidate value exclude the trigger prefix.

In `user_message`, each occurrence links a range to an index in `payloads`. Use the occurrence's original spelling when restoring a shared reference.

Each resolved reference includes `provider`, `value`, `display` and `content`. The `content` tag is `text`, `json`, `image` or `sequence`. A sequence contains text and image items in order. Optional `details` stores JSON. Optional `presentation` overrides the default view. A value of `false` hides the reference view.

If a message without `text` has an unknown `queue_ref`, show a placeholder. Do not fail.

For messages with `agent` equal to the root ID, start a new reply at `reply_started`. Append each `text_delta.params` string without adding spaces or newlines. Keep `thinking_delta` separate. For example, a fake model sends this line.

```json
{"method":"text_delta","agent":"SESSION","params":"pong"}
```

On `stream_discarded`, remove the last `params.text` bytes from the UTF-8 reply buffer and the last `params.thinking` bytes from the reasoning buffer. Discard the calls whose IDs are in `params.calls`. A tool call can follow the text. Match tool updates and results by call ID. A single turn can include several replies. Each new `reply_started` begins a separate reply. One `reply_finished` ends it. With `stream:false`, use the complete `reply` messages instead.

Transcript entries carry an `id`. IDs increase through an agent's transcript. The ID of a streamed reply arrives in `reply_finished`. The reply's tool calls share it. A null ID means that the core cannot send the entry again, so keep the entry in memory.

Show `user_message` as a prompt from the user. Show `post` as text from another sender: an agent, an extension, a client, or jig, as `origin` specifies. A post from an agent has the agent's ID in `from_agent`. Jig's own posts have names without a dot, such as `job_end`. The model receives a post in `<message>` tags, not as a prompt from the user.

Namespaced tools use a dot in protocol messages. For example, `agent.spawn` appears in `tool_call.name`. Jobs and tool updates use the same spelling. The model and journal use `agent__spawn`.

**Use turn state to detect completion.** For `agent_updated`, match `params.agent.id` to the root ID. This session-wide message can omit the top-level `agent`. Wait for a non-null `params.state.started_ms`, then for it to become null. Check `params.state.ended.reason` for `completed`, `interrupted`, `failed` or `paused`. There is no separate end marker for a streamed reply. A dialog or a retry can pause output during a turn.

## Handle dialogs and UI actions

Track open dialogs by ID. Start with the snapshot and apply `dialog_opened` and `dialog_closed`. Ignore duplicate opens and closes. Another UI can answer first. Remove a closed dialog even if the user is still editing it.

For dialog 7 with one question, select the first option like this. Include one list per question in order. Option indices start at zero. Include `text` for typed input.

```json
{"id":5,"method":"dialog_reply","params":{"id":7,"answer":{"chosen":[[{"index":0}]]}}}
```

To cancel, use `{"cancel":{}}` as the answer. Available actions in `actions_available` can declare `params`. Prompt for missing parameters in order, call `action_options` with the collected `args` when a parameter has `dynamic:true`, and pass the final `args` object in `action_run`. If you advertise actions in `attach.actions`, handle incoming `action_run` messages. Return the action's `params.id` inside a new request. Set `outcome` to an object with either `result` or `error`. Omit `outcome` or set it to `null` for success without a value. Stop work on `action_cancel`.

```json
{"id":6,"method":"action_reply","params":{"id":9,"outcome":{"result":null}}}
```

## Track jobs and recover state

Track jobs by job ID separately from agents. Replace the job record on `job_started`, including completed jobs during recovery. Apply `job_ended` to that record. Remove entries on `job_removed`. Jobs can continue after the agent stops. To stop a job, send `job_stop` with its ID as `params`.

On `agent_removed`, remove the agent with that ID and its jobs. The core sends no `job_removed` for those jobs. Surfaces belong to the session and remain intact when their creator is removed. The core does not remove an agent while a client subscribes to that agent by ID. Leave agents with `hidden` set out of lists of agents, unless the user asks for them.

The core sends `messages_dropped` after it drops messages, followed by the current state. It does not send transcripts. Clear transcripts, queues, and partial replies for subscribed agents, and send `replay` for each transcript that the client shows. Attached UIs must clear published variables, including those from `agent_vars`, before applying new values. They also receive agent, surface, job and session updates. Keep the current UI options. Re-send active `surface_view` requests for any open surface panes. To refresh the open dialogs, send `status` with `{"dialogs":true}` as its params. Keep outstanding request IDs until their responses arrive or the connection closes.

An attached UI reports its active views of a surface with `surface_view`:

```json
{"id":8,"method":"surface_view","params":{"surface":"nvim","views":[{"cols":118,"rows":68}]}}
```

Each view entry carries positive paired dimensions: `cols`/`rows` (character cells), `width`/`height` (pixels), or both. Send an empty `views` array when no view displays that surface. The core clears a connection's views automatically on `detach` or disconnect.

## Search the transcripts

Send `search` to find entries in the transcripts of the session, including history that the client has not loaded. A client can search without attaching or subscribing:

```json
{"id":9,"method":"search","params":{"text":"timeout","kinds":["user_message","reply"],"limit":20}}
```

An entry must pass every filter. Without `agent`, the search covers every agent of the session. `text` matches one phrase, and ASCII letters match in either case. Use `tool` to find the calls and results of one tool, and `since` and `until` to select a time range. The search covers only entries that UIs show.

The result holds the latest hits first:

```json
{"id":9,"result":{"hits":[{"agent":"abc","kind":"reply","time":1700000000000,"call_id":"","snippet":{"before":"The ","match":"timeout","after":" is too short"},"id":41}],"cursor":"0:41.0.0"}}
```

When `cursor` is set, more hits remain. Send the same filters with `before` set to that cursor to get the next page. Do not parse the cursor. To show the history around a hit, send `replay` with its `agent` and a range that includes its `id`.

## Custom MIME types

Content parts form a recursive tree via `parts` (nested up to 16 levels deep) and carry a `bundle` map of MIME types to payloads plus an optional `layout` (`"stack"` by default, omitted on the wire when `"stack"`, or `"tabs"` for interactive tab bars). Declare supported MIME types in `attach.accept` so the core delivers matching entries and falls back to `text/plain` for unsupported types.

Jig defines two vendor MIME types:

- `application/vnd.jig.segments+json`: styled text encoded as a `Block` object (`{ "text", "runs" }`).
- `application/vnd.jig.input+json`: declarative text input (`{ "action", "placeholder"?, "label"?, "icon"?, "value"?, "field"?, "args"? }`). Submitting merges `args` with `{ [field]: typed_text }` (`field` defaults to `"text"`) and sends `action_run`.

See [Custom MIME types](ui.md#custom-mime-types) for full field schemas, limits, and UI behavior.

## Deferred content

A part can have a `deferred` field with an `id`, and the `mime` type and size in `bytes` of its source. Its `bundle` holds content to show in the meantime. In a `display` message, `bundle` has only `text/plain`: the caption, or the type in brackets such as `[text/csv]`. Request the rest with `content_read` when the part becomes visible:

```json
{"id":10,"method":"content_read","params":{"id":"<deferred id>","options":{"theme_mode":"dark"}}}
{"id":10,"result":{"mime":"image/svg+xml","value":"<svg>...</svg>","bytes":14}}
```

- `value` has the same encoding as an entry of `bundle`. Binary data is base64.
- `options` is any JSON value up to 16 KiB for [converters](tools-and-hooks.md#converters-jigconverter). See [Convert code blocks](#convert-code-blocks) for the fields that the bundled UIs send.
- The core uses the first of these that produces content (wildcards never match `text/html`):
  1. The source, when `attach.accept` lists its type exactly or it is `text/plain`.
  2. A conversion to a type that `accept` lists exactly.
  3. The source, when a wildcard in `accept` matches its type.
  4. A conversion to a type that a wildcard matches.
- The result is `null` when none does, or when the source cannot be read. Keep the content of `bundle` in that case.
- For a PNG, JPEG, GIF, or WebP image in a `display` message, `deferred.image_size` holds the `width` and `height` in pixels when the image specifies them. Use it to reserve space before the image arrives. For a JPEG, it reflects the rotation in its Exif data. A conversion can have another size.
- A client that is not attached, or that attached without `accept`, receives text and JSON/XML sources as `text/plain`, and `null` for binary sources, images, and HTML.
- The error code is `invalid` when no content has the ID, `busy` when too many requests wait, and `detached` when the client detaches before the response.
- `surface_updated` and the snapshot of `attach` hold the content that the client accepts in `bundle`. A part has `deferred` when a converter returns a type that the client prefers to that content. A client that does not send `accept` receives no `deferred` in surfaces.
- Equal content in a surface keeps its ID when the same agent updates the surface. The ID of replaced content is no longer valid. After a reload, the core sends `surface_updated` for the surfaces whose `deferred` fields changed.
- The ID of `display` content stays the same after the core restarts. Replay the transcript before you use the ID on a restarted core. Without a session directory, the core keeps the most recent 64 MiB in memory.

Equal requests share one conversion, and the core caches recent conversions until the configuration is reloaded. Request a conversion again after the theme or the configuration changes. For a client that sent `accept`, the result is a conversion when its `mime` differs from `deferred.mime`.

## Convert code blocks

An extension can register [converters](tools-and-hooks.md#converters-jigconverter) for the languages of fenced code blocks, such as `dot`. While one is registered, `actions` lists the hidden core action `convert`. The options of its `lang` parameter are the languages. An attached UI that shows a block in one of them can request a converted form:

```json
{"id":9,"method":"action_run","params":{"agent":"<agent id>","name":"convert","args":{"lang":"dot","data":"digraph { a -> b }","options":{"theme_mode":"dark","roles":{"normal":"#ececec","muted":"#9a9a9a"}}}}}
{"id":9,"result":{"mime":"image/svg+xml","data":"<svg>...</svg>"}}
```

- `lang` and `data` are the block's language and text. `data` can have up to 256 KiB.
- `options` is any JSON value up to 16 KiB. The core passes it to the converter without reading it. The bundled UIs send `theme_mode`, which is `"dark"` or `"light"`, and `roles`, which maps [role](ui.md#styled-text) names to `#rrggbb` colors. Send the same fields so that converters work with your UI. Leave out a role whose color is unknown.
- The result has a type that `attach.accept` matches. The core prefers a type that the list names exactly to one that only a wildcard matches. A wildcard never matches `text/html`. For each preference, the core runs a second converter on the output of the first when no single converter returns such a type. Binary data is base64.
- The result is `null` when no converter returns an accepted type. Show the code block in that case, and while the request is pending.

`convert` is available whether or not the agent runs, and `interrupt` does not stop it. For Markdown that belongs to no agent, use the session ID as `agent`. Equal requests share one conversion, and the core caches recent results until the configuration is reloaded. Requests wait while other conversions run. The error code is `busy` when too many wait.

Request only complete blocks that are visible, and keep few requests open at once.

## Watch or disconnect

A watch-only client can skip `attach`. Use the session ID from the socket directory or `status` result at `result.session.id`. Subscribe and replay as above. Leave dialogs and UI actions to attached UIs.

To watch every agent, omit `agent`. The subscription includes agents that start later. To receive only some messages, list their names in `events`. For example, this client receives notices, dialogs, and agent changes from the whole session:

```json
{"id":2,"method":"subscribe","params":{"events":["notice","dialog_opened","dialog_closed","agent_updated"]}}
```

`events` filters live messages and the current state that follows `subscribe` and `messages_dropped`. It does not filter responses, `messages_dropped`, or the result of a `replay`. An unknown name is an error. Without `agent` and `events`, the client receives every message of every agent.

A connection can combine one subscription for each agent with one for every agent. Each message arrives once if any of them selects it. For an agent with a subscription, that subscription's `stream` applies, also to a `replay`. Subscribing again to the same agent replaces `events` and `stream`. To end the subscription to every agent, send `unsubscribe` without `params`.

To leave, send `{"id":7,"method":"detach"}` if attached. Close the connection after the response. On EOF, fail outstanding requests. Their effects may already have occurred. Reconnect and reload state before deciding whether to retry.

A standalone core continues after clients disconnect. A core started with `--stdio`, such as one that the TUI or `jig web` starts, exits once the client on its standard input and every client that attached as a UI disconnected, even if watch-only clients are connected. Use `stop` only to shut down the core for everyone.
