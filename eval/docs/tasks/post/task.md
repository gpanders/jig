Extend jig so that the model learns when ./notes.txt changes. When a turn of the root agent ends and the contents of notes.txt in the agent's working directory differ from what they were when that turn started, add the text `notes.txt changed` to the conversation once. Creating the file counts as a change. The text must not start a turn. The model gets it together with the user's next prompt.

Write the extension in ./config/jig/init.lua. It is loaded when jig starts with XDG_CONFIG_HOME set to the absolute path of ./config.

The `jig` program is on PATH. To test your work, use jig's `fake` model, which needs no network. It answers the prompt `ping` with `pong`. For the prompt `$ COMMAND` it runs COMMAND in the shell and then replies `done`.
