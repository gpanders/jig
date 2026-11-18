# jig docs

jig is a coding agent for the terminal. You change it with Lua in `~/.config/jig/init.lua`.

- [Getting started](getting-started.md): install, the first run, the keys.
- [Configuration](configuration.md): models, providers, keys for providers, context files, skills, agents, the system prompt.
- [Tools and hooks](tools-and-hooks.md): add tools for the model, and change what happens in a run.
- [Keys and actions](keys.md): bind keys, and run actions from Lua.
- [The UI](ui.md): the footer, the editor borders, and dialogs.
- [The sandbox](sandbox.md): limit what commands can read and write.
- [Changing jig with jig](changing-jig.md): how the agent edits your config and checks its work.

The Lua API is in `types/jig.lua`, next to this folder (`share/jig/types/jig.lua`). Each function and field there has a short note. `examples/` holds an `init.lua` and modules that work as they are.

Search the docs from a shell:

```sh
jig docs              # where the docs are
jig docs jig.bind     # every line that mentions jig.bind
```
