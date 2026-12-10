# 8. Protocol and transport

`protocol/wire.zig` frames JSON lines. `protocol/protocol.zig` defines all requests, responses, and unsolicited messages. Clients tag requests with ids. The core answers each request with a matching response and pushes unsolicited messages as events occur. The protocol version stays at `1` while jig is in v0. Namespaced tool names use a slash (`agent/spawn`). The web UI's TypeScript definitions are generated from Zig types (`web/protocol_ts.zig`) so the two stay in sync.

The figure below holds traffic recorded between a UI and a core that runs on a fake model. Requests go from the UI to the core. Responses and messages go from the core to the UI. Select a scenario, step through it, and select a line to read what it means. The [protocol page](protocol) lists every request, message and error.

<!-- figure protocol -->

## Attach, subscribe, and replay

Three requests serve distinct roles:

- `attach` registers a UI on the connection. Attached UIs receive dialogs, option updates, and UI actions. They may answer dialogs. Any client may restart the core, stop a job, or stop the session.
- `subscribe` streams live messages for one agent. A single connection may hold multiple subscriptions. A client may subscribe without attaching. With `stream` false, each reply comes as one `reply` after the session records it, and tool output does not come. `replay` takes the same option.
- `replay` sends past transcript records for any agent (loaded or unloaded), framed by `replay_start` and `replay_end`. `limit` requests a single page. `before` passes the cursor from an earlier `replay_end` to fetch older records. UIs subscribe before replaying so no live messages are missed in between.

## Requests

| Method | Purpose |
| --- | --- |
| `attach`, `detach` | Register or unregister as a UI. `attach` includes the protocol version, UI name, options, actions, and accepted MIME types. |
| `subscribe`, `unsubscribe` | Start or stop following live messages for an agent id. |
| `replay` | Request one page of an agent's transcript. |
| `send_prompt` | Send a prompt (with optional images) to an agent. Setting `interrupt` steers the active turn. |
| `send_event` | Send an event to one or more agents. An idle agent starts a run unless `run_if_idle` is false. Setting `interrupt` steers each active turn. |
| `interrupt` | End one agent's active run. |
| `set_model`, `set_thinking`, `set_title` | Update an agent's model, thinking level, or title. |
| `run_action` | Invoke a core, call, or extension action on one agent, such as `"stop"` (`actions.stop`). A call action, such as `tool.stop`, names the running call with `call_id`. `tool_start` lists the call's actions. |
| `stop_job` | Stop one background job. |
| `dialog_reply` | Submit or cancel a dialog response. |
| `action_reply` | Return the result or error of a UI action that the core sent in `run_action`. |
| `change_dir` | Change an idle agent's working directory. |
| `sandbox_run` | Query the core from a shim to decide whether a sandboxed command may execute. |
| `restart` | Replace the core process with the binary on disk while preserving the session (section 9). |
| `status` | Query the session id, directory, preview, and state without attaching. Optional flags (`details`, `agents`, `jobs`, `dialogs`, `models`, `usage`, `vars`) select additional fields. |
| `stop` | Shut down the session and exit the core. |

## Messages

- Transcript: `user_message`, `queued_prompt`, `prompt_start`, `prompts_returned`, `reply_start`, `text_delta`, `thinking_delta`, `stream_discard`, `reply`, `tool_call`, `tool_start`, `tool_output`, `tool_progress`, `tool_result`, `event`, `display`, `notice`, `compaction`.
- Replay: `replay_start`, `replay_end`, `resync`.
- State: `session`, `selection`, `models`, `usage`, `actions`, `vars`, `surface_update`.
- Agents: `agent_start`, `agent_update`.
- Jobs: `job_start`, `job_end`, `job_remove`.
- Dialogs: `dialog_open`, `dialog_close`.
- Restart: `ui_options`, `restart_pending`, `restarting`.
- UI actions: `run_action`, `action_cancel`. A UI replies to each `run_action` once with `action_reply`, using the message's `id`. `action_cancel` ends an action whose caller no longer waits for the result.

A message for the subscribers of an agent is tagged with that agent. A child agent's tool calls stay in its own transcript. `tool_call.parent` identifies the enclosing call for nested calls (such as tool calls made inside a `lua` script), while `Agent.call` records the tool call that spawned a child agent. Prompt messages carry `from` (the sender's agent id, or empty for the user).

Agent messages go to every attached UI and to every client subscribed to that agent or an ancestor, so a UI can track each agent's state without a subscription. `agent_start` and `agent_update` carry an agent's metadata, such as its title and model, and its run state: when its run started or how it ended, its activity, its retry and its call count. Each change to any of these sends a full `agent_update`. A UI derives that an agent waits for the user from its open dialogs. The attach response holds the same metadata and run state for every agent. Usage aggregates an agent and its descendants. Every dialog identifies its target agent.

## Outbox

Each connection owns an `Outbox`. The core enqueues messages with `put` without blocking, while a dedicated writer task drains the queue to the client. Consecutive stream deltas merge in place. Above `outbox_bytes` (8 MiB), the Outbox drops droppable messages until the writer catches up, then sends `resync` followed by full state for attached UIs or a catch-up and fresh replay for unattached subscribers. Messages that a resync cannot restore are never dropped: responses, returned prompts, dialogs, new agents, UI options, restart notices, and UI actions. A resync sends an `agent_update` for every agent to attached UIs and current jobs as `job_start` to every client. The state that a resync sends does not count toward the limit. At 32 times the limit, the Outbox closes the client connection.

The figure below runs the `Outbox` compiled to WebAssembly, on one thread. Its limit is 128 bytes instead of 8 MiB. Press play to stream a reply. Slow the client down to see the outbox drop messages and resync the client.

<!-- figure outbox -->

**Why it is this way**

- A slow UI must never block the core. A bounded outbox with delta merging and resync replaces backpressure.
- Keeping `attach` and `subscribe` separate ensures events flow only to explicit subscribers.
- The core performs no layout. Multi-transcript views are built entirely on subscriptions.
- UIs connect over the same Unix socket the core already opens for sandbox shims.
- The protocol stays at version 1 while jig is in v0.
