# 2. The Loop and the agent state machine

An agent's turn touches many things at once. The model streams a reply. Tools run and print output. Hooks change the request and check each call. UIs send prompts and interrupts at any moment. A child agent can finish while its parent is still busy. This section explains how jig keeps all of this consistent without locks around the conversation.

## One task owns the state

The Loop is a single task that owns every agent, client, dialog, and tool call. No other task changes them. A task that has news, such as a finished tool call or a new request from a UI, sends the Loop an event. The Loop handles events one at a time.

The Loop reads requests from UIs before other events. An interrupt therefore never waits behind a queue of tool output.

Work that blocks, such as a model request or a tool call, runs on a worker task. The Loop hands the agent's conversation to the worker and gets it back when the worker finishes. While a worker holds a conversation, the Loop does not touch it. Each conversation has exactly one writer at any time, so it needs no lock.

## State machines decide, the Loop acts

Two state machines decide what an agent does next:

- **`Agent`** lives as long as the agent. It starts a turn when input arrives, runs the hooks around the turn, and reports when the agent is quiescent.
- **`Turn`** lives for one turn. It checks the model, compacts the conversation when it is too long, streams replies, and runs tool calls in batches until a reply has no calls.

Neither machine performs I/O. Each takes an event and returns its new state and a list of commands, such as "run the `turn_start` hooks" or "stream a reply". The Loop and its workers carry out the commands and send the results back as new events.

This split has two benefits. A test can drive a machine through every state with no model, disk, or network. The same code compiles to WebAssembly, so this guide can run it in the browser.

The figure below runs `Agent` through one normal turn. The Loop sends each event to the agent. The agent changes state and returns commands, and the Loop carries them out. The turn makes one tool call, then replies without calls.

<!-- figure turn -->

The [state machine page](/docs/machine) charts every state of `Agent` that a new agent can reach, and the events that move it between them.

## A turn, step by step

A prompt from a UI travels through these steps:

1. The UI sends the prompt to one agent. The Loop queues it on that agent. If the agent cannot take it yet, the Loop sends it to the agent's subscribers as a queued message.
2. If the agent is idle, `Agent` starts a turn. On a new agent's first turn, `agent_spawn` runs before `turn_start`. Then `turn_start` hooks run, and the queued prompts and waiting posts move into the conversation.
3. `Turn` runs the `step_start` hooks, builds the request, and streams the reply. Text arrives at the UIs as it streams.
4. If the reply has tool calls, `Turn` runs them in batches. Each batch passes three phases: `tool_call` hooks check the calls, the allowed calls run, and `tool_result` hooks can change the results.
5. `Turn` sends the results back to the model. Steps 3 to 5 repeat until a reply has no tool calls.
6. If more input arrived during the turn, the agent starts another step in the same turn. Otherwise the `before_turn_end` hooks can continue the turn with a new prompt, and then the `turn_end` hooks run.
7. The agent becomes idle. When it also has no running jobs and no waiting input, it is quiescent: any agent waiting for it receives its last reply (section 4), and `agent_quiescent` hooks run without blocking the agent.

## Input waits for the right moment

Input can arrive at any time: a prompt from the user, or a post from another agent, an extension, a client, or jig, such as the notice that a job ended. The Loop stores it, and `Agent` decides when it enters the conversation. A busy agent takes new input at the start of its next step. An idle agent starts a new turn for it.

`Agent` also holds input back when a turn must not start: while the conversation is being compacted, while a restart is pending, while `session_start` hooks run, or while no model is selected. After the user interrupts or stops a turn, posts wait for the user's next prompt instead of starting a turn.

## Interrupts reach every part of a turn

Each agent has an abort signal. Model requests, tool calls, hooks, and network lookups all check it. An interrupt sets the signal, so every part of the turn ends promptly, even a DNS lookup.

`Turn` does not stop at once when it is interrupted. It waits for its active worker to return, so the conversation is always in a consistent state. Calls that have not started are skipped, and the interruption is recorded in the conversation and the journal.

The Loop is in [Loop.zig](core/Loop.zig). The state machines are in [Agent.zig](core/Agent.zig) and [Turn.zig](core/Turn.zig). Events reach the Loop through [`Doorbell.select`](core/core.zig:Doorbell.select).
