# 11. Providers, models, and HTTP

`providers/` implements four API formats: `anthropic_messages`, `openai_responses`, `chat_completions`, and `gemini`. `providers/http.zig` streams replies over SSE. `providers/chain.zig` links follow-up requests to provider-stored responses. `providers/catalog.zig` fetches model catalogs and caches them on disk. `providers/models.zig` maintains the model registry and clamps thinking levels to the nearest level supported by a model. For `anthropic_messages`, the `off` level sets `thinking.type`.

`net/http.zig` implements jig's HTTP/1.1 client over plain TCP or `net/tls.zig` (which wraps mbedTLS). Both modules are documented workarounds. Zig 0.17's `std.http.Client` cannot plug in an external TLS backend. Its built-in TLS client lacks P-521 support. Each module documents what Zig stdlib changes are needed before it can be removed. HTTP requests honor the agent's abort latch, including during DNS resolution and catalog downloads.

Providers can obtain credentials from an `auth.command`. These commands execute in the background at startup. Outbound requests wait on either the provider token or the agent's abort latch.

Compaction replaces older conversation history with a summary for subsequent provider requests while preserving the full history in the journal. Compaction runs automatically before a request when context exceeds the model window minus `reserve`, once after a provider rejects a request for context length, or when triggered manually via `compact`.

**Why it is this way**

- Every workaround for Zig stdlib limitations is explicitly labeled with its removal criteria and isolated behind a cross-platform interface.
