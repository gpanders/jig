# Changing jig with jig

This page is for the agent, when the user asks it to change how jig works.

## Where things are

| What | Where |
| --- | --- |
| config | `jig.paths.config`, usually `~/.config/jig` |
| entry point | `init.lua` in the config |
| modules | `.lua` files in the config, loaded with `require`; first in `~/.local/share/jig` |
| Lua API | `types/jig.lua`, next to the docs |
| examples | `examples/`, in the docs |
| sessions | `jig.paths.sessions` |

`jig docs <text>` finds where the docs mention something.

## Make a change

1. Read `init.lua` and the modules it requires before you change them.
2. Put new code in a module beside `init.lua` and `require` it, so each change stays small and easy to undo.
3. Check names and fields in `types/jig.lua`. Do not guess them.
4. Tell the user to press ctrl+shift+r. jig restarts with the new config and keeps the conversation.

## Check a change

After the restart, an error in `init.lua` shows as a notice with the file and the line, such as:

```
init.lua:7: jig.bind: cannot read the key ctrl+b>c
```

What came before that line still works. Fix it and restart again. If `init.lua` breaks jig, the user can start without it:

```sh
jig --no-init
```

## Be careful

- Your config runs with the user's rights. Do not add code that sends data elsewhere, deletes files or runs commands the user did not ask for.
- If the sandbox denies writes to the config, say so and show the user the change instead.
- Keep the user's style and comments. Change only what they asked for.
