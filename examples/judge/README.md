# Judge Extension

A portable tool-call judge that pairs a deterministic allowlist with a contextual, schema-enforced LLM judge (`jig.models.text`), extension hooks (`judge.policy` and `judge.evaluate`), interactive approval dialogs (`jig.ui.dialog`), and an offline transcript replay script.

## Install

Copy `examples/judge/` into your configuration directory (`$XDG_CONFIG_HOME/jig/judge`, default `~/.config/jig/judge`) and load it in `init.lua`:

```lua
local judge = require("judge")
judge.model = "anthropic/claude-sonnet-4-5" -- defaults to the calling agent's model
judge.mode = "shadow" -- "off" | "shadow" | "enforce"
```

## Modes

- `shadow` (default): logs verdicts, latency, and token usage to `jig.paths.state .. "/judge/YYYY-MM-DD.jsonl"` without blocking tool calls.
- `enforce`: blocks unauthorized calls (`deny`), opens a `jig.ui.dialog` with `Allow once`, `Allow for this session`, and `Deny` options for ambiguous calls (`ask`), and fails closed on persistent errors or headless approvals.
- `off`: disables judging.

Use the `Set judge mode` (`judge.mode`) action to switch modes during a session.

## Extending with `judge.policy` and `judge.evaluate`

Other extensions and project configs can attach standing policy text and deterministic verdicts without modifying the judge module:

```lua
jig.on("judge.policy", function(_, e)
  e.policy.my_team = {
    scope = "all", -- "root" (default) or "all"
    text = "- Never deploy to the production account without explicit approval.",
  }
end)

jig.on("judge.evaluate", function(_, e)
  local tool = e.call.canonical
  if tool == "my_mcp.list_items" then
    e.results.my_team = { verdict = "allow", reason = "read-only MCP call" }
  end
end)
```

Policy sections are sorted by key for prompt-cache stability. Evaluation results across handlers combine by strictest verdict (`deny` > `ask` > `allow`), and an extension `deny` or `ask` overrides the base allowlist.

## Offline Replay

Replay a saved Jig session JSONL or labeled corpus file through your active `init.lua`, policy, and extension overlays without executing any tools (requires `jig` and `jq` on `PATH`; override the binary with `JIG_BIN`):

```sh
./replay.sh ~/.local/state/jig/sessions/<project>/<session>.jsonl
./replay.sh --limit 100 --skip-llm ~/.local/state/jig/sessions/<project>/<session>.jsonl
```
