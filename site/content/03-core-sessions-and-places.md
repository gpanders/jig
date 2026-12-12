# 3. Core, sessions, and places

The Loop owns the state of a session. This section explains how that state is divided: what belongs to the whole session, what belongs to one agent, and what belongs to one working directory.

## Three levels of state

| Type | One for each | Holds |
| --- | --- | --- |
| `Core` | Session | The agent tree, the background jobs, the clients, and the directories that the user approved for this session. |
| `Session` | Agent | The agent's conversation, journal, model, usage, and working directory. |
| `Place` | Working directory | The system prompt, the agent definitions, and the sandbox limits that apply in that directory. |

A `Session` holds one agent's conversation, not the whole session. The whole session is the `Core` and every `Session` in its tree.

## Each agent has its own directory

Every agent has its own working directory. A child starts in its parent's directory and can move with the `cd` tool. Two children can therefore work in two checkouts of the same repository at the same time, each with its own system prompt and sandbox limits.

The prompt, the agent definitions, and the sandbox limits depend only on the directory. Agents in the same directory share one `Place` and count their references to it. The core reads a directory's configuration once, however many agents work there. When the last reference to a place is released, the place is freed.

When the sandbox is enabled, an agent can move without a question into its own directory's subdirectories, into a directory where the sandbox lets it write, or into a directory that the user already approved. Any other move opens a dialog. A move changes which files an agent can read and which limits apply to it, so the user decides on moves outside the agent's area.

A move does not change the limits of work that has already started. A background command keeps the sandbox limits of the place where it started. The agent keeps a reference to each place it left until the session ends, so those limits stay valid.

## Ids that never change

The session id names the session, its journal, and its runtime directory. The root agent's id is the session id. A child's id adds its number: `<session id>/<n>`. The core numbers agents in the order they start, and a resumed session continues after the highest number in its journal. A client or an extension can store any of these ids and use it later, also after a restart.

The types are in [core.zig](core/core.zig), [Session.zig](core/Session.zig), and [Place.zig](core/Place.zig). [`Session.moveTo`](core/Session.zig:moveTo) moves an agent to a new directory.
