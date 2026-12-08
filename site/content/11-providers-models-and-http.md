# 11. Providers, models and HTTP

`providers/` holds four API shapes: `anthropic_messages`, `openai_responses`, `chat_completions` and `gemini`. `providers/http.zig` streams replies over SSE. `providers/chain.zig` links a request to a reply that the provider stored. `providers/catalog.zig` fetches model catalogs and caches them on disk. `providers/models.zig` holds the model list and clamps a thinking level to the nearest one that a model supports. For `anthropic_messages`, the `off` level sets `thinking.type`.

`net/http.zig` is jig's own HTTP/1.1 client, over plain TCP or `net/tls.zig`, which wraps mbedTLS. Both are labeled workarounds. Zig 0.17's `std.http.Client` cannot use another TLS backend, and its TLS client lacks P-521. Each file documents what Zig would need before jig can drop it. Requests stop on the agent's latch, during a DNS lookup and a catalog download too.

A provider can get its credential from an `auth.command`. These commands run in the background at startup. A request waits for its provider's token or for the agent's latch.

Compaction replaces the older part of the conversation with a summary in later requests. The journal keeps the full conversation. Compaction runs before a request when the context passes the model's window minus `reserve`, once after a provider rejects a request for its size, and when the user runs `compact`.

**Why it is this way**

- Workarounds for gaps in Zig's std are labeled, with what Zig would need. jig bypasses std where it falls short, behind a cross-platform interface.
