# Jig documentation

This documentation explains how to install, use, configure, and extend Jig. Start with [Getting started](getting-started.md). Each page in the table below covers one topic.

| Page | Covers |
| --- | --- |
| [Getting started](getting-started.md) | Installation, sessions, restarts, and queued prompts. |
| [Command line](cli.md) | Commands, options, messaging another session, and controlling a session from a script with `jig session`: JSON output, exit statuses, and wait conditions. |
| [Configuration](configuration.md) | Models, thinking levels, providers, credentials, MCP servers, compaction, context files, skills, and child agents. |
| [Tools and hooks](tools-and-hooks.md) | Custom tools, built-in tools, tool replacement, hooks, notices, usage, and JSON helpers. |
| [Library](library.md) | Files, paths, commands, hashes, and random values for extensions. |
| [Keys and actions](keys.md) | Key bindings, key syntax, UI and core actions, and triggering actions from Lua. |
| [User interface](ui.md) | Styled text, UI options, and dialogs. |
| [Terminal UI](tui.md) | Sessions, default keys, the transcript, terminal status, options, templates, themes, and syntax highlighting. |
| [Web UI](web.md) | `jig web`, the sidebar, panes and tabs, serving another web UI, and the HTTP API. |
| [Protocol](protocol.md) | Connect a client to a core, replay a conversation and stream replies. The installed documentation also has `protocol-reference.md`, which lists every request, message, type, and field. |
| [Sandbox](sandbox.md) | File access rules, environment filtering, network limits, and per-command policies. |
| [Changing Jig with Jig](changing-jig.md) | Editing and verifying a configuration from a running session. |

## Read the docs in a browser

Run `jig docs` to open the installed documentation in your web browser:

```sh
jig docs
jig docs key syntax
```

With a topic, `jig docs` opens the search results for the topic. When a section heading matches the topic exactly, it opens that section. The page searches every word of the query in headings and text, and ignores case. Press Enter to open the first result.

`jig docs` serves the pages from `127.0.0.1` on a free port and prints the address. It runs until you stop it with Ctrl-C. Use `--port PORT` to choose the port. Set `BROWSER` to the program that opens the address. A Jig built without the bundled web UI prints the documentation directory and exits with status 1.

## Type declarations and examples

The installed `share/jig/types/` directory contains Lua language server declarations for the core API (`jig.lua`) and TUI options (`tui.lua`). Working configuration and extension modules are in `examples/` in the repository and in the installed documentation directory.
