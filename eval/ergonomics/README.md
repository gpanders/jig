# Agent ergonomics

Measure tool use and recovery in local Jig journals. Run from the repository root.

`mise run eval` lists the evaluation suites. `mise run eval ergonomics`
lists the commands of this suite. The evaluation executable is a release
build unless you pass `-Doptimize` or `--release`. `zig build install-eval`
installs it as `zig-out/bin/eval`.

```sh
mise exec -- zig build test-eval
mise run eval ergonomics analyze --group=model SESSION_DIR
mise run eval ergonomics analyze --role=root --episodes SESSION.jsonl.gz
mise run eval ergonomics analyze --split=1796083200000 --json SESSION_DIR
```

Pass files or directories. Directory searches include child sessions. Use disjoint
inputs to avoid double counting. The reader snapshots journals without taking a
file lock, so live sessions can be analyzed while open. It skips unreadable files
and unsupported formats. A truncated final line counts as partial. Check the
skipped and partial counts.

## Collection

The analyzer reads native journal records, including the structured
`details` recorded on `tool_result` entries (job ID, exit
code, kill reason, signal, and read range fields). For older journals without
structured details, timeouts, aborts, and read continuations fall back to
result text matching.

To label a local experiment, register a hook with fixed revision and
configuration identifiers. Use a fresh session for each configuration.

```lua
jig.on("turn_start", function(ctx)
  pcall(ctx.post, { name = "eval.context", details = { revision = "A", config = "small" } })
end)
```

The last label applies to the file. Missing labels have no inferred value.
Request totals count each usage record, legacy records included, by its
own time and model. Tool, namespace, and origin filters omit request
totals. Only attributed step requests contribute to step tokens and prices. Cache warming and
compaction do not count as step requests. Check coverage before comparing.

## Reading the report

Each assistant record counts as one step. A batch contains multiple non-UI
model calls (`status` and `notify` are excluded) in one step. Work counts
tool-using steps outside pure catalog discovery or polling of running jobs
(text-only steps are excluded; checking a completed job with `job__status`
or `job__output` does not count as polling). The affected count includes
each matching step once. Episodes can overlap. A nonzero shell exit, an
abort, an auth expiration, a compaction reread, or an unclassified error
alone does not mark a step as affected (`payload_too_large` and
`soft_error` do). Active `tool_ms` excludes long-poll `__watch_` calls,
which are reported separately under `watch_ms`.

Use `--group=day` for UTC days since 1970-01-01. Other group keys are
`model`, `provider`, `role`, `tool`, `namespace`, `origin`, `project`,
`config` and `revision`. Use these keys as exact filters, for example
`--origin=script`, `--tool=job__output` or `--role=child`. Tool filters
restrict step counts to steps with matching calls. Use Unix milliseconds
for `--from` (inclusive), `--until` (exclusive) and `--split` (first step
time in the second group). Nested calls use their own call timestamp when
recorded. A split and a grouping are mutually exclusive.

`--episodes` prints local references. Inspect the referenced journal records
locally. Script and result text matches are heuristics. A literal describe
call in the parent script does not prove execution order; described tool
tracking resets at compactions, and `described_error` counts only
`invalid_args` failures on described tools. Recovery estimates scan up to
six steps ahead for the next call to the same tool (and the same path when
the failed model call has one), allowing batched steps and intervening calls,
and skip domain, aborted, and auth failures. Repeated failures track the
same tool (or tool and path) failing again within three steps. Repeated
ranges detect overlapping reads of at least 20 lines and 50% of the new
range within ten steps (cleared on edit, write, or compaction; reads of
previously read files within five steps after compaction count as
`compaction_reread`). Missing retries or non-path tools without a retry
leave the outcome unknown. A background launch alone does not prove
completion. Compare similar cohorts. Historical differences do not establish
causation.

`--json` emits schema 1 aggregates. It excludes group labels, paths, IDs,
commands, model and tool names, raw results, and messages. It retains detector
versions, counts, sums, token and time distributions, prices when available,
edit batch counts, and recovery outcomes. Bucket zero counts zero. Bucket
`k > 0` covers integers from `2^(k-1)` through `2^k - 1`. Bucket arrays
end at the highest nonempty bucket. Edit arrays start at one edit and end
at seven or more. Compare only compatible versions, filters, and coverage.
Review aggregates before sharing, especially for small cohorts. No data is
uploaded.

## Controlled trials

Build Jig with the fake provider for an offline smoke test.

```sh
mise run build
mise run eval ergonomics trial --case=smoke --model=fake --trials=1 --budget=0 zig-out/bin/jig
```

`--case` selects the case and `--model` the model ID. `--trials` sets the
trials per executable. `--budget` is the dollar budget. Pass one or two
trusted Jig executable paths.
The smoke case uses the scripted provider with `--budget=0`. With `--budget=0`,
other cases require macOS and a free local chat completions server at
`127.0.0.1:8080/v1/chat/completions`, and no provider credentials are inherited.
With a positive `--budget` (for example `--budget=1.00`), the runner uses
Jig's configured providers (inheriting environment variables, copying
`auth.json` when present, and optionally loading `--providers=FILE` for custom
provider definitions) and stops launching new trials once recorded spend
reaches the budget.
The runner creates a temporary configuration, workspace, and state directory
per trial. It removes them after analysis.

Cases cover `mcp`, `mcp-bounds`, `fanout`, `edit`, `read`, `job`, `cwd`,
`prompt`, and `nested`. The MCP fixture uses a hyphenated namespace, a nullable
nested field (`lookup`), and `const` plus numeric range constraints (`search`). In `nested`, a child agent forwards text that holds a forged message
envelope, and the model must name the agent that actually sent it.
For comparisons, keep the model, server settings and fixture fixed. Change
only the factor under test. The runner alternates executable order each
round. Use 10 to 20 trials per condition for exploration. Repeat if needed.
Read success counts and Wilson 95% intervals first. Each trial includes
wall time, steps, detected affected steps, and available token counts.
Per-success totals include failed trials. Missing token coverage yields
null. Compare the trial rows for distributions. Model runs are manual.
