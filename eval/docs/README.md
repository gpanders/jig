# Documentation

Measure how well an agent builds on Jig when it has the installed documentation
and no source code. Run from the repository root.

```sh
mise exec -- zig build -Dfake-model --release=safe --prefix zig-out/release
mise run eval docs trial --budget=1.00 zig-out/release/bin/jig
mise run eval docs trial --budget=0.50 --task=hook --trials=5 zig-out/release/bin/jig
mise run eval docs review --budget=0.20 zig-out/docs-trials/1797909773421 zig-out/release/bin/jig
mise run eval docs report zig-out/docs-trials/1797909773421
```

The checks use the fake model, so the executable needs `-Dfake-model`. The agent
reads the documentation in `share/jig` of the same installation.

## Tasks

| Task | The agent writes |
| --- | --- |
| `hook` | An extension that allows one shell command per run |
| `client` | A Python client that prints the replies of a run |
| `tool` | A tool that validates its argument |
| `post` | An extension that reports a file change without starting a run |
| `dialog` | A Python client that answers a dialog |

Each directory in `tasks` holds the prompt (`task.md`), a good solution, and one
or more bad ones. Files in `given` are copied to the agent's working directory.
To add a task, add its directory, a value of `Task` in `check.zig`, and a check.
`zig build test-eval` runs each check on its good and bad solutions. A check must
test behavior, not the text of a solution.

## Trials

Trials need macOS and run one at a time. `--task` selects one task. The default
is every task. `--trials` sets the trials per task (default: 3). `--model`
selects any model that Jig can use. `--providers=FILE` loads a Lua file with
custom providers first.

`--budget` is the limit in dollars for the whole command. The runner reads the
cost of a running trial every two seconds and stops the trial at the limit. The
cost is known only when a request ends, so the last request can exceed the limit.
The pass rate leaves out trials that the runner stopped. The runner also stops when a model has no
known price. The `fake` model is free and tests only the runner. A command needs
no budget when `--model` and `--reviewer` are both `fake`.

The agent can run `jig` and `jig session`. The sandbox blocks your home
directory, credentials, the files of the agent's own core, and signals to other
processes. It does not block the network. `curl`, `wget`, and `git` are denied,
but another program can still connect. Review the journal of a surprising result.

A trial's core uses your state directory for credentials. The runner then moves
the session's files to `zig-out/docs-trials`, with the agent's files and
`result.json`.

## Review

After each trial, a second model reads the transcript. `--reviewer` selects it.
Its cost counts toward `--budget`. The review never changes whether a trial
passed. `review.md` holds its instructions. It answers these questions:

- `found`: did the agent find the documentation without detours?
- `one_reading`: was one reading of each page enough?
- `first_version`: did the first complete version behave correctly?
- `tested`: did the agent test its work?
- `tests_passed`: did the first test pass?

It also lists the agent's wrong guesses about Jig and what cost the most time.
Each answer cites turns. The runner rejects a review that cites no turn or a turn
that does not exist, and records the reason in `failure` of `review.json`. The
runner cannot check whether a cited turn supports the answer, so read the turn
before you act on a review.

`review` replaces the reviews of saved trials, for example to compare reviewers.

## Report

The report has one line per trial and one line per task. Read `review` first. In
a task's line, `problems` counts the reviews that answered no to each question,
and the wrong guesses. `friction` counts events in the agent's commands:

- `repeated_reads`: documentation pages that the agent opened again, also to read
  another part
- `searches` and `empty_searches`: searches in the documentation, and those
  without a match
- `errors`: failed calls and commands with a nonzero exit code
- `inspections`: attempts to read the `jig` binary, which suggest that the
  documentation lacks a detail

These counts come from command text and are estimates. Success shows only that a task is possible. A wrong guess about a name
shows where the API or the documentation differs from what a model expects.

A check runs five times, because the order of concurrent hooks varies. Compare
runs with the same model and task. Three trials cannot show a change in the
success rate. Check the Wilson 95% interval before you compare rates.
