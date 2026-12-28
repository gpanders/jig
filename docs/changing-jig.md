# Changing Jig with Jig

Use this procedure to change a Jig configuration from a running session. It applies to both users and agents.

## Locations

| Item | Location |
| --- | --- |
| Configuration directory | `jig.paths.config` (default: `~/.config/jig`) |
| Entry point | `init.lua` in the configuration directory |
| Extensions | `.lua` files in `$XDG_DATA_HOME/jig/extensions` or the configuration directory, loaded with `require` |
| Lua API declarations | `types/jig.lua` and `types/tui.lua` beside the documentation directory |
| Examples | `examples/` in the documentation directory |
| Sessions | `jig.paths.sessions` |
| Extension data | `jig.paths.data` (default: `~/.local/share/jig`) |
| Extension state | `jig.paths.state` (default: `~/.local/state/jig`) |
| Core Unix socket | `jig.paths.socket` (set once the core is listening) |

Run `jig docs <topic>` to search the installed documentation for an option or function in a web browser.

## Procedure

1. Read `init.lua` and any modules it loads before making changes.
2. Check exact names, fields, and signatures in the [documentation](index.md) or in `types/jig.lua` and `types/tui.lua`. Do not guess field names.
3. Place new extensions in a module beside `init.lua`. Load the module with `require` to keep each change isolated.
4. Preserve the existing formatting and comments. Change only what was requested.
5. Tell the user to press `ctrl+shift+r` when Jig is idle to restart and load the new configuration. A saved session retains the conversation.

## Verify changes

If `init.lua` raises an error on restart, Jig displays a notice with the file name and line number:

```text
init.lua:7: jig.action: name must be namespace.name, got 'status'
```

Statements executed before the error can still take effect. Fix the error and restart again. If a broken `init.lua` prevents Jig from starting, start without it:

```sh
jig --no-init
```

## Security

Configuration code runs with the user's privileges outside the sandbox. Do not add code that sends data to external services, deletes files, or runs unrequested commands. Review changes before restarting.

If the sandbox denies writes to `jig.paths.config`, report the denial and show the proposed change to the user instead.
