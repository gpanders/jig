# 12. MCP

`tools/mcp.zig` connects to MCP servers over Streamable HTTP or stdio. HTTP servers can use OAuth 2.1 with PKCE (`net/oauth.zig`). The tool `search` on server `work` becomes `work__search`. Each connection moves through `connecting`, `authorizing`, `ready` and `failed`. Servers connect in parallel at startup. A run waits in `waiting_tools` while servers still connect, so the model gets a stable tool list.

When a server needs a login, jig starts a localhost callback listener and posts a notice with the URL. Prompts do not wait for the login, and that server's calls fail until it finishes. `jig auth login mcp:<server>` does the same from the command line. Credentials go in `auth.json`.

A Streamable HTTP server can lose a session. It then answers 404 to the old `Mcp-Session-Id`. jig drops the session, sends a new `initialize` and retries the call once. A second 404 fails the call. After a new login jig also starts a new session, because a server can tie a session to the credentials that opened it.

jig keeps each MCP tool's annotations on `jig.tools[name]`. Consecutive calls with `readOnlyHint` run together. MCP tools default to `lua` visibility, so the model calls them through the `lua` tool and their schemas stay out of the request.
