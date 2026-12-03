-- An init.lua that loads every example. Copy the ones you want next to your
-- own init.lua ($XDG_CONFIG_HOME/jig) and require them.

require("sandbox")
require("providers")
require("tui.footer")
require("tui.editor")

require("tools.now")
require("tools.build")
require("tools.todo")
require("tools.question")
require("tools.strict_bash")
require("tools.described_bash")

require("hooks.guard")
require("hooks.redact")
require("hooks.timing")
require("hooks.project")
require("hooks.progress")
require("hooks.auto-title")
require("hooks.idle-compact")
require("web")
