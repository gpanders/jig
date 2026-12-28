---
name: jig-driver
description: Run a jig core on the fake model and check a change in it. Use after a change to the core, the protocol or an agent tool, to show the change works in a running core and not only in unit tests.
---

# jig driver

The driver starts a jig core on the fake model in a directory of its own.
The core gets its own home, temporary and working directories, so it does
not read your config or sessions.

```sh
zig build driver -- /tmp/check start
zig build driver -- /tmp/check send '{"method":"prompt_send","params":{"agent":"SESSION","text":"ping"}}'
zig build driver -- /tmp/check settle
zig build driver -- /tmp/check state
zig build driver -- /tmp/check screen 100x30
zig build driver -- /tmp/check stop
rm -rf /tmp/check
```

- `start` prints the session id. The root agent's id is the session id.
- `send` takes one protocol request without an `id`. See the `Method`
  union in `src/protocol/protocol.zig` for the requests.
- `settle` fails with `Timeout` when an agent is still running after the
  deadline, for example when a dialog waits for an answer.
- `state` prints `{"agents":[{"agent":...,"state":...,"messages":[...]}]}`. Each
  message is a protocol message from a replay of that agent.
- `screen [COLSxROWS [TEXT]]` attaches the TUI to the core in a
  pseudo-terminal, waits until the screen stops changing, and prints it
  as text. With TEXT, it also waits until the screen shows TEXT. The
  default size is 80x24.
- `trace JSON` sends one request like `send`, records the core with
  Instruments until the agents settle, and prints the count and duration
  of each span. It needs macOS, a core started with `-Dtrace`
  (`zig build driver -Dtrace -- /tmp/check start`), and a driver built
  with `-Dtrace`:
  `zig build driver -Dtrace -- /tmp/check trace JSON`. The recording is
  in `DIR/trace.trace`. Use `scripts/profile.py` on it for samples and
  callers.
- `record SCRIPT` sends the requests in the file SCRIPT on one new
  connection and prints every line of that connection, in order, as
  `{"from":"ui"|"core","line":LINE}`. Each script line is a request
  without an `id`, `{"until":"METHOD"}`, which waits for a message with
  that method, or `{"idle":"AGENT"}`, which waits until a turn of the agent
  AGENT ends. `SESSION` in the script stands for the session id.
  The script attaches itself when it needs to:
  `{"method":"attach","params":{"version":1,"name":"recorder"}}`.
- Always run `stop`, also after a failure.

The fake model answers the last paragraph of the last user message:

| Prompt | Reply |
| --- | --- |
| `ping` | `pong` |
| `$ COMMAND` | runs COMMAND with the bash tool |
| `tools` | calls write twice and bash twice in `cwd` |
| `agent` | starts a child agent that runs `slow` |
| `agents N PROMPT` | starts N child agents that each run PROMPT |
| `stream N` | streams N text deltas at once |
| `slow` | prints a dot each second for 60 seconds, unless it is interrupted |
| `sleep` | runs `sleep 60` with the bash tool |
| `image` | writes `fake.png` and reads it with the read tool |
| `message IDS TEXT` | sends TEXT to the agents in IDS |
| `wait JOB` | waits for the job JOB |
| anything else | the prompt itself |

In your report, include the commands you ran and the `state` or `screen`
output, or the part of it that shows the change.
