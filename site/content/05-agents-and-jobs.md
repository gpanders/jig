# 5. Agents and jobs

Agents work through a few primitives: spawn, send, wait, interrupt and stop. The model, Lua and the user use the same operations. A user prompt is a send from the user, who sits one level above the root.

## The agent tools

The model gets three agent tools and four job tools. Tool names use a namespace. Providers see `agent__spawn`, and the protocol shows `agent/spawn`.

| Tool | What it does |
| --- | --- |
| `agent/spawn` | Adds a child with a title, an optional definition name and a first message. It answers at once: "started agent N; job M tracks it". |
| `agent/message` | Sends text to one agent or a list of up to 64. With `interrupt`, it ends the current turn of each running recipient, so it reads the message at once. |
| `agent/interrupt` | Ends the current run of an agent below the caller. Its jobs keep running. |
| `job/status`, `job/output`, `job/wait`, `job/stop` | Read, wait on or stop the caller's background jobs. |

1. [`Core.spawn`](core/core.zig:Core.spawn) creates the child's Session and posts `.spawn`.
2. The Loop's `startChild` checks the limits, adds the Agent and sends `agent_start`.
3. It answers the tool call at once: "started agent N; job M tracks it". The job tracks the work of the first message.
4. The caller then sends the first message, as `agent/message` would.

[`Core.spawn`](core/core.zig:Core.spawn) creates the child's Session, and [`Loop.startChild`](core/Loop.zig:startChild) adds it to the tree and sends `agent_start`. `startChild` refuses while the core stops, when `jig.limits.agents` children exist (default 64) or when memory runs out. `jig.limits.depth` caps nesting (default 2), and `jig.limits.jobs` caps running jobs (default 64). A nil limit means no limit. Each child writes its journal to `<session id>/agents/<n>.jsonl`.

## Work and ownership jobs

A send to an agent below the sender makes the sender own that work. The Loop keeps one `Core.Work` per sender and recipient, and a job tracks it. A second send while the work is open joins the same job. A send to an agent that is not below the sender, or from the user, creates no work.

When the recipient turns quiescent, `finishWork` completes each work that tracks it. The job ends with the header "agent N finished" and the recipient's last reply, or why its run ended. The owner gets the job's end as an event, capped at 2048 bytes, and `job/output` reads the rest. `job/stop` on such a job stops the recipient. Prompts carry `from`, the sender's agent id, so the recipient and the UIs know who wrote each message.

## Children stay in the tree

A later message to a quiescent child runs it again. A send from above opens new work with a new job, and its owner hears back once the child's work ends.

A child never leaves the tree. A quiescent child may unload its history, and the next input loads it again from its journal, so whether it is loaded never changes what it does. On resume, `restoreChildren` adds every saved child back to the tree without its history.

## Background jobs

`tools/job.zig` keeps one Jobs table per core. `jig.limits.jobs` caps the running jobs (default 64). Each agent keeps at most 16 ended jobs. When it passes that, the oldest job whose result was read goes first, and an unread job only after every read one. Ended jobs need no close.

Each tool declares `Tool.background`: always, allowed (the default) or never. An allowed tool gets a `background` boolean in its schema, and the registry strips it before the call. A tool that handles the background itself, such as bash, gets `ctx.background`. Any other tool runs as a generic job on a copy of its call context. `cd`, `edit`, `write`, the job tools and the agent tools never run in the background. Lua tools set `background` in `jig.tool`.

When a job ends, the core posts an event for the agent that started it: a header line and up to 2048 bytes of the result or of the kept output. `job/output` reads the rest.

UIs see jobs as `job_start`, `job_end` and `job_remove` messages. A background job's output streams as `tool_output` of its call. Job ids are strings, `<session id>/<n>`. A UI stops a job with `stop_job`.

**Why it is this way**

- An agent has three states: running, idle with jobs, and quiescent. The wire carries only running and idle, and UIs say "idle with jobs running" or "idle".
- The user and agents use the same operations, and the user is the parent of every root.
- Spawn, send, wait, interrupt and stop are the primitives. An ended agent is a quiescent one.
- The sender owns the work it sends to a descendant, as one job per recipient. Waking an agent makes no ancestor own it.
- The model gets `agent/spawn`, `agent/message` and `agent/interrupt`, and no stop tool. `job/stop` covers work an agent owns.
- The job tool is split into the `job/*` tools, and ended jobs need no close.
- Prompts carry their sender.
- A background job streams through `tool_output`, with no `job_output` message.
- `jig.limits.agents` and `jig.limits.jobs` default to 64, and nil means unlimited.
- Every job end carries a short capped result, and the job tools give the rest.
