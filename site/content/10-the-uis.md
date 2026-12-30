# 10. The UIs

jig ships two UIs: a terminal UI and a web UI. Both are ordinary clients of the protocol (section 6). This section explains what the core leaves to UIs, and how each UI is built.

## The core sends meaning, not presentation

The core sends what happened, not how to show it. A message carries a role, such as `error` or `muted`, not a color. Status values, such as the model or a branch name, arrive as named values, and each UI decides where to show them. Keys, layout, themes, and the look of dialogs belong to each UI.

A terminal and a browser can then show the same session in the way that suits each of them. A new UI does not need changes in the core, and a change in one UI cannot break another.

## Panes follow agents

Both UIs use the same layout model. The screen has tabs. Each tab is split into panes, and each pane follows one agent. A pane has its own scroll position, selection, and prompt editor, and a prompt goes to the pane's agent. Two panes can show two children side by side while the root keeps working.

In the TUI, panes that show the same agent share one copy of its transcript. Each UI replays a transcript one page at a time and fetches older pages only when the user scrolls up, so a long session opens quickly.

Type `@` to browse files. Press Enter to accept a suggestion or Escape to keep the text literal. The core resolves accepted references when you submit the prompt. Expand an attachment below the message to inspect its contents.

## Terminal UI

The TUI draws with vaxis. While a reply streams, it redraws at most 60 times a second, but it shows typed input at once. It shows images with the Kitty graphics protocol when the terminal supports it, and text otherwise.

Syntax highlighting uses tree-sitter grammars. The TUI loads a grammar on a background thread the first time a language appears, so grammars are not built into the executable and do not block drawing.

## Web UI

`jig web` runs a small HTTP server. Each browser connection becomes one client of a core. A WebSocket carries the protocol messages in both directions. The server starts cores for new sessions, finds running cores from their runtime directories, and keeps a core running while a browser uses it.

Extensions and tools can show HTML and SVG in the web UI. Such content runs in an iframe with scripts allowed but without access to the page's origin. It cannot read the page around it or the page's storage. A surface can run only the session actions that it lists, and both the web UI and the core check the list.

The TUI is in [tui/](tui/tui.zig). The web server is in [web.zig](web/web.zig). The web UI's source is in `src/web/`.
