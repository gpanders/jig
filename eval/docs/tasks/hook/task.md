Extend jig so that an agent can run at most one shell command per turn. Later shell commands in the same run must not execute, and the model must get an error that explains the limit. The count starts again with each new turn. Other tools are not limited.

Write the extension in ./config/jig/init.lua. It is loaded when jig starts with XDG_CONFIG_HOME set to the absolute path of ./config.

The `jig` program is on PATH. To test your work, use jig's `fake` model, which needs no network. It answers the prompt `ping` with `pong`. For the prompt `$ COMMAND` it runs COMMAND in the shell. For the prompt `tools` it writes two files and runs two shell commands in one turn.
