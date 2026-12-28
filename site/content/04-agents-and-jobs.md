# 4. Agents and jobs

A jig session is a tree of agents. The user starts the root agent. Any agent can start child agents, send them messages, and stop them. This section explains the shape of the tree and how work moves through it.

## Every agent is the same

The root agent and its children run the same code. The only difference between them is their place in the tree. A UI can show, prompt, interrupt, or compact any agent in the same way as the root. Lua extensions reach every agent through the same `ctx.agent`.

The same rule applies to the callers. The model, a Lua extension, and the user all start and steer agents through five operations: spawn, send, wait, interrupt, and stop. A user prompt is a send from the user. The user is the parent of the root agent.

One code path for all agents keeps the core small. A feature built for the root works for every child agent with no extra work.

## Nothing waits

Spawning a child returns at once. The parent continues while the child runs. When the child finishes, its result arrives at the parent as a post from jig. If the parent is idle, the post starts a new turn.

Jig does this work with jobs. A job is a tool call that runs in the background, such as a long build. A call to `agent__spawn` is a job too. Its first stage starts the child in the foreground. Its next stage waits for the child in the background. An agent can check a job, read its output, wait for it, or stop it. Usually an agent does none of these. It ends its turn. The `job_end` post that reports the job's end starts its next turn. A restart does not end the wait. The new core runs the job's wait stage again (section 7).

A model that blocks on a child loses its turn and cannot react to anything else. With background jobs, one agent can run several children at the same time and still answer the user.

## Ownership flows down the tree

An agent owns every agent below it. An agent can interrupt or stop itself and any agent below it. Only a strict ancestor can wait for an agent. Any agent can send a message to any other agent. A sibling or a cousin can message an agent, but it does not own the agent. The user is above the root, so the user owns every agent.

When an agent sends a message to one of its descendants, the `agent__message` call continues as a job that waits for the recipient. When the recipient becomes quiescent, the job ends and the sender receives the recipient's last reply. Another message from the same sender to a busy recipient joins the job that already waits for it. A message to a sibling or a cousin opens no job. No agent waits for its result. A Lua extension calling `ctx.spawn` or `ctx.post` opens no job either. It waits with `ctx.wait`.

A recipient is quiescent when it is idle with no queued input and no running jobs of its own. A child waiting for its own children through a job has not finished, so results move up the tree one level at a time. A descendant started by the user or through `ctx.spawn` or `ctx.post` opens no job on its parent, so ancestors can be quiescent while it still runs. The `stop` action checks subtree quiescence and stops any busy agents below the target.

Each busy recipient has one reply. Every wait on the recipient shares the reply. When the recipient becomes quiescent, the Loop resolves the reply once.

Stopping a job that waits for a recipient stops the recipient.

## Children stay in the tree

A child agent does not end when it finishes. It becomes idle and keeps its place and its ID. A later message starts a new turn of the same conversation. A parent can send the same child more work later, such as one more test.

A quiescent child can release its conversation from memory once no history query reads it. Jig reloads it from the journal (section 7) when the next message arrives. A large tree of quiescent children uses little memory.

The core numbers agents in the order they start. An agent's ID never changes.

An extension can start an ephemeral agent for work whose conversation nobody needs later. Jig removes it from the tree when its work ends, along with the agents below it. It has no journal. The nearest agent above it that has a journal records its usage, so the session's cost stays complete. The core saves the highest number it assigned, so no later agent gets the ID of a removed one.

## Interrupt, send now, and stop

Three operations end work early. They differ in what continues afterwards.

| Operation | Ends | Continues |
| --- | --- | --- |
| Interrupt | The agent's current turn. Queued prompts return to the UI. | The agent's jobs and child agents. |
| Send now | The current step. The new message goes into the same turn. | The turn. |
| Stop | The run of the agent and of every busy agent below it, and their jobs. | Nothing below the agent. |

Interrupt is the safe default. It is what `esc` does in the TUI. Use stop when work must not continue. Stopping the session stops every agent in it.

After an interrupt or a stop, the agent is held until the user prompts it again. Messages, posts, and job results that arrive in the meantime wait for that prompt. Without the hold, a child's reply or a finished build would start the agent again a moment after the user stopped it. A message to a held agent opens no job. A run that runs out of memory or a compaction that fails also holds the agent, so a failure does not repeat in a loop.

Each turn has one abort signal. Model requests, tool calls, hooks, and network lookups in the turn all check it, so an interrupt ends all of them promptly.

The figure below runs the real tree and agent state machines, compiled to WebAssembly. It steps through spawns, a limit, a refused interrupt, an interrupt, and a stop.

<!-- figure agent-tree -->

## Limits

Jig limits the number of busy child agents, the depth of the tree, and the number of running jobs. Quiescent children do not count toward the limit on agents. The tree refuses a spawn that would pass the depth limit or the agent limit. The [configuration reference](/docs/configuration) lists the defaults.

The tree's rules are in [Tree](core/tree.zig). The [Loop](core/Loop.zig) carries them out. Replies are in [Core](core/core.zig). Jobs are in [job.zig](tools/job.zig).
