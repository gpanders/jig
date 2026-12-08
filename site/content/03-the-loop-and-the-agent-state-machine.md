# 3. The Loop and the agent state machine

Three state machines sit inside each other. The Loop owns every agent. Each agent has an `Agent` machine for its whole life. Each run of that agent has a `Run` machine. `Agent` and `Run` only decide. The Loop and its workers carry out their commands.

## Loop

`core/Loop.zig` runs as one task. Its parts:

- Clients: the connections, the attached UIs, the attaches in progress, and each agent's subscribers.
- Agents: every agent of the tree, the root first. A `Loop.Node` holds the agent's `Session` (null while a worker holds it), its `Agent` machine, its parent, its waiting events, its queued prompts, its title, activity and failure, and its abort latch.
- Workers: tasks that do blocking work for one agent.
- Dialogs: open questions to the user, such as sandbox and cd prompts.
- Calls: the tool calls that run now.

The Loop waits on a `Doorbell`. [`Doorbell.select`](core/core.zig:Doorbell.select) reads the request inbox before the event queue, so a UI's interrupt never waits behind work. Workers and other tasks post `Core.Event` values to the queue.

`busy()` is true while any agent runs, while the root has queued prompts, while any background job runs, or while any child agent is not quiescent. `restart` checks `atSafePoint()` (which allows queued root prompts and flushes them to the journal before exec) and answers pending when work is still active.

## Agent

`core/Agent.zig` is a state machine for one agent across its runs: it starts a run for waiting input, with the run hooks around it, and reports when the agent turns quiescent. Like Run, it only decides. Each `Loop.Node` holds one, and the Loop drives every agent's lifecycle through it (`advanceAgent`).

| State | The agent |
| --- | --- |
| `idle` | Has no run. Its background jobs may still run. |
| `starting` | Waits for the `run_start` hooks. |
| `running` | Has a Run. |
| `before_end` | Waits for the `before_run_end` hooks, which may continue the run up to 8 times in a row. |
| `ending` | Waits for the `run_end` hooks. |

Its events are `prompted`, `event_added`, `hooks_ran`, `run` (for the nested Run), `interrupt`, `stop`, `pause_for_restart`, `resume_run` and `out_of_memory`. Its commands are `run_hooks`, `take_input`, `run` (a command for the Run), `return_prompts`, `show_prompts`, `notice` and `quiesced`. The machine counts the input that waits (queued prompts and events) and whether it `has_jobs`. The Loop holds the input itself.

The protocol shows two states: `running` while the agent runs or runs hooks, and `idle` otherwise. The Loop also tracks quiescence: no run, no running jobs and no input that could wake it. When an agent turns quiescent, the Loop completes the work that tracks it (section 5) and may unload a child's history to save memory. After the user interrupts a run, `waiting_for_user` is set. The agent's events then wait for the user's next prompt, so an interrupted agent does not start again on its own.

Events reach every agent the same way. `wakeAgent` shows the event to the agent's subscribers and queues it. It holds the event while that agent compacts by hand, while a restart is latched and while the agent has no model. `wakeHeld` starts the held events later. Otherwise `advanceAgent` loads the agent's history if needed and passes `event_added`.

## Run

`core/Run.zig` is a state machine with no I/O. Each event yields at most 8 commands.

| State | The run |
| --- | --- |
| `waiting_model` | Waits for the selected model's catalog. |
| `compacting` | Waits for a summary. Compaction starts automatically or after a context overflow. |
| `waiting_tools` | Waits while MCP servers connect and list their tools. |
| `preparing` | Waits for the `turn_start` hooks, then builds the request. |
| `streaming` | Streams a reply from the provider. |
| `retrying` | Waits before it retries a transient failure. |
| `calling` | Runs the reply's calls in order, in three steps: checking (the `tool_call` hooks), running (the calls the hooks allow) and changing (the `tool_result` hooks). |
| `ending_turn` | Waits for the `turn_end` hooks. |
| `done` | Has ended. |

The commands, by purpose:

- Conversation: `add_events`, `add_prompts`, `keep_reply`, `keep_text`, `answer_calls`, `skip_calls`, `record_interrupted`.
- Model: `check_model`, `record_selection`, `record_usage`.
- Compaction: `compact`, `record_summary`.
- Request and stream: `wait_tools`, `prepare`, `stream`, `drop_shown`, `discard_stream`, `wait_retry`.
- Calls: `check`, `call`, `change`.
- Turn and end: `reset_abort` (before a steered turn), `end_turn`, `notice`, `end`.

[`Run.interrupt`](core/Run.zig:interrupt) ends the run at once only in `waiting_model`. In any other state the run waits for its worker to return. The worker reads the agent's latch and stops early. An interrupt during checking skips to changing. After changing, the calls not yet started are skipped. `record_interrupted` writes the stop to the history and the journal.

## Workers and hand-off

Blocking work runs on a worker. The Loop moves the Session to the worker with `handOff` and takes it back with `restore`. While a worker holds the Session, the worker sets `session.out` to its own sink. That sink posts each message to the Loop, tagged with the agent. While the Loop holds the Session, `session.out` sends through the Loop directly, also tagged with the agent. [`Session.send`](core/Session.zig:send) needs `session.out`, so a Session in the tree always has one of the two sinks.

**Why it is this way**

- The turn is a state machine on the Loop, and its states line up with the hooks of the extension API.
- `Agent` and `Run` stay separate machines. `Agent` nests `Run`, and the Loop stays the one owner. `Run` imports no I/O, so the import graph enforces the layers.
- The Loop waits on its inputs like a select, one queue per source and one doorbell. It never polls while idle.
- A run lasts until the agent has nothing left to do. A queued prompt or a waiting event continues it.
