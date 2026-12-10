# 12. MCP

`tools/mcp.zig` connects to MCP servers over Streamable HTTP or stdio. HTTP servers support OAuth 2.1 with PKCE (`net/oauth.zig`). A tool named `search` on server `work` is exposed as `work__search`. Each connection progresses through `connecting`, `authorizing`, `ready`, and `failed`. Servers connect in parallel at startup. A run waits in `waiting_tools` until initial server connections settle so the model receives a stable tool list.

When a server requires OAuth login, jig opens a localhost callback listener and emits a notice containing the authorization URL. Prompts do not block on login. Calls to that server fail until authorization completes. `jig auth login mcp:<server>` runs the same login flow from the CLI. Credentials are stored in `auth.json`.

If a Streamable HTTP server drops a session, it responds with HTTP 404 to the stale `Mcp-Session-Id`. jig clears the session, sends a fresh `initialize` request, and retries the call once. A second 404 fails the call. After re-authenticating, jig also opens a fresh session in case the server binds sessions to credentials.

jig exposes each MCP tool's annotations on `jig.tools[name]`. Consecutive calls marked with `readOnlyHint` run concurrently. Lua calls return an MCP tool's `structuredContent` as the result. Lua stubs describe that result from `outputSchema`. MCP tools default to `lua` visibility so the model invokes them through the `lua` tool without bloating direct tool schemas in every request.
