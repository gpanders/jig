# Agent instructions for working on Jig

## Design goals

Always keep the following design goals and principles in mind when evaluating tradeoffs and decisions.

1. Performance and small resource footprint

   Jig should consume as few system resources as possible. Avoid unnecessary memory allocations, optimize CPU bound sections, avoid doing work at runtime when it can be done at compile time.

2. Cross platform

   Use conditional compilation with `comptime` to create generic cross platform interfaces. Use cross platform `std` APIs instead of `std.c` or `std.posix` wherever possible. Any use of platform specific APIs MUST be behind a cross platform interface.

3. Extensible

   Jig has a small core that can be extended with Lua scripts. The core and UI communicate over a channel so that the core can run headless. The core sends UI events to attached UIs and the UI is responsible for rendering.

4. UI agnostic core

   The core assumes an abstract UI. The core must not overfit to the bundled TUI. The only thing the core "knows" about is the protocol. The protocol must work for any UI (this repo includes two reference UIs, a TUI and a web UI, to help keep us honest).

## Behavior

Write tests that test behavior and interfaces. Write tests first based on the requirements or specification, then prove that the test fails before writing the implementation. Test descriptions should use technical, direct, and plain English.

Avoid comments unless it unambiguously improves clarity or reduces confusion. Most code does not need a comment. Comments should never describe or narrate what code is doing, they should exist only to explain "why" when non-obvious. When you DO write comments, keep them BRIEF, FOCUSED, and free of jargon.

Doc comments are comments on public interfaces (functions, APIs, types, etc). Doc comments must describe BEHAVIOR and INTERFACES only, NOT implementation details. Use generic examples (if at all) in doc comments, do not couple doc comments to the implementation.

## Commands

Use `mise`. For example:

```
mise run build
mise run check
```

The web UI in `src/web` is a Svelte and TypeScript app built with Vite. See [Changing the web UI](examples/web/README.md#changing-the-web-ui).

## Lint

- `mise run lint` runs ziglint, the checker in `lint/` (`zig build lint`) and the web UI check. `mise run check` also runs `zig fmt --check`.
- Each check is a file in `lint/` that exports `name`, `Config` and `check`. `lint/main.zig` lists the checks, runs each one and prints the findings. `lint/config.zon` has one section for each check, named by its `name`.
- Check J003 (`lint/imports.zig`) fails when a file in `src/` imports a module that its module may not import. Each module lists the modules and files it may import. `edges` lists the files that have an exception. Tests follow the same rules.
- Check J004 (`lint/comments.zig`) counts the comment lines of each file in `src/`, doc comments included, against its baseline in `lint/comments.zon`. Doc comments in `protocol/` do not count. A file fails when it has more lines than its baseline, and also when it has fewer, so that the baseline only goes down. Lines in the `approved` list do not count.
- `mise run lint-approve` adds new comment lines to the `approved` list in `lint/comments.zon`, which J004 does not count. It approves a line in a file over its baseline only when the line's commit is not pushed and no snapshot in the commit's evolog was made by the `agent` operation user (D-74). Run it before you push a commit with a new comment.
- Check J005 (`lint/words.zig`) fails on human verbs such as `tells`, `gives` and `forget` (D-8, D-9, D-14, D-17) in identifiers and comments in `src/`, and in the prose of `docs/`. Code blocks and code spans in Markdown are not checked. `phrases` lists standard terms that hold such a word, and `allowed` lists a word that one file may use.
- Check J006 (`lint/catches.zig`) fails on `catch |err| switch (err) { else => {} }`, which drops every error (D-3). Propagate the error, or use `catch {}` with a `// ziglint-ignore: Z026` directive.
- Check J007 (`lint/paths.zig`) fails when a code span in `AGENTS.md`, `docs/` or `examples/` names a path that does not exist. Only paths that start with a listed prefix such as `src/` are checked. `allowed` lists a path that belongs to another project.
- Check J008 (`lint/platform.zig`) counts the uses of `std.posix` and `std.c` in each file in `src/`, aliases included, against its baseline in `lint/config.zon` (design goal 2). A file fails when it has more uses than its baseline, and also when it has fewer.

## Testing

- Iterate with `mise run test`. Optionally specify a test filter with `-Dtest-filter="<text>"`.
- Run `mise run test-tsan` before pushing to check for data races and cross-task lifetime bugs under ThreadSanitizer.
- Use `testing.builtJig` in any test that spawns the installed `jig` executable so `build.zig` does not block test compilation on installing `jig`.
- Use `testing.TempDir` (`src/testing.zig`) instead of `std.testing.tmpDir` in tests that spawn `jig` or bind Unix sockets, so paths stay under macOS's 104-byte `sun_path` limit in nested workspaces.
- On Linux, `zig build test -Dsingle-cpu` runs the tests on one CPU. One CPU changes the order in which tasks run and exposes races that more CPUs hide.
- Avoid fixed sleeps in tests. Wait on an `std.Io.Event` or poll the completion condition with a short interval and generous deadline. Make debounce and hold timers injectable so plumbing tests do not wait real wall time, while keeping a short timed test for the timer path.
- Gate async work on synchronization primitives rather than asserting racy completion counts. When testing values copied across lifetime boundaries, free the caller's buffers before use and assert exact values.
- Keep OOM and stress tests small. `std.testing.allocator` records a stack trace on every allocation, so use the smallest memory limit or input size that exercises the behavior.
- Use `src/base/tripwire.zig` (`tripwire.Module`) to inject errors into multi-resource `errdefer` setup paths (fds, processes, maps, `io.concurrent` tasks). Always pair `defer tw.reset();` with `try tw.end(.reset);` in tests so armed points never leak across tests.
- A fuzz test calls `std.testing.fuzz`. Without `--fuzz`, it runs only its corpus and an empty input, so `mise run test` runs it as a unit test. `mise run fuzz` searches for failing inputs until you stop it and opens a web UI. For a bounded run, use `zig build test --fuzz=100K`. A failing input is saved to `.zig-cache/f/crash`.

## Benchmarks

- `mise run bench` runs every benchmark in `bench/`. Run some of them with `-Dfilter="<text>"`.
- A benchmark is a release build unless you pass `-Doptimize` or `--release`. It prints the CPU time of one iteration and what one iteration allocated. The task uses `zig build` because `bs` builds a debug-mode binary.
- `zig build bench -- --write-session STATE CWD MB` writes a synthetic session of about MB megabytes for the project in CWD. Run jig on it with `XDG_STATE_HOME=STATE`.
- `node bench/web.mjs JIG STATE CWD SESSION` times the web UI's replay of a session in headless Chromium.
- Tests that bound memory use `CountingAllocator` (`src/base/CountingAllocator.zig`), as the tests named "holds at most" do.

## Concurrency

- Give shared conversation state one writer. Route updates from other tasks through that owner.
- Do not let the owner block on its own queue or on a task that needs the owner to make progress.
- Complete each accepted request exactly once by ID. Fail pending requests when the connection closes.
- On shutdown, stop accepting new work and cancel pending waits. Keep the tasks that settle those waits running until the callers finish. Join callers before freeing state they can access.
- When passing a pointer to a local stack variable to another task, use a `defer` in the same scope to either join that task (`await`/`cancel`) or acquire and release the mutex the task holds while accessing it. Allocate on the heap with explicit ownership when the task can outlive the scope.
- Build cross-task snapshots and deep copies via an exhaustive `switch` on `std.meta.FieldEnum(T)` instead of copying and patching fields, so new fields require explicit lifetime handling.
- Keep arena-backed caches self-contained: copy borrowed slices into the arena and clear exposed pointers whenever the arena resets.
- Use `Pending` (`src/base/pending.zig`) for ID-keyed cross-task request/reply tables instead of hand-rolling a mutex, map, and event waiter.
- Prefer `std.Io.Event` over sleep-polling, and wake waiters on EOF or early exit. When a wrapper shell starts a background child whose pipe you read, close that descriptor in the wrapper (`exec >&-`) so an early child exit delivers EOF immediately.

## Docs

Ensure docs (`docs/*.md`), Lua type definitions (`src/lua/jig.lua`), and examples are kept up to date with source changes. Reviews should include documentation reviews that check for stale or out of date content as well as violations of writing style rules.

## Zig

- Target Zig 0.17 (see `zig-017` skill).

- Use Zig cross platform APIs and avoid `std.posix` and `std.c`. Use `std.Io`. Use comptime to do computation at compile time when possible.

- Follow Tiger Style (see `tiger-style` skill).

- When holding a pointer or slice into an `ArrayList` or `HashMap` across calls that can mutate the owner, guard it with `lockPointers()` and `defer unlockPointers()`. Use it only on single-owner or mutex-guarded containers, since `SafetyLock` is not atomic.

## Lua API

- Name the functions of jig's Lua API in lowercase without underscores, as Lua's own libraries do: `jig.crypto.randomuuid`, `jig.fs.path.isabsolute`.
- Name events and hooks in snake_case, since they are not specific to Lua: `tool_call`, `before_request`.
- Fields that hold data from the protocol or JSON keep their snake_case: `is_error`, `cache_read`.

## Profiling

On macOS, use the Time Profiler of Instruments to collect samples of a running jig process:

```sh
xcrun xctrace record --template 'Time Profiler' --attach "$(pgrep -n jig)" --output jig.trace --time-limit 30s
scripts/profile.py samples jig.trace
scripts/profile.py callers jig.trace Transcript.places
```

A build with `-Dtrace` also emits signposts: a span for each frame, request, tool call, and Lua call marked with `trace.begin`. The same recording holds them. Run `scripts/profile.py spans jig.trace` to print the count and duration of each span. Add a `trace.begin` span where sampling cannot show the cost, such as a wait or a single slow frame. A build without `-Dtrace` compiles out all trace code.

To profile jig startup, record all processes with `--all-processes` instead of `--attach` and start jig while the recording runs. Set `JIG_PIDS` to the target process IDs shown by `profile.py samples` to exclude other jig processes.

To profile the core at startup, run `scripts/instruments.sh [session-id]`. It launches the core under the recorder with a fifo carrying `attach`, `subscribe`, `replay`, and `stop` requests, then prints the spans and the busiest functions. Run it from the project the session belongs to, or pass `--cwd`.

To compare two builds, run each on the same workload and compare total samples. CPU frequency scales with load, so a faster build can make spans of unchanged code take longer.
