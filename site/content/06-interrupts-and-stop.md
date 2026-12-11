# 6. Interrupts and stop

- `interrupt` targets one agent and ends its current run. Its jobs and descendant agents keep running. Its queued prompts return to the UI. Interrupting an idle agent succeeds as a no-op.
- `send_prompt` with `interrupt` set (send now) steers the agent by ending the current turn without a notice and injecting the prompt into the same run.
- Stopping an agent uses the `"stop"` action (`actions.stop`) sent via `run_action`. It ends the agent's run, stops its jobs, and recursively stops any descendant work it owns.
- The `stop` request shuts down the entire session. It drops all queued prompts, cancels open dialogs, triggers every abort latch, and interrupts every run. The Loop stays alive until all workers exit so they can safely complete their hand-offs.
- `tool_call` and `tool_result` hooks stop when the calling agent's abort latch is triggered.
- HTTP requests also honor the abort latch, including during DNS resolution and model catalog downloads.
