# 2. One turn, end to end

This section traces a single prompt from the UI to the model and back. Later sections describe each stage in detail.

1. The user submits a prompt. The UI sends `submit` with the target agent id, prompt text, and any images.
2. The request enters the Loop inbox. [`Doorbell.select`](core/core.zig:Doorbell.select) reads the inbox before the event queue.
3. An unknown agent id returns `unknown_agent`. If the target is a quiescent child whose history was unloaded, the Loop reloads its history from its journal first (section 5).
4. The Loop queues the prompt on that agent and sends `queued_prompt` to its subscribers. It then advances the agent state machine with `prompted`.
5. The `Agent` state machine returns `run_hooks`. A worker executes the `run_start` hooks. When they finish, the worker posts `.started`. The machine returns `take_input`, moving waiting events and queued prompts into the conversation history. The `Run` starts and subscribers receive `run_start`.
6. `Run` validates the selected model. It triggers compaction when the context approaches the window limit. It then builds the provider request and streams the response. Text and reasoning chunks arrive as `text_delta` and `thinking_delta` messages.
7. When the reply includes tool calls, `Run` executes them in batches. Each batch proceeds through checking, running, and changing. Tool results are sent as `tool_result` messages and appended to the journal.
8. `Run` sends another request with the tool results. This loop repeats until a reply contains no tool calls. Then `turn_end` hooks run, the turn finishes, and subscribers receive `turn_end`.
9. If more prompts or events are waiting, the agent starts a new turn within the same run. Otherwise `before_run_end` hooks run. A hook may return a prompt to continue the run, up to 8 times consecutively. Finally, `run_end` hooks run, subscribers receive `run_end`, and the agent becomes idle. With no running jobs, the agent also becomes quiescent.

A UI observes the turn as a stream of messages. The agent's subscribers receive `queued_prompt`, `prompt_start`, `reply_start`, `text_delta`, `tool_call`, `tool_start`, `tool_output`, and `tool_result`. Every connection receives `running` when the run starts, `activity` updates while it runs, and `idle` when it ends. Section 8 lists every protocol message.
