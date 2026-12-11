# 5. Agents and jobs

Agents operate through five primitives: spawn, send, wait, interrupt, and stop. The model, Lua extensions, and the user all invoke the same operations. A user prompt is a send from the user, who acts as the parent of the root agent.

## The agent tools

The model receives three agent tools and four job tools. Tool names are namespaced. Providers use `agent__spawn` while the protocol uses `agent/spawn`.

| Tool | Purpose |
| --- | --- |
| `agent/spawn` | Creates a child agent with a title, optional agent definition name, and initial prompt. Returns immediately: `"started agent N; job M tracks it"`. |
| `agent/message` | Sends text to one agent or a list of up to 64 agents. Setting `interrupt` ends the current turn of each running recipient so it reads the message right away. |
| `agent/interrupt` | Ends the current run of a descendant agent without stopping its jobs. |
| `job/status`, `job/output`, `job/wait`, `job/stop` | Inspect, wait on, or stop the caller's background jobs. |

Spawning a child follows four steps:

1. [`Core.spawn`](core/core.zig:Core.spawn) creates the child's `Session` and delegates to [`Core.launchChild`](core/core.zig:Core.launchChild).
2. [`Loop.startChild`](core/Loop.zig:startChild) validates the active child limit, registers the agent, publishes `agent_start`, and delivers the initial message in one loop turn.
3. [`Core.launchChild`](core/core.zig:Core.launchChild) opens the tracking job for the returned work record.
4. The tool call returns immediately: `"started agent N; job M tracks it"`.

`startChild` rejects spawns while the core is stopping, when `jig.limits.agents` active (non-quiescent) children already exist (default 64), or on allocation failure. Quiescent child agents do not count toward `jig.limits.agents`, and waking a quiescent child via `agent/message` or `send_prompt` enforces the same cap. `jig.limits.depth` caps nesting depth (default 2). `jig.limits.jobs` caps concurrent running jobs (default 64). A `nil` limit disables the cap. Each child writes its journal to `<session id>/agents/<n>.jsonl`.

## Work and ownership jobs

Sending a message to a descendant agent makes the sender the owner of that work. The Loop tracks one `Core.Work` record per sender-recipient pair, backed by a job. Sending another message while work is still open joins the existing job. Messages from the user or to non-descendants create no ownership work.

When the recipient becomes quiescent, `finishWork` completes every work record tracking it. The job finishes with the header `"agent N finished"` followed by the recipient's last reply or failure reason. The owner receives a completion event capped at 2048 bytes. `job/output` reads any remaining output. Calling `job/stop` on an ownership job stops the recipient agent. Prompts include `from` (the sender's agent id) so recipients and UIs can identify each sender.

## Children stay in the tree

Sending a later message to a quiescent child starts a new run. A message from an ancestor opens a new ownership job whose completion event notifies the sender once the child finishes.

Children remain in the tree permanently. A quiescent child may unload its conversation history and reload it from disk on its next input without changing behavior. On session resume, `restoreChildren` registers every saved child in the tree without loading its history upfront.

## Background jobs

`tools/job.zig` maintains one `Jobs` table per core. `jig.limits.jobs` caps running jobs (default 64). Each agent retains at most 16 finished jobs. When that limit is exceeded, the oldest job whose output has been read is evicted first, followed by unread jobs. Finished jobs require no explicit close.

Each tool sets `Tool.background` to `always`, `allowed` (default), or `never`. Allowed tools receive a `background` boolean in their schema, which the registry strips before invocation. Tools with native background handling (such as `bash`) read `ctx.background`. Other tools run as generic background jobs on a cloned call context. `cd`, `edit`, `write`, job tools, and agent tools never run in the background. Lua tools configure `background` in `jig.tool`.

When a background job finishes, the core posts an event to the owning agent containing a header line and up to 2048 bytes of output. `job/output` retrieves the rest.

UIs track jobs through `job_start`, `job_end`, and `job_remove` messages. Background job output streams through `tool_output` on the originating tool call. Job ids are strings formatted as `<session id>/<n>`. A UI cancels a job with `stop_job`.
