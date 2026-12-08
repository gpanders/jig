# 2. One turn, end to end

Follow one prompt from the UI to the model and back. The next sections explain each part that it passes through.

1. The user submits a prompt. The UI sends `submit` with the id of the agent it shows, the text and any images.
2. The request reaches the Loop's inbox. [`Doorbell.select`](core/core.zig:Doorbell.select) reads the inbox before the event queue.
3. An unknown agent id fails with `unknown_agent`. A quiescent child whose history was unloaded loads it again from its journal first (section 5).
4. The Loop queues the prompt on that agent and sends `queued_prompt` to its subscribers. Then it advances the agent's machine with `prompted`.
5. The Agent machine answers with `run_hooks`. The `run_start` hooks run on a worker. When they end, the worker posts `.started`, and the machine answers with `take_input`: the waiting events, then the prompts, go into the history. Then the Run begins, and the agent's subscribers get `run_start`.
6. Run checks the model. It compacts when the context is nearly full. Then it builds the request and streams the reply. Deltas go out as `text_delta` and `thinking_delta` messages.
7. When the reply holds tool calls, Run runs them in batches. Each batch goes through the steps checking, running and changing. Results go out as `tool_result` messages and into the journal.
8. Run streams again with the results. This repeats until a reply holds no calls. Then the `turn_end` hooks run, the turn ends and subscribers get `turn_end`.
9. If prompts or events wait, the agent takes them in a new turn of the same run. With none, the `before_run_end` hooks run. A hook can return a prompt that continues the run, up to 8 times in a row. Then the `run_end` hooks run, subscribers get `run_end` and the agent goes idle. With no running jobs it is also quiescent.

A UI receives the same turn as a stream of messages to the agent's subscribers: `queued_prompt`, `run_start`, `prompt_start`, `reply_start`, `text_delta`, `tool_call`, `tool_start`, `tool_output`, `tool_result`, `turn_end`, `run_end`, and `status` changes around them. Section 8 lists them all.
