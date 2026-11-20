# Agent instructions for working on Jig

## Design goals

Always keep the following design goals and principles in mind when evaluating tradeoffs and decisions.

1. Performance and small resource footprint

   Jig should consume as few system resources as possible. Avoid unnecessary memory allocations, optimize CPU bound sections, avoid doing work at runtime when it can be done at compile time.

2. Cross platform

   Use conditional compilation with `comptime` to create generic cross platform interfaces. Use cross platform `std` APIs instead of `std.c` or `std.posix` wherever possible.

3. Extensible

   Jig has a small core that can be extended with Lua scripts. The core and UI communicate over a channel so that the core can run headless. The core sends UI events to attached UIs and the UI is responsible for rendering.

4. UI agnostic core

   The core assumes an abstract UI. It never assumes a terminal, a layout, a footer or a gutter. Only `src/tui/` knows how the TUI looks and behaves. The core sends content and settings that each UI shows in its own way or ignores.

## Behavior

Write tests that test behavior and interfaces. Write tests first based on the requirements or specification, then prove that the test fails before writing the implementation.

Avoid comments unless it unambiguously improves clarity or reduces confusion. Most code does not need a comment. Comments should never describe or narrate what code is doing, they should exist only to explain "why" when non-obvious. When you DO write comments, keep them BRIEF, FOCUSED, and free of jargon.

Doc comments are comments on public interfaces (functions, APIs, types, etc). Doc comments must describe BEHAVIOR and INTERFACES only, NOT implementation details. Use generic examples (if at all) in doc comments, do not couple doc comments to the implementation.

## Concurrency

- Give shared conversation state one writer. Route updates from other tasks through that owner.
- Do not let the owner block on its own queue or on a task that needs the owner to make progress.
- Complete each accepted request exactly once by ID. Fail pending requests when the connection closes.
- On shutdown, stop accepting new work and cancel pending waits. Keep the tasks that settle those waits running until the callers finish. Join callers before freeing state they can access.

## Docs

Ensure docs and examples are kept up to date with source changes. Reviews should include documentation reviews that check for stale or out of date content, as well as style reviewers that check for verbosity, opportunities for simplification, and correctness of examples.

## Zig

- Use Zig cross platform APIs and avoid `std.posix` and `std.c`. Use `std.Io`. Use comptime to do computation at compile time when possible.

- Keep lines under 100 columns long when possible. Append commas after function arguments or struct fields to have `zig fmt` break up long lines.

- Always use braces for `if` and `while` statements. Expressions (`const x = if (foo) 2 else 4`) may omit braces.

## Lua API

- Name the functions of jig's Lua API in lowercase without underscores, as Lua's own libraries do: `jig.crypto.randomuuid`, `jig.fs.path.isabsolute`.
- Name events and hooks in snake_case, since they are not specific to Lua: `tool_call`, `before_request`.
- Fields that hold data from the protocol or JSON keep their snake_case: `is_error`, `cache_read`.
- Tool names are the user's choice.

## Profiling

On macOS, the Time Profiler of Instruments samples a running jig with no change to the build:

```sh
xcrun xctrace record --template 'Time Profiler' --attach "$(pgrep -n jig)" --output jig.trace --time-limit 30s
scripts/profile.py samples jig.trace
scripts/profile.py callers jig.trace Transcript.places
```

A build with `-Dtrace` also emits signposts: a span for each frame, request, tool call and Lua call, as `trace.begin` marks them in the source. The same recording holds them, and `scripts/profile.py spans jig.trace` gives the count and the durations of each span. Add a span with `trace.begin` where a sample cannot tell the cost, such as a wait or one slow frame. A build without `-Dtrace` has no trace code.

To profile the start of jig, record all processes with `--all-processes` instead of `--attach`, and start jig while the recording runs. Set `JIG_PIDS` to the process IDs of that jig, which `profile.py samples` shows, to leave out other jig processes.

To compare two builds, run each on the same workload and compare the total samples. The clock of the CPU changes with its load, so a faster build can make the spans of code that it did not change take longer.
