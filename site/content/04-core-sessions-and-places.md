# 4. Core, sessions and places

Core (`core/core.zig`) holds the session's shared state. The Loop task owns it. Its main fields:

- `root`: the root `Session`. `sessions` lists every live Session.
- `id`: the session id, which is the root agent's id and the name of its journal.
- `session_dir`: where child agent journals go. Null under `--no-session`.
- `jobs`: the background jobs table.
- `enterable`: the directories that the user let agents cd to for this session.

Agent ids are `<session id>/<n>`. The root's canonical id is the bare `<session id>`, and `<session id>/0` is accepted as an alias. Agent numbers and job numbers are separate sequences. On resume, [`Journal.maxAgentNumber`](session/Journal.zig:maxAgentNumber) moves the agent numbers past the saved agents.

## Place

A Place is the state of one working directory, shared by every session in it: the system prompt source, the agent definitions, the problems found while reading them, and the sandbox limits of its tools. `Core.placeFor(cwd)` finds or builds a place and adds a user. `enter` adds a user and `leave` drops one; the last `leave` frees it. `Core.places_lock` guards the list of places and the user counts.

Each agent keeps its own model and level. A child takes its definition's selection, or its parent's.

## Session

A `Session` is one agent's conversation. [`Session.create`](core/Session.zig:create) makes one on the heap and `destroy` frees it. Its main fields:

- `history`: the messages of the active conversation.
- `journal`: the agent's journal. `unrecorded` is set after a write fails.
- `selection`: the model and the thinking level.
- `abort`: the agent's own latch.
- `id` and `number`: the protocol id, and the number shown to the model (0 for the root).
- `used` and `last`: the agent's token usage per model and its last request (guarded by `Core.usage_lock`).
- `caller`, `call_id`, `depth`: the agent and the call that started a child, and how deep it is.
- `place` and `left`: the current place, and the places that a cd left. A session keeps them until it ends, because a background command may still use their sandbox limits.
- `out`: the sink for its messages (section 3).

## Working directories and cd

Each agent has its own working directory. A child agent starts in its caller's place. The `cd` tool moves the calling agent from its next call on. It resolves the real path before the sandbox check. [`Session.moveTo`](core/Session.zig:moveTo) takes the new place and journals a `cwd` record. [`Session.mayEnter`](core/Session.zig:mayEnter) allows the move without a question when the target is inside the working directory, when the sandbox lets the agent write there, or when the user allowed that directory for the session. Otherwise a dialog asks: Yes, Yes for this session, or No.

A UI moves an agent with `change_dir` while that agent does not run. The new directory shows in the agent's `agent_update`. The `change_directory` hooks run after each move, and the agent's next run waits until they finish.

**Why it is this way**

- Each agent has its own cwd, inherited from its parent. A parent's cd leaves running children where they are.
- A real cd in the session, with no fork on a workspace switch.
- The core holds no jj or git logic. Extensions resolve a directory to its project.
- Project config loads only at core start or restart. A cd loads no other project's config.
