# 13. The UIs

Both UIs are clients of the same protocol, and neither has special rights. Keys, layout, themes and dialog views belong to each UI. The core sends semantic data and named values.

## TUI

The TUI (`src/tui/`) uses vaxis. It draws at most 60 frames a second while text streams, and at once for input. Images in the transcript show with the kitty graphics protocol, and a prompt can carry pasted PNG, JPEG, GIF or WebP images up to 5 MiB each.

The screen is a workspace of tabs. Each tab is a tree of splits (`tui/layout.zig`), and each leaf is a pane (`tui/Pane.zig`). A pane shows one agent's feed with its own scroll, selection and prompt box, and sends to that agent. A feed (`tui/Feed.zig`) holds one agent's transcript, queue and status, and every pane on that agent shares it. The workspace saves each session's layout. Replay loads 100 records at a time, and a pane asks for the page before when you reach the top.

Keys belong to the TUI. The `keys` option is a list of `{ key, action, args }` entries, oldest first, and `ui_attach` hooks edit it. Keys support sequences (`ctrl+s>t`) and modes (`transcript/j`). The `thinking` and `tools` options pick hidden, collapsed or expanded views. Themes map the core's semantic roles to colors. Tree-sitter grammars load at runtime on a background thread, and none is built into the binary.

## Web UI and jig web

`jig web` is an HTTP proxy in `web/web.zig`. Each browser connection becomes its own UI client on a core's socket (`web/Bridge.zig`). `web/Cores.zig` starts `jig serve --stdio` cores, finds live ones from runtime directories and keeps a core while a browser still uses it. The proxy speaks the protocol over HTTP: `/events` streams messages as server-sent events and `/rpc` sends one request. Other endpoints list and search sessions, report status and list directories.

The web UI is Svelte and TypeScript, built with Vite and pnpm. Like the TUI, it has tabs, a split tree and panes, and each pane follows one agent with its own prompt box. Its sidebar groups sessions by project with their live state, and lists each session's agents. Send and interrupt go to the pane's agent.

**Why it is this way**

- A UI is anything that speaks the protocol, and the core assumes nothing more.
- The core does no layout and owns no overlays. Keys and modes belong to each UI.
- Most TUI features also go to the web UI, to test the UI-agnostic design.
- `jig web` serves the protocol and nothing UI-specific, and it must support custom web UIs.
- Svelte, with pnpm for its packages.
- The core has no themes, only semantic roles.
- Grammars load at runtime, and none is linked in.

Both UIs have a split tree of panes and tabs. Any pane shows any agent, and each pane has its own prompt box that sends to its agent. The running-jobs view shows only the pane agent's jobs.
