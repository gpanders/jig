# 4. Core, sessions, and places

`Core` (`core/core.zig`) holds the shared state for one session. The Loop task owns it. Its main fields:

- `root`: the root `Session`. `sessions` lists every live `Session`.
- `id`: the session id, which also serves as the root agent's canonical id and journal name.
- `session_dir`: directory for child agent journals (null under `--no-session`).
- `jobs`: the background jobs table.
- `enterable`: directories the user approved for `cd` during this session.

Child agent ids use the form `<session id>/<n>`. The root's canonical id is the bare `<session id>`, with `<session id>/0` accepted as an alias. Agent numbers and job numbers use separate sequences. On resume, [`Journal.maxAgentNumber`](session/Journal.zig:maxAgentNumber) advances the agent counter past existing saved agents.

## Place

A `Place` holds the shared state for one working directory: the system prompt source, agent definitions, problems found while loading them, and tool sandbox limits. `Core.placeFor(cwd)` locates or creates a place and increments its reference count. `enter` increments the count and `leave` decrements it. The last `leave` frees the place. `Core.places_lock` guards the place list and reference counts.

Each agent tracks its own model and thinking level. A child inherits its agent definition's selection, or falls back to its parent's selection.

## Session

A `Session` represents one agent's conversation. [`Session.create`](core/Session.zig:create) allocates it on the heap and `destroy` frees it. Its main fields:

- `history`: messages in the active conversation branch.
- `journal`: the agent's journal (`unrecorded` is set if a write fails).
- `selection`: the current model and thinking level.
- `abort`: the agent's abort latch.
- `id` and `number`: the protocol id and the integer agent number shown to the model (`0` for the root).
- `used` and `last`: the agent's token usage per model and its last request usage (guarded by `Core.usage_lock`).
- `caller`, `call_id`, `depth`: the spawning agent, spawning tool call id, and tree depth for a child agent.
- `place` and `left`: the active place and previous places left by `cd`. A session retains previous places until exit because background commands may still reference their sandbox limits.
- `out`: the outbound message sink (section 3).

## Working directories and cd

Each agent maintains its own working directory. A child agent starts in its caller's place. The `cd` tool changes the calling agent's directory starting from the next tool call. It resolves the real path before running the sandbox check. [`Session.moveTo`](core/Session.zig:moveTo) switches to the new place and writes a `cwd` journal record. [`Session.mayEnter`](core/Session.zig:mayEnter) permits the change without prompting if the target is inside the current working directory, writable under the sandbox, or already approved for the session. Otherwise, a dialog prompts the user: Yes, Yes for this session, or No.

A UI can move an idle agent with `change_dir`. The updated directory appears in `agent_update`. `change_directory` hooks run after each move. The agent's next run waits until they complete.

**Why it is this way**

- Each agent has an independent working directory inherited from its parent. Changing a parent's directory does not disrupt running children.
- `cd` updates the session's working directory directly without forking a new session on workspace switches.
- The core contains no jj or git logic. Extensions resolve directories to project roots.
- Project configuration loads only at core startup or restart. `cd` never loads another project's configuration.
