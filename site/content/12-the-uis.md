# 12. The UIs

Both UIs are regular clients of the same wire protocol with no special privileges. Keybindings, layout, themes, and dialog rendering belong entirely to each UI. The core sends semantic data and named values.

## TUI

The TUI (`src/tui/`) renders with vaxis. It caps redraws at 60 frames per second during streaming while rendering input immediately. Transcript images and inline `display` visuals render via the Kitty graphics protocol, falling back to Markdown or plain text when no image representation is available. Prompts accept pasted PNG, JPEG, GIF, and WebP images up to 5 MiB each.

The screen is organized as a workspace of tabs. Each tab holds a split tree (`tui/layout.zig`) whose leaves are panes (`tui/Pane.zig`). Each pane displays one agent's feed with independent scroll, selection, and prompt editor, submitting prompts to that agent. A feed (`tui/Feed.zig`) holds one agent's transcript, queue, and status, shared across any panes viewing that agent. The workspace persists each session's layout. Replay fetches 100 records per page, requesting older pages as the user scrolls to the top.

Keybindings belong to the TUI. The `keys` option is an ordered list of `{ key, action, args }` entries editable from `ui_attach` hooks. Bindings support key sequences (`ctrl+s>t`) and modal bindings (`transcript/j`). The `thinking` option selects `hidden`, `collapsed`, or `expanded` views. The `tools` option selects `coalesced`, `collapsed`, or `expanded` views. Themes map core semantic roles to terminal colors. Tree-sitter grammars load dynamically on a background thread rather than being linked into the binary.

## Web UI and jig web

`jig web` runs an HTTP proxy in `web/web.zig`. Each browser connection becomes an independent UI client on a core socket (`web/Bridge.zig`). `web/Cores.zig` spawns `jig serve --stdio` cores, discovers running cores from runtime directories, and keeps a core alive while any browser uses it. The proxy maps the protocol onto HTTP: `/events` streams server-sent events and `/rpc` dispatches requests. Additional endpoints list and search sessions, report status, and list directories.

The web UI is a Svelte and TypeScript app built with Vite and pnpm. Like the TUI, it provides tabs, a split tree, and panes where each pane follows one agent or named surface. Its sidebar groups sessions by project with live status indicators and lists every session's agents. Prompts and interrupts target the active pane's agent. Inline `display` items and named HTML/SVG surfaces render `text/html` and `image/svg+xml` inside sandboxed iframes (`sandbox="allow-scripts"` without `allow-same-origin`) while tool call and tool result boxes keep highlighting HTML as source code. On a surface updated through `jig.ui.surfaces.set`, an optional `data` JSON payload is delivered to the iframe via `postMessage` (`window.jig.data` and `window.jig.onUpdate`) without reloading `srcdoc` when the HTML shell is unchanged. Interactive surfaces may invoke explicitly allowlisted session actions via `window.jig.action(name, args)`, validated against `surface.actions` in both the web UI and the core. Removing a surface broadcasts `surface_remove`, closing panes viewing it in both UIs.
