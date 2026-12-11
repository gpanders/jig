# 3. The Loop and the agent state machine

Three state machines are nested inside each other. The Loop owns every agent. Each agent keeps an `Agent` state machine for its lifetime in the Loop's `Tree`. Each run of that agent creates a `Run` state machine. `Agent` and `Run` make pure state transitions without I/O. The Loop and its workers carry out their commands.

## Loop

`core/Loop.zig` runs as a single task and manages:

- Clients: open connections, attached UIs, pending attaches, and per-agent subscriptions.
- Agents: the `Tree` in `core/Tree.zig`. It holds each agent's number, parent, `Agent` state machine, and `Loop.Node`, and it finds an agent by its number. The root is agent 0, and the user is above the root. The tree computes an agent's depth from its parents and refuses a spawn past `jig.limits.depth` or `jig.limits.agents`. It decides which messages an agent may send, and a stop reaches the agent and every busy agent below it. The Loop then interrupts each stopped agent, at once or when a worker returns its session. Each `Loop.Node` holds the agent's `Session` (null while handed off to a worker), waiting events, queued prompts, title, activity, failure state, and abort latch.
- Workers: tasks running blocking operations for one agent.
- Dialogs: pending user prompts, such as sandbox and directory-change approvals.
- Calls: active tool calls.

The Loop sleeps on a `Doorbell`. [`Doorbell.select`](core/core.zig:Doorbell.select) checks the request inbox before the event queue so UI interrupts never wait behind background work. Workers and other tasks post `Core.Event` values to the event queue.

`busy()` is true while any agent is running, the root has queued prompts, any background job is running, or any child agent is not quiescent. `restart` checks `atSafePoint()`, which allows queued root prompts and flushes them to the journal before exec. When active work blocks a safe point, `restart` returns `pending = true` and waits for the next safe point.

## Agent

`core/Agent.zig` manages one agent across runs. It starts a run when input arrives, coordinates run hooks around it, and signals when the agent becomes quiescent. Like `Run`, it performs no I/O. The Loop's `Tree` holds one `Agent` for each agent. The Loop drives every lifecycle transition through `advanceAgent`.

| State | Meaning |
| --- | --- |
| `idle` | No active run. Background jobs may still be running. |
| `starting` | Waiting for `run_start` hooks to complete. |
| `running` | Actively driving a `Run`. |
| `before_end` | Waiting for `before_run_end` hooks, which can continue the run up to 8 consecutive times. |
| `ending` | Waiting for `run_end` hooks to complete. |

Its events report:

- input: `prompted`, `event_added`, `unqueued`, and `input_dropped`
- hooks and the nested `Run`: `hooks_ran` and `run`
- interrupts and stops: `interrupt` and `stop_requested`
- restarts: `pause_for_restart`, `unpause`, `restored`, and `resume_run`
- conditions that the Loop observes: `jobs_running`, `hold`, `compaction_started`, `compaction_ended`, `out_of_memory`, and `run_ended_out_of_memory`

Its commands are `run_hooks`, `take_input`, `run` (delegated to `Run`), `return_prompts`, `show_prompts`, `notice`, `stop_jobs`, and `quiesced`. The machine counts the waiting input (queued prompts and events) and records running jobs and holds. The Loop stores the input payloads.

The [state machine page](machine) runs `Agent.handle` compiled to WebAssembly. It charts the states reached from a new agent and the transitions between them. Each event that the agent accepts in its current state steps it, and the page shows the commands that the event returns.

The figure below runs the same module through one normal run. The Loop sends each event to `Agent.handle`. The agent changes state and returns commands, and the Loop carries them out. The run makes one tool call, then replies without calls.

<!-- figure turn -->

On the wire, `agent_update` carries an agent's run state: when its current run started, or how its last run ended. Internally, `Agent` also defines quiescence: no active run or compaction, no running jobs, no pending input that would start a run, and no hold for a restart or a resume. When an agent becomes quiescent, `Agent` emits `quiesced`. The Loop then resolves the agent's reply for its trackers and waiters (section 5) and may unload a child's history to save memory. After a user interrupts a run, `waiting_for_user` is set so incoming events wait for the next user prompt instead of restarting the agent automatically.

Events follow the same path for every agent. `deliverWake` marks completed jobs notified and forwards to `deliverEvent`, which publishes visible events to subscribers and appends them to the agent's queue. For waking events, `advanceAgent` reloads the agent's history if needed, syncs `Agent`'s `hold` flag, and dispatches `event_added`. `Agent` holds input while `hold` is set (during a pending restart, a directory move, or while no model is selected) or while `compacting` is true. `wakeHeld` clears `hold` once those conditions clear, and `compaction_ended` releases input held during manual compaction.

## Run

`core/Run.zig` is a pure state machine with no I/O. Each event produces at most 8 commands.

| State | Meaning |
| --- | --- |
| `waiting_model` | Waiting for the selected model's catalog entry. |
| `compacting` | Waiting for a compaction summary, triggered automatically or after a context overflow. |
| `waiting_tools` | Waiting for MCP servers to connect and advertise their tools. |
| `preparing` | Waiting for `turn_start` hooks before building the provider request. |
| `streaming` | Streaming a reply from the provider. |
| `retrying` | Waiting before retrying a transient provider error. |
| `calling` | Executing the reply's tool calls in three phases: checking (`tool_call` hooks), running allowed calls, and changing (`tool_result` hooks). |
| `ending_turn` | Waiting for `turn_end` hooks to complete. |
| `done` | Finished. |

Commands grouped by role:

- Conversation: `add_events`, `add_prompts`, `keep_reply`, `keep_text`, `answer_calls`, `skip_calls`, `record_interrupted`.
- Model: `check_model`, `record_selection`, `record_usage`.
- Compaction: `compact`, `record_summary`.
- Request and stream: `wait_tools`, `prepare`, `stream`, `drop_shown`, `discard_stream`, `wait_retry`.
- Calls: `check`, `call`, `change`.
- Turn and end: `reset_abort` (before a steered turn), `end_turn`, `notice`, `end`.

[`Run.interrupt`](core/Run.zig:interrupt) ends the run immediately only in `waiting_model`. In every other state, the run waits for its active worker to finish. The worker checks the agent's abort latch and exits early. An interrupt during checking skips straight to changing. After changing, any unstarted calls are skipped. `record_interrupted` records the interruption in history and the journal.

## Workers and hand-off

Blocking operations execute on workers. The Loop transfers a `Session` to a worker with `handOff` and reclaims it with `restore`. While a worker owns the `Session`, it points `session.out` to a worker sink that posts agent-tagged messages back to the Loop. While the Loop owns the `Session`, `session.out` writes through the Loop directly with the same agent tag. Because [`Session.send`](core/Session.zig:send) requires `session.out`, every live `Session` always holds one of these two sinks.
