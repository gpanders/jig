/** Plain descriptions of the protocol's requests, keyed by method. */
export const requests: Record<string, string> = {
  attach: "Join the session as a UI. The response holds everything the UI needs to draw it: the session, agents, their run states, jobs and open dialogs.",
  detach: "Leave the session as a UI. The connection can stay open.",
  subscribe: "Start to receive the live messages of one agent: its actions and its transcript as it happens. With stream false, each reply comes whole.",
  unsubscribe: "Stop receiving the live messages of one agent.",
  replay: "Send the past transcript of one agent, framed by replay_start and replay_end.",
  send_prompt: "Send a prompt to an agent. It waits in a queue while the agent runs. With interrupt set, it redirects the current run.",
  send_event: "Send an event to one or more agents. An idle agent starts a run unless run_if_idle is false.",
  interrupt: "End the current run of an agent. Its queued prompts come back to the user.",
  set_model: "Select the model for an agent.",
  set_thinking: "Select how much the model reasons for an agent.",
  set_title: "Set the title of an agent.",
  run_action: "Run a named action on an agent, such as compact, or stop on one running tool call by its id.",
  stop_job: "Stop a background job.",
  dialog_reply: "Reply to or cancel a dialog, such as a permission question.",
  action_reply: "Return the result of a UI action that the core asked for, or the reason it failed.",
  change_dir: "Move an idle agent to another working directory.",
  sandbox_run: "Ask whether a command in the sandbox may run. The sandbox sends it, not a UI.",
  restart: "Replace the core with the jig binary on disk and keep the session.",
  status: "Ask for the session's id, directory and state without joining it. Optional flags (`details`, `agents`, `jobs`, `dialogs`, `models`, `usage`, `vars`) include extra fields.",
  stop: "End the session. The core exits.",
};

export type MessageGroup =
  | "Responses"
  | "Transcript"
  | "Tool calls"
  | "Replay"
  | "State"
  | "Agents and jobs"
  | "Dialogs and UI actions"
  | "Restart";

/** The order in which the message groups are shown. */
export const groups: MessageGroup[] = [
  "Responses",
  "Transcript",
  "Tool calls",
  "State",
  "Agents and jobs",
  "Dialogs and UI actions",
  "Replay",
  "Restart",
];

/** Plain descriptions of the messages from the core, keyed by method. */
export const messages: Record<string, { group: MessageGroup; text: string }> = {
  response: { group: "Responses", text: "The response to one request. It carries the request's id and a result or an error." },
  replay_start: { group: "Replay", text: "A replay of past transcript begins. The messages until replay_end are history." },
  replay_end: { group: "Replay", text: "The replay ended. It holds a cursor to ask for older history." },
  resync: {
    group: "Replay",
    text: "The UI fell behind and messages were dropped. The UI clears its view, and the core sends the state again.",
  },
  user_message: { group: "Transcript", text: "A prompt from the user or from a hook, as part of the transcript." },
  queued_prompt: { group: "Transcript", text: "A prompt joined the agent's queue, with an id for later messages. It runs when the agent is free." },
  reply_start: { group: "Transcript", text: "The model's reply begins." },
  text_delta: { group: "Transcript", text: "The next piece of the reply's text, as the model streams it." },
  thinking_delta: { group: "Transcript", text: "The next piece of the model's reasoning, as it streams." },
  stream_discard: { group: "Transcript", text: "Discard streamed text, thinking, and uncommitted tool calls from a failed attempt or hidden streaming call." },
  reply: { group: "Transcript", text: "A finished reply, for a client that does not stream. Its calls follow." },
  tool_call: { group: "Tool calls", text: "The model asked for a tool call. It shows the tool and its arguments." },
  tool_start: { group: "Tool calls", text: "A tool call started to run. It lists the actions of the call, such as stop." },
  tool_output: { group: "Tool calls", text: "Output that a running tool printed, such as a line from a shell command." },
  tool_progress: { group: "Tool calls", text: "A one-line progress report from a running tool." },
  tool_result: { group: "Tool calls", text: "A tool call finished. It holds the result that the model reads." },
  notice: { group: "Transcript", text: "A line for the user, such as an error or a warning." },
  compaction: { group: "Transcript", text: "The conversation was summarized to fit the model's context." },
  event: { group: "Transcript", text: "News for the agent that does not come from the user, such as a finished job." },
  display: { group: "Transcript", text: "Something to show the user that the model does not read." },
  surface_update: { group: "State", text: "A session surface was created or updated. Every attached UI receives it." },
  surface_remove: { group: "State", text: "A session surface was removed or evicted. Every attached UI receives it." },
  session: { group: "State", text: "The session's working directory changed." },
  selection: { group: "State", text: "An agent's model or reasoning level changed." },
  models: { group: "State", text: "The list of models that can be selected changed." },
  usage: { group: "State", text: "The tokens and the cost of the agent's requests so far." },
  actions: { group: "State", text: "The actions that the agent offers now, such as interrupt during a run. It replaces the list before." },
  dialog_open: { group: "Dialogs and UI actions", text: "A question for the user opens, such as whether a command may run. Its activity is what the asking agent shows while it waits." },
  dialog_close: { group: "Dialogs and UI actions", text: "A dialog closed: it was answered, cancelled or ended." },
  agent_start: { group: "Agents and jobs", text: "A new agent joined the session's tree of agents. It holds the agent's details and run state." },
  agent_update: {
    group: "Agents and jobs",
    text: "An agent's details or run state changed, such as its title, the start or end of a run, its activity or a retry. It holds all of them. Every subscriber gets it.",
  },
  job_start: { group: "Agents and jobs", text: "A background job started." },
  job_end: { group: "Agents and jobs", text: "A background job ended." },
  job_remove: { group: "Agents and jobs", text: "A job was removed from the list of jobs." },
  vars: { group: "State", text: "Values that extensions published changed." },
  prompt_start: { group: "Transcript", text: "The queued prompt with this id left the queue and entered the conversation." },
  prompts_returned: { group: "Transcript", text: "An interrupt took prompts off the queue. The UI puts their text back in the editor." },
  ui_options: { group: "Restart", text: "Refreshed UI options after an in-place reload re-ran ui_attach hooks." },
  restart_pending: { group: "Restart", text: "A restart waits for a safe moment, or the wait was cancelled." },
  restarting: { group: "Restart", text: "The core replaces itself now. UIs attach again on the same connection." },
  run_action: { group: "Dialogs and UI actions", text: "The core asks the UI to run one of the UI's own actions. The UI replies once with its id." },
  action_cancel: { group: "Dialogs and UI actions", text: "The caller of a UI action no longer waits for the result. The UI can stop the action." },
};

/** Plain descriptions of the error codes of responses. */
export const errors: Record<string, string> = {
  already_attached: "The connection is already attached.",
  incompatible: "The UI speaks another protocol version than the core.",
  detached: "The UI left before the attach was done.",
  not_attached: "Only an attached UI may send this request.",
  refused: "The core had no room for the prompt.",
  unknown_model: "No model with this name can be selected.",
  no_model: "No model can be used yet.",
  busy: "The core cannot take the request now.",
  restart_failed: "This core cannot restart.",
  unknown_action: "No action has this name, it cannot run now, or the dialog is not open.",
  action_failed: "The extension action raised an error or was interrupted.",
  unknown_agent: "No agent of the session has this id.",
  unknown_job: "No job of the session has this id.",
  unsupported: "The method is not offered here.",
  invalid: "The parameters do not fit the method.",
  unreadable: "The client could not read the result. The core never sends this code.",
};
