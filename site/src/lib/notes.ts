/** Plain descriptions of the agent states, keyed by the names that `node` returns. */
export const states: Record<string, string> = {
  idle: "The agent has nothing to do. It waits for a prompt from the user or an event.",
  starting: "A run is about to start. The run_start hooks run first: extension code that runs before every run.",
  "running.waiting_model": "Every turn starts here. The run looks up the selected model to learn its context size.",
  "running.compacting.auto":
    "The conversation is close to the model's context limit. The model summarizes it before the next request.",
  "running.compacting.overflow":
    "The provider refused the last request as too long. The model summarizes the conversation, then the run tries again.",
  "running.waiting_tools":
    "Tool servers (MCP) are still connecting. The request waits until they list their tools or the wait times out.",
  "running.preparing": "The turn_start hooks run. They can change the request before it is sent.",
  "running.streaming": "The request is sent to the model, and the reply streams back.",
  "running.retrying": "The request failed with a temporary error. The run waits, then sends the request again.",
  "running.calling.checking":
    "The reply asked for tool calls. The tool_call hooks check each call first and can block it.",
  "running.calling.running": "The calls that the hooks allow run: for example a shell command or a file edit.",
  "running.calling.changing":
    "The tool_result hooks run on the results. Then the results go into the conversation for the next turn.",
  "running.ending_turn.next_turn":
    "The turn_end hooks run. Then a new turn starts, so the model can read the tool results or new events.",
  "running.ending_turn.finish":
    "The turn_end hooks run. The model replied without tool calls, so the run ends after this turn.",
  "running.ending_turn.stop":
    "The turn_end hooks run after an interrupt. Then the run ends, or after a steer, a new turn starts with the new prompt.",
  "running.ending_turn.compact_overflow":
    "The turn_end hooks run. Then the conversation is summarized, because the last request was too long.",
  before_end:
    "The run is done. The before_run_end hooks can return prompts that continue the run, at most 8 times in a row.",
  ending: "The run_end hooks run. Then the agent is idle, or it starts the next run when prompts wait.",
};

/** Plain descriptions of the event groups, keyed by `group`. */
export const events: Record<string, string> = {
  prompted: "The user sent this many prompts. During a run they wait in a queue.",
  event_added:
    "Something other than the user has news for the agent, such as a finished background job or a message from another agent.",
  "hooks_ran.start": "The run_start hooks finished.",
  "hooks_ran.before_end": "The before_run_end hooks finished and returned this many prompts. Any prompt continues the run.",
  "hooks_ran.end": "The run_end hooks finished.",
  "run.model.ready": "The model is known. over_limit is true when the conversation is too large for it.",
  "run.model.pending": "The model list is still loading, so the run continues to wait.",
  "run.model.unavailable": "The selected model does not exist. The run ends with a notice.",
  "run.compacted": "The summary finished (ok) or failed.",
  "run.tools_ready": "The tool servers are ready, or the wait timed out.",
  "run.prepared": "The turn_start hooks finished.",
  "run.streamed.failed":
    "The request failed. overflow means that the provider found it too long. retryable means that the error is temporary.",
  "run.streamed.out_of_memory": "jig ran out of memory while the reply streamed.",
  "run.streamed.finished":
    "The reply is complete. reason is why the model stopped, calls is the number of tool calls in the reply, and events_pending is true when events arrived during the request.",
  "run.retried": "The wait before a retry ended.",
  "run.checked": "The tool_call hooks finished.",
  "run.ran": "The allowed tool calls finished.",
  "run.called": "This many calls are finished, including their tool_result hooks.",
  "run.turn_ended": "The turn_end hooks finished.",
  "run.pause_at_turn_end": "A restart is pending. The run stops at the end of this turn and resumes after the restart.",
  "run.interrupt": "The interrupt as it reaches the run. stop ends the run. steer continues it with a new prompt.",
  "run.out_of_memory": "A command of the run failed for lack of memory. The run ends.",
  interrupt: "The user interrupted the agent. stop ends the run. steer redirects it to a prompt that the user just sent.",
  stop: "jig stops the agent. Its queued prompts are dropped, and no new run starts.",
  stop_requested: "As stop, while a tool call holds the agent's session. The run ends at the next interrupt.",
  jobs_running: "Whether background jobs that the agent started still run. An agent with running jobs is not quiescent.",
  hold: "Whether input waits without starting a run.",
  unqueued: "jig removed this many queued prompts.",
  input_dropped: "jig dropped the agent's queued prompts and events.",
  compaction_started: "A compaction outside a run started.",
  compaction_ended: "The compaction outside a run ended.",
  restored: "The agent was restored at startup and may resume its last run.",
  unpause: "The restart was cancelled. A run that paused for it can resume.",
  pause_for_restart: "A restart of jig is pending. The current run pauses at the next turn boundary.",
  resume_run: "Start a run on the existing conversation without a new prompt, for example after a restart.",
  out_of_memory: "Moving the waiting input into the conversation failed for lack of memory.",
  run_ended_out_of_memory: "A command after the run ended failed for lack of memory. The agent waits for the user.",
};

/** Plain descriptions of the command groups, keyed by `group`. */
export const commands: Record<string, string> = {
  take_input: "Move the waiting events and prompts into the conversation.",
  run_hooks: "Run the named hooks: extension code at fixed points of a run.",
  return_prompts: "Send the queued prompts back to the user after an interrupt, so that they are not lost.",
  show_prompts: "Show the user the prompts that the before_run_end hooks returned.",
  notice: "Show the user a notice about the agent.",
  stop_jobs: "Stop the background jobs that the agent started. A stopping agent becomes quiescent when they end.",
  quiesced: "The agent has no run and no background jobs. Work that waits for the agent can continue.",
  "run.reset_abort": "Clear the abort flag before a steered turn.",
  "run.add_events": "Add the waiting events to the conversation.",
  "run.check_model": "Look up the selected model in the model catalog.",
  "run.record_selection": "Write the model selection to the session journal when it changed.",
  "run.compact": "Ask the model to summarize the conversation.",
  "run.record_summary": "Record the summary and the tokens that it used.",
  "run.wait_tools": "Wait for the tool servers to list their tools.",
  "run.add_prompts": "Add the steered prompts to the conversation.",
  "run.prepare": "Run the turn_start hooks.",
  "run.stream": "Send the request to the model and stream the reply.",
  "run.record_usage": "Record the tokens that the request used.",
  "run.drop_shown": "Mark the calls that the stream showed as not run.",
  "run.discard_stream": "Discard the partial reply.",
  "run.wait_retry": "Wait before this retry attempt.",
  "run.keep_reply": "Add the reply to the conversation and the journal.",
  "run.keep_text": "Add only the reply's text to the conversation, without its thinking and tool calls.",
  "run.answer_calls": "Answer the reply's calls as not run, because the reply ended early or reached the token limit.",
  "run.check": "Run the tool_call hooks, starting at the call with this index.",
  "run.call": "Run the calls that the hooks allow.",
  "run.change": "Run the tool_result hooks and add the results to the conversation.",
  "run.skip_calls": "Answer the calls from this index on as not run.",
  "run.end_turn": "Run the turn_end hooks.",
  "run.record_interrupted": "Record in the conversation that the run was interrupted.",
  "run.notice": "Show the user a notice about the run.",
  "run.end": "The run ended with this outcome.",
};

/** Plain names of the events that a fault or a user causes, keyed by event label. */
export const faults: Record<string, string> = {
  "run.streamed.failed {overflow: false, retryable: true}": "The provider returns a temporary error",
  "run.streamed.failed {overflow: false, retryable: false}": "The provider rejects the request",
  "run.streamed.failed {overflow: true, retryable: false}": "The request is too long for the model",
  "run.streamed.out_of_memory": "Memory runs out while the reply streams",
  "run.out_of_memory": "Memory runs out in a command of the run",
  "out_of_memory": "Memory runs out while the input is taken",
  "run.model.unavailable": "The selected model does not exist",
  "run.compacted failed": "The summary fails",
  "interrupt stop": "The user interrupts",
  stop: "jig stops the agent",
};
