-- An init.lua that loads every example. Copy the `lua` directory next to your
-- own init.lua ($XDG_CONFIG_HOME/jig) and require the ones you want.

require("sandbox")
require("providers")
require("footer")

require("tools.now")
require("tools.todo")
require("tools.strict_bash")

require("hooks.guard")
require("hooks.redact")
require("hooks.project_rules")
require("hooks.timing")
