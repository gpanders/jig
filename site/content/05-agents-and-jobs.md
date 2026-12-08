# 5. Agents and jobs

Agents work through a few primitives: spawn, send, wait, interrupt and stop. The model, Lua and the user use the same operations. A user prompt is a send from the user, who sits one level above the root.

## The agent tools

The model receives three agent tools and four job tools. Tool names use a namespace. Providers use `agent__spawn`, and the protocol uses `agent/spawn`.

| Tool | Purpose |
| --- | --- |
| `agent/spawn` | Adds a child with a title, an optional definition name and a first message. It returns immediately: "started agent N; job M tracks it". |
| `agent/message` | Sends text to one agent or a list of up to 64. With `interrupt`, it ends the current turn of each running recipient so it reads the message right away. |
| `agent/interrupt` | Ends the current run of an agent below the caller. Its jobs keep running. |
| `job/status`, `job/output`, `job/wait`, `job/stop` | Read, wait on or stop the caller's background jobs. |

1. [`Core.spawn`](core/core.zig:Core.spawn) creates the child's Session and posts `.spawn`.
2. [`Loop.startChild`](core/Loop.zig:startChild) checks the limits, adds the Agent to the tree, and sends `agent_start`.
3. [`Core.launchChild`](core/core.zig:Core.launchChild) sends the first message (as `agent/message` does) and opens the tracking job.
4. The tool call returns immediately: "started agent N; job M tracks it".

`startChild` refuses while the core is stopping, when `jig.limits.agents` children exist (default 64), or when memory runs out. `jig.limits.depth` caps nesting (default 2), and `jig.limits.jobs` caps running jobs (default 64). A nil limit means no limit. Each child writes its journal to `<session id>/agents/<n>.jsonl`.

## Work and ownership jobs

A send to an agent below the sender makes the sender own that work. The Loop keeps one `Core.Work` per sender and recipient, and a job tracks it. A second send while the work is open joins the same job. A send to an agent that is not below the sender, or from the user, creates no work.

When the recipient becomes quiescent, `finishWork` completes each work entry tracking it. The job ends with the header "agent N finished" and the recipient's last reply, or why its run ended. The owner receives the job's completion as an event, capped at 2048 bytes, and `job/output` reads the rest. `job/stop` on such a job stops the recipient. Prompts carry `from`, the sender's agent id, so the recipient and UIs can identify each message's sender.

## Children stay in the tree

A later message to a quiescent child runs it again. A send from above opens new work with a new job, and its owner receives an event once the child's work ends.

A child never leaves the tree. A quiescent child may unload its history, and the next input loads it again from its journal, so whether it is loaded never changes what it does. On resume, `restoreChildren` adds every saved child back to the tree without its history.

## Background jobs

`tools/job.zig` keeps one Jobs table per core. `jig.limits.jobs` caps the running jobs (default 64). Each agent keeps at most 16 ended jobs. When it passes that, the oldest job whose result was read goes first, and an unread job only after every read one. Ended jobs need no close.

Each tool declares `Tool.background`: always, allowed (the default) or never. An allowed tool gets a `background` boolean in its schema, and the registry strips it before the call. A tool that handles the background itself, such as bash, gets `ctx.background`. Any other tool runs as a generic job on a copy of its call context. `cd`, `edit`, `write`, the job tools and the agent tools never run in the background. Lua tools set `background` in `jig.tool`.

When a job ends, the core posts an event for the agent that started it: a header line and up to 2048 bytes of the result or of the kept output. `job/output` reads the rest.

UIs see jobs as `job_start`, `job_end` and `job_remove` messages. A background job's output streams as `tool_output` of its call. Job ids are strings, `<session id>/<n>`. A UI stops a job with `stop_job`.

**Why it is this way**

- An agent has three states: running, idle with jobs, and quiescent. The wire carries only running and idle, and UIs display "idle with jobs running" or "idle".
- The user and agents use the same operations, and the user is the parent of every root.
- Spawn, send, wait, interrupt and stop are the primitives. An ended agent is a quiescent one.
- The sender owns the work it sends to a descendant, as one job per recipient. Waking an agent makes no ancestor own it.
- The model gets `agent/spawn`, `agent/message` and `agent/interrupt`, and no stop tool. `job/stop` covers work an agent owns.
- The job tool is split into the `job/*` tools, and ended jobs need no close.
- Prompts carry their sender.
- A background job streams through `tool_output`, with no `job_output` message.
- `jig.limits.agents` and `jig.limits.jobs` default to 64, and nil means unlimited.
- Every job completion event carries a short capped result, and the job tools return the rest.
