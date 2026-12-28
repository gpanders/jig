/** Plain descriptions of the agent states, keyed by the names that `node` returns. */
export const states: Record<string, string> = {
  idle: "The agent has nothing to do. It waits for a prompt from the user or an event.",
  starting: "A turn is about to start. The turn_start hooks run first: extension code that runs before every turn.",
  "running.waiting_model": "Every step starts here. The turn looks up the selected model to learn its context size.",
  "running.compacting.auto":
    "The conversation is close to the model's context limit. The model summarizes it before the next request.",
  "running.compacting.overflow":
    "The provider refused the last request as too long. The model summarizes the conversation, then the turn tries again.",
  "running.waiting_tools":
    "Tool servers (MCP) are still connecting. The request waits until they list their tools or the wait times out.",
  "running.preparing": "The step_start hooks run. They can change the request before it is sent.",
  "running.streaming": "The request is sent to the model, and the reply streams back.",
  "running.retrying": "The request failed with a temporary error. The turn waits, then sends the request again.",
  "running.calling.checking":
    "The reply asked for tool calls. The tool_call hooks check each call first and can block it.",
  "running.calling.running": "The calls that the hooks allow run: for example a shell command or a file edit.",
  "running.calling.changing":
    "The tool_result hooks run on the results. Then the results go into the conversation for the next step.",
  "running.ending_step.next_step":
    "The step_end hooks run. Then a new step starts, so the model can read the tool results or new events.",
  "running.ending_step.finish":
    "The step_end hooks run. The model replied without tool calls, so the turn ends after this step.",
  "running.ending_step.stop":
    "The step_end hooks run after an interrupt. Then the turn ends, or after a steer, a new step starts with the new prompt.",
  "running.ending_step.compact_overflow":
    "The step_end hooks run. Then the conversation is summarized, because the last request was too long.",
  before_end:
    "The turn is done. The before_turn_end hooks can return prompts that continue the turn, at most 8 times in a row.",
  ending: "The turn_end hooks run. Then the agent is idle, or it starts the next turn when prompts wait.",
};

/** Plain descriptions of the event groups, keyed by `group`. */
export const events: Record<string, string> = {
  prompted: "The user sent this many prompts. During a turn they wait in a queue.",
  event_added:
    "Something other than the user has news for the agent, such as a finished background job or a message from another agent.",
  "hooks_ran.start": "The turn_start hooks finished.",
  "hooks_ran.before_end": "The before_turn_end hooks finished and returned this many prompts. Any prompt continues the turn.",
  "hooks_ran.end": "The turn_end hooks finished.",
  "turn.model.ready": "The model is known. over_limit is true when the conversation is too large for it.",
  "turn.model.pending": "The model list is still loading, so the turn continues to wait.",
  "turn.model.unavailable": "The selected model does not exist. The turn ends with a notice.",
  "turn.compacted": "The summary finished (ok) or failed.",
  "turn.tools_ready": "The tool servers are ready, or the wait timed out.",
  "turn.prepared": "The step_start hooks finished.",
  "turn.streamed.failed":
    "The request failed. overflow means that the provider found it too long. retryable means that the error is temporary.",
  "turn.streamed.out_of_memory": "jig ran out of memory while the reply streamed.",
  "turn.streamed.finished":
    "The reply is complete. reason is why the model stopped, calls is the number of tool calls in the reply, and events_pending is true when events arrived during the request.",
  "turn.retried": "The wait before a retry ended.",
  "turn.checked": "The tool_call hooks finished.",
  "turn.ran": "The allowed tool calls finished.",
  "turn.called": "This many calls are finished, including their tool_result hooks.",
  "turn.step_ended": "The step_end hooks finished.",
  "turn.pause_at_step_end": "A restart is pending. The turn stops at the end of this step and resumes after the restart.",
  "turn.interrupt": "The interrupt as it reaches the turn. stop ends the turn. steer continues it with a new prompt.",
  "turn.out_of_memory": "A command of the turn failed for lack of memory. The turn ends.",
  interrupt: "The user interrupted the agent. stop ends the turn. steer redirects it to a prompt that the user just sent.",
  stop_requested: "jig stops the agent. Its queued prompts are dropped, and no new turn starts. A turn ends at the next interrupt with stop.",
  jobs_running: "Whether background jobs that the agent started still run. An agent with running jobs is not quiescent.",
  hold: "Whether input waits without starting a turn.",
  unqueued: "jig removed this many queued prompts.",
  input_dropped: "jig dropped the agent's queued prompts and events.",
  compaction_started: "A compaction outside a turn started.",
  compaction_ended: "The compaction outside a turn ended.",
  restored: "The agent was restored at startup and may resume its last turn.",
  unpause: "The restart was cancelled. A turn that paused for it can resume.",
  pause_for_restart: "A restart of jig is pending. The current turn pauses at the next step boundary.",
  resume_turn: "Start a turn on the existing conversation without a new prompt, for example after a restart.",
  out_of_memory: "Moving the waiting input into the conversation failed for lack of memory.",
  turn_ended_out_of_memory: "A command after the turn ended failed for lack of memory. The agent waits for the user.",
};

/** Plain descriptions of the command groups, keyed by `group`. */
export const commands: Record<string, string> = {
  take_input: "Move the waiting events and prompts into the conversation.",
  run_hooks: "Run the named hooks: extension code at fixed points of a turn.",
  return_prompts: "Send the queued prompts back to the user after an interrupt, so that they are not lost.",
  notice: "Show the user a notice about the agent.",
  stop_jobs: "Stop the background jobs that the agent started. A stopping agent becomes quiescent when they end.",
  quiesced: "The agent has no turn and no background jobs. Work that waits for the agent can continue.",
  "turn.reset_abort": "Clear the abort flag before a steered step.",
  "turn.add_events": "Add the waiting events to the conversation.",
  "turn.check_model": "Look up the selected model in the model catalog.",
  "turn.record_selection": "Write the model selection to the session journal when it changed.",
  "turn.compact": "Ask the model to summarize the conversation.",
  "turn.record_summary": "Record the summary and the tokens that it used.",
  "turn.wait_tools": "Wait for the tool servers to list their tools.",
  "turn.add_prompts": "Add the steered prompts to the conversation.",
  "turn.prepare": "Run the step_start hooks.",
  "turn.stream": "Send the request to the model and stream the reply.",
  "turn.record_usage": "Record the tokens that the request used.",
  "turn.drop_shown": "Mark the calls that the stream showed as not run.",
  "turn.discard_stream": "Discard the partial reply.",
  "turn.wait_retry": "Wait before this retry attempt.",
  "turn.keep_reply": "Add the reply to the conversation and the journal.",
  "turn.keep_text": "Add only the reply's text to the conversation, without its thinking and tool calls.",
  "turn.answer_calls": "Answer the reply's calls as not run, because the reply ended early or reached the token limit.",
  "turn.check": "Run the tool_call hooks, starting at the call with this index.",
  "turn.call": "Run the calls that the hooks allow.",
  "turn.change": "Run the tool_result hooks and add the results to the conversation.",
  "turn.skip_calls": "Answer the calls from this index on as not run.",
  "turn.end_step": "Run the step_end hooks.",
  "turn.record_interrupted": "Record in the conversation that the turn was interrupted.",
  "turn.notice": "Show the user a notice about the turn.",
  "turn.end": "The turn ended with this outcome.",
};

/** Plain names of the events that a fault or a user causes, keyed by event label. */
export const faults: Record<string, string> = {
  "turn.streamed.failed {overflow: false, retryable: true}": "The provider returns a temporary error",
  "turn.streamed.failed {overflow: false, retryable: false}": "The provider rejects the request",
  "turn.streamed.failed {overflow: true, retryable: false}": "The request is too long for the model",
  "turn.streamed.out_of_memory": "Memory runs out while the reply streams",
  "turn.out_of_memory": "Memory runs out in a command of the turn",
  "out_of_memory": "Memory runs out while the input is taken",
  "turn.model.unavailable": "The selected model does not exist",
  "turn.compacted failed": "The summary fails",
  "interrupt stop": "The user interrupts",
  stop_requested: "jig stops the agent",
};
