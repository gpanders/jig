# 6. Interrupts and stop

- `interrupt` targets one agent and ends its current run. Its jobs and descendant agents keep running. Its queued prompts return to the UI. Interrupting an idle agent succeeds as a no-op.
- `send_prompt` with `interrupt` set (send now) steers the agent by ending the current turn without a notice and injecting the prompt into the same run.
- Stopping an agent uses the `"stop"` action (`actions.stop`) sent via `run_action`. It ends the agent's run, stops its jobs, and recursively stops any descendant work it owns.
- The `stop` request shuts down the entire session. It drops all queued prompts, cancels open dialogs, triggers every abort latch, and interrupts every run. The Loop stays alive until all workers exit so they can safely complete their hand-offs.
- `tool_call` and `tool_result` hooks stop when the calling agent's abort latch is triggered.
- HTTP requests also honor the abort latch, including during DNS resolution and model catalog downloads.

**Why it is this way**

- Per-agent abort latches let background children continue running when their parent is interrupted.
- Interrupt maps to Esc and stops one run. Stop enforces quiescence recursively.
- Interrupt is idempotent everywhere.
- UIs stop an agent through the `"stop"` action (`actions.stop`) rather than a dedicated request type.
- Interrupt always targets a specific agent id, matching the agent displayed in the active UI pane.
