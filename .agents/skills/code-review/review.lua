-- Configures a session that reviews changes and cannot write to the repository.

local agent = jig.agents.default
agent.model = "cloudflare-ai-gateway/deepseek-v4.1-flash-1214"
agent.tools = { "-write", "-edit", "-agent.spawn" }
agent.limits = { steps = 60, time = 1800, cost = 0.5 }

local writable = { "/tmp", "/private/tmp", ".zig-cache", "zig-out", "~/.cache/zig" }
local tmpdir = os.getenv("TMPDIR")
if tmpdir and tmpdir ~= "" then writable[#writable + 1] = tmpdir end
jig.sandbox = { write = { allow = writable } }

jig.prompt.review = [[
You review changes to this repository. Follow .agents/skills/code-review/SKILL.md.

- Review only the changes that the user lists. Read other code to confirm a finding.
- Run `jj --ignore-working-copy show --git -r <id>` to read a change. Pass `--ignore-working-copy` to every `jj` command.
- The sandbox blocks changes to the source. You can build, and run tests to confirm a finding: `zig build test -Dtest-filter="<text>"`. Do not use `mise run` or run the full test suite. Tests that start a sandbox fail with "Operation not permitted" here, which is not a finding.
- List each finding with its severity, `file:line`, a failing input or state, and the smallest fix. Leave out style remarks.
- State which changes you did not finish.]]

jig.on("step_start", function(ctx, event)
  local limits = ctx.agent.limits
  local steps = limits.steps - event.step
  local budget = limits.cost - event.cost
  if steps > 10 and budget > limits.cost * 0.2 then return end
  table.insert(event.messages, {
    name = "review.limit",
    text = ("You have $%.2f left, and %d steps after this one. Finish your current check, then write the report."):format(
      budget,
      steps
    ),
  })
end)
