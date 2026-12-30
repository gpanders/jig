# 9. Models, providers, and MCP

jig talks to the outside world in two ways: it sends requests to model providers, and it connects to MCP servers for more tools. This section explains how jig keeps both behind simple interfaces, and how it keeps a slow or failing service from blocking a turn.

## One interface for every provider

Providers use different API formats. jig implements four: Anthropic Messages, OpenAI Responses, Chat Completions, and Gemini. Each format converts jig's conversation into its request and converts the streamed reply back into the same events. The rest of the core does not depend on the format.

All four formats use the same sequence of text and images. Each image reference includes its provider and display name so the model can distinguish files in the same prompt.

Each provider can publish a catalog of its models. jig downloads catalogs and caches them on disk, so a new session has a model list at once. Each model declares its context window and the thinking levels it supports. A requested level that a model does not support moves to the nearest level that it does.

Some providers can check tool arguments against the tool's schema. jig converts each schema to the form that the provider accepts. A tool whose schema cannot be converted is sent without the check.

## Its own HTTP client

jig has its own HTTP/1.1 client, with TLS from mbedTLS. Zig's standard HTTP client cannot use an external TLS library, and its own TLS lacks some curves that servers use. The client and its TLS module are marked as workarounds, with build checks that report when they can be removed.

The client checks the agent's abort signal at every step, including DNS lookups and catalog downloads. An interrupt never waits for a slow network.

## Credentials do not block startup

A provider can get its token from a command, such as a password manager. jig runs these commands in the background when it starts. A request waits for the token or for the agent's abort signal, whichever comes first. When the provider rejects a token, jig runs the command again once and retries.

## Compaction

A conversation can outgrow the model's context window. Compaction replaces older messages with a summary in the requests that follow. The journal keeps the full conversation, so a UI can still show it.

Compaction runs in three cases: before a request when the conversation is too close to the window, once after a provider rejects a request as too long, and when the user asks for it.

## MCP servers

An MCP server provides tools over HTTP or standard input and output. jig saves the tool list of each server on disk. A later core offers the saved tools without connecting. The first call to one of the tools connects to the server and then runs, so the agent does not lose a turn. An unused server costs no process and shows no login prompt. The list can be out of date. The first connection saves a new list for later cores, and the current core keeps the tools it offers, because a new tool list invalidates the provider's prompt cache.

A server without a saved list connects when the core starts, in parallel with the others. The `defer = false` setting does the same for a server that must always be ready. A request waits up to 5 seconds for these connections. Adding tools later also invalidates the prompt cache, so a short wait costs less than adding the tools one request later. The limit prevents a server that does not respond from blocking the agent. After one wait reaches the limit, later requests do not wait. They include the tools of a slower server once it connects.

MCP has two generations of its protocol. Older servers keep a session, which begins with a handshake. Since version 2026-07-28, there is no session, and each request carries everything the server needs. jig asks each server which versions it supports and uses the newer protocol when it can.

A server can also offer events. jig makes each event type a tool that waits for the next event, so events need no new concept: a call waits inline or runs as a background job when `background` is true, passes through the same hooks, and belongs to the agent that made it. A Lua caller can pass a function to receive every event of one call. jig handles reconnects itself and reports only when events may be lost.

A server that needs a login does not block prompts. jig shows a notice with the login link and continues. Calls to that server fail until the login is complete.

MCP tools are visible only through the `lua` tool by default (section 8). A model can use a large server without its schemas in every request.

Tool catalogs can also refresh without restarting the core. A server's `notifications/tools/list_changed` notification on stdio or an active HTTP stream refreshes that server in the background, an in-place reload refreshes connected servers in the background, the `mcp_refresh` action refreshes them on demand, and `jig.catalog.refresh` refreshes from inside a `lua` tool script. Each connection swaps in a new catalog snapshot only when the tool list changes, and older snapshots are freed at quiescent core safe points so active turns and scripts keep valid tool pointers.

The provider interface is in [provider.zig](providers/provider.zig). The HTTP client is in [http.zig](net/http.zig). MCP is in [mcp.zig](tools/mcp.zig). Compaction is in [compaction.zig](core/compaction.zig).
