# 8. Protocol and transport

`protocol/wire.zig` frames JSON lines. `protocol/protocol.zig` defines the requests, responses and messages. A client sends requests with ids. The core answers each with a response and sends messages without requests. The protocol version is 1, and it stays 1 while jig is v0. Namespaced tool names show with a slash, such as `agent/spawn`. The web UI's TypeScript types come from the Zig types (`web/protocol_ts.zig`), so the two cannot drift.

## Attach, subscribe and replay

Three requests do three jobs:

- `attach` registers a UI on the connection. An attached UI receives dialogs, option updates, and actions, and may answer dialogs, restart, or stop.
- `subscribe` follows one agent's live messages. A connection can hold several subscriptions. A client may subscribe without attaching.
- `replay` sends the past transcript of any agent, loaded or not, framed by `replay_start` and `replay_end`. With `limit` it sends one page. `before` takes the cursor from an earlier `replay_end` and fetches the page before it. A UI subscribes first and then replays, so it misses nothing in between.

## Requests

| Method | Purpose |
| --- | --- |
| `attach`, `detach` | Become a UI, or stop. `attach` carries the protocol version, the UI's name, its options, its actions and the MIME types it accepts. |
| `subscribe`, `unsubscribe` | Follow one agent, by id, or stop. |
| `replay` | Send a page of an agent's transcript. |
| `submit` | Send a prompt, with optional images, to an agent. `interrupt` set steers the current turn. |
| `interrupt` | End one agent's run. |
| `set_model`, `set_thinking`, `set_title` | Change one agent's model, level or title. |
| `run_action` | Run a core, tool or extension action on one agent, such as `"stop"` (`actions.stop`). |
| `stop_job` | Stop one background job. |
| `dialog_reply` | Answer or cancel a dialog. |
| `change_dir` | Move one agent while it does not run. |
| `sandbox_run` | A shim asks whether a sandboxed command may run. |
| `restart` | Replace the core with the binary on disk and keep the session (section 9). |
| `status` | Report the session id, directory, preview and status, without attaching. |
| `session_info` | Report the details of a session. |
| `stop` | End the session and the core. |

## Messages

- Transcript: `user_message`, `queued_prompt`, `prompt_start`, `prompts_returned`, `reply_start`, `text_delta`, `thinking_delta`, `stream_discard`, `tool_call`, `tool_start`, `tool_output`, `tool_progress`, `tool_result`, `event`, `notice`, `compaction`.
- Run lifecycle: `run_start`, `turn_end`, `run_end`.
- Replay: `replay_start`, `replay_end`, `resync`.
- State: `session`, `selection`, `models`, `usage`, `actions`, `vars`, `status`.
- Agents: `agent_start`, `agent_update`.
- Jobs: `job_start`, `job_end`, `job_remove`.
- Dialogs: `dialog_open`, `dialog_close`.
- Restart: `restart_pending`, `restarting`.
- UI actions: `run_action`.

Each message travels tagged with the agent whose subscribers receive it. A child's calls stay in its own transcript. `tool_call.parent` names the enclosing call for nested calls (for example, tool calls made inside a `lua` script), while `Agent.call` records the call that spawned a child agent. Prompt messages carry `from`, the sender's agent id, empty for the user.

Every agent has a `status`, sent to its subscribers when it changes, and an `agent_update` sent to every subscribed connection. Usage covers the agent and the agents below it. Each dialog names its agent.

## Outbox

Each connection has an `Outbox`. The core queues messages with `put` and never waits. A writer task drains the queue to the client. Adjacent deltas of one stream merge in place. Past `outbox_bytes` (8 MiB), the Outbox drops droppable messages until the writer catches up. The client then receives `resync`, the full state, and a fresh replay. Responses, returned prompts, dialogs and subscription ends are never dropped. Past 32 times the limit, the Outbox closes the client connection.

**Why it is this way**

- A slow UI never slows the core. A bounded outbox with merging and resync replaces backpressure.
- `attach` and `subscribe` stay separate. Events go only to subscribers.
- The core does no layout. Several transcripts are a UI feature built on subscriptions.
- UIs reach a core through the socket it already opens for the shims.
- The protocol stays at version 1 while jig is v0.
