# 6. Interrupts and stop

- `interrupt` names one agent and ends its current run. Its jobs and the agents below it keep running. Its queued prompts come back to the UI. An interrupt of an agent that does not run succeeds and does nothing.
- `submit` with `interrupt` set (send now) steers the agent: it ends the current turn without a notice and sends the prompt in the same run.
- Stop is the `"stop"` action (defined as `actions.stop`), which a UI runs with `run_action`. It ends the agent's run, stops its jobs, and stops the work it owns below it.
- The `stop` request ends the session. It drops every agent's queued prompts, cancels dialogs, sets every latch and interrupts every run. The Loop runs until its workers are done, because they can still send to it.
- `tool_call` and `tool_result` hooks stop on the latch of the agent that made the call.
- HTTP requests stop on the latch too, also during a DNS lookup and while a model catalog downloads.

**Why it is this way**

- Every agent has its own latch, so background agents keep running when the parent is interrupted.
- Interrupt matches Esc and ends one run. Stop forces quiescence and is recursive.
- Interrupt is idempotent everywhere.
- UIs stop an agent through the `"stop"` action (`actions.stop`), with no separate request.
- An interrupt stops one agent, by id. A UI sends the id of the agent in its pane.
