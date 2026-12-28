# 6. Protocol and transport

Every client reaches the core through one protocol. The TUI, the web UI, the Neovim plugin, and `jig session` have no other way in. This section explains the shape of the protocol and how the core sends to clients that read at different speeds.

## Requests, responses, and messages

The protocol is JSON, one object per line. A client sends requests, each with an id. The core answers each request once with a response that carries the same id. The core also sends messages without a request, as things happen: a reply streams, a tool starts, an agent finishes.

The types of every request, response, and message are defined once, in Zig. The web UI's TypeScript types are generated from them, so the two cannot drift apart. The [protocol page](/docs/protocol) lists every request, message, and error.

The figure below holds traffic recorded between a UI and a core that runs on a fake model. Requests go from the UI to the core. Responses and messages go from the core to the UI. Select a scenario, step through it, and select a line to read what it means.

<!-- figure protocol -->

## Attach, subscribe, and replay

A client can do three separate things:

- **Attach** as a UI. An attached UI receives dialogs and UI options, and it can answer dialogs. A client that only watches does not attach.
- **Subscribe** to an agent, to receive its transcript as it happens. A client can subscribe to several agents or to all of them, and it can select the messages that it receives.
- **Replay** an agent's past transcript, one page at a time. Each finished reply is one message.

Keeping these apart lets a client take only what it needs. A status bar can follow one agent without attaching. A notifier can receive the notices of every agent and nothing else. A UI that opens an old transcript can page through it without loading all of it.

A UI subscribes before it replays. A message that arrives between the two is then in the subscription, and the UI misses nothing.

## Large content on request

A file or chart shown with the `display` tool can be several megabytes. The message about it has only its caption, its type, its size, and an ID. For an image, it also has the width and height, so that a UI can reserve the space. A UI requests the content with that ID when the user can see it. A long transcript therefore replays without reading these files.

The request is also the point where the core converts content. Each UI lists the types that it can show. When an extension has a converter for the content, one UI can receive a diagram as SVG and another as PNG, each in its own colors. Nothing is converted for a UI that does not ask.

Surfaces work the same way, but content that a UI can show arrives with the surface. Only a part that needs a converter arrives with an ID. The core stores the source and never the converted forms.

## State, not changes

Messages about an agent's state carry the full state. When an agent's title, model, or turn state changes, the core sends a complete `agent_updated`, not only the field that changed. A UI that attaches late, or that lost messages, does not need the history of changes to show the current state.

These messages go to every attached UI and to every client subscribed to the agent or one of its ancestors. A UI can show the whole tree without one subscription for each agent.

## Slow clients do not slow the core

The core must not wait for a client. A browser on a slow network, or a UI that stopped reading, would otherwise stop every agent in the session.

Each connection has an outbox. The core puts a message into it and continues at once. A separate writer task sends the outbox to the client. When the outbox grows past its limit, it drops messages that it can restore later, such as text deltas and tool output. When the client catches up, the core sends `messages_dropped` and the current state. The client requests a replay of each transcript that it shows. Messages that a client cannot recover this way, such as responses and dialogs, are never dropped. A client that falls very far behind is disconnected.

The figure below runs the real outbox, compiled to WebAssembly. Its limit is 128 bytes instead of 8 MiB. Press play to stream a reply. Slow the client down to see the outbox drop messages and the client recover.

<!-- figure outbox -->

## Custom MIME types

Rich tool output, notices, and surfaces travel as recursive trees of parts (`parts`, nested up to 16 levels deep). Each part can set `layout` (`"stack"` by default, or `"tabs"` for interactive tab bars) and holds a `bundle` of representations keyed by MIME type. A UI declares the types it renders in `attach.accept`, and the core filters each bundle to entries that match (falling back to `text/plain` when none match).

Jig defines two custom MIME types under `application/vnd.jig.*`:

- `application/vnd.jig.segments+json` carries styled text as a `Block` object (`text` plus styled `runs` with semantic roles and text flags).
- `application/vnd.jig.input+json` carries a declarative single-line text input (`action`, optional `placeholder`, `label`, `value`, `field`, and base `args`). When submitted, the UI merges `args` with `{ [field]: typed_text }` (`field` defaults to `"text"`) and dispatches `action_run`.

Clients that do not advertise these types receive the part's fallback entry (such as `text/plain`).

The protocol types are in [protocol.zig](protocol/protocol.zig), and the framing is in [wire.zig](protocol/wire.zig). The outbox is in [Outbox.zig](core/Outbox.zig).
