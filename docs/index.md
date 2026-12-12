# Jig documentation

This documentation explains how to install, use, configure, and extend Jig. Start with [Getting started](getting-started.md). Each page in the table below covers one topic.

| Page | Covers |
| --- | --- |
| [Getting started](getting-started.md) | Installation, command-line options, sessions, default keys, and transcript interactions. |
| [Configuration](configuration.md) | Models, thinking levels, providers, credentials, MCP servers, compaction, context files, skills, and child agents. |
| [Tools and hooks](tools-and-hooks.md) | Custom tools, built-in tools, tool replacement, hooks, notices, usage, and JSON helpers. |
| [Library](library.md) | Files, paths, commands, hashes, and random values for extensions. |
| [Keys and actions](keys.md) | Key bindings, key syntax, UI and core actions, and triggering actions from Lua. |
| [User interface](ui.md) | Styled text, UI options, and dialogs. |
| [Terminal UI](tui.md) | TUI options, footer and editor templates, dialog keys, and syntax highlighting. |
| [Web server](web.md) | `jig web`, serving another web UI, and the HTTP API for web UIs. |
| [Sandbox](sandbox.md) | File access rules, environment filtering, network limits, and per-command policies. |
| [Changing Jig with Jig](changing-jig.md) | Editing and verifying a configuration from a running session. |

## Search documentation

Run `jig docs` from a shell to locate or search the installed documentation:

```sh
jig docs
jig docs jig.action
```

Without arguments, `jig docs` prints the documentation directory. With one or more arguments, it joins them with spaces and prints matching Markdown lines as `path:line: text`. Search ignores case.

## Type declarations and examples

The installed `share/jig/types/` directory contains Lua language server declarations for the core API (`jig.lua`) and TUI options (`tui.lua`). Working configuration and extension modules are in `examples/` in the repository and in the installed documentation directory.
