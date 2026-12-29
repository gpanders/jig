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

Do not add inline comments (`//`). Remove the inline comments in code you change. Keep `// ziglint-ignore` and `// lint-ignore` directives (each requires a reason after `--`).

Avoid `.?` and `orelse unreachable` outside tests; handle null explicitly or justify the invariant with `// lint-ignore: J011 -- <reason>`.

Doc comments (`///`) and module comments (`//!`) are allowed. Keep them brief, plain and literal, and never narrate the code. Doc comments are comments on public interfaces (functions, APIs, types, etc). Doc comments must describe BEHAVIOR and INTERFACES only, NOT implementation details. Use generic examples (if at all) in doc comments, do not couple doc comments to the implementation.

## Commands

Use `mise`. For example:

```
mise run build
mise run check
```

The web UI in `src/web` is a Svelte and TypeScript app built with Vite. See [Changing the web UI](examples/web/README.md#changing-the-web-ui).

## Lint

`zig build` runs `ziglint` and the checks in `lint/` automatically. Run `mise run lint` before you commit to run `zig build lint` plus the web UI and site checks. Each finding reports what is wrong. Run `mise run lint-fix` to apply `ziglint`'s automatic fixes and report the remaining findings. `mise run check` also runs the tests and `zig fmt --check`.

## Testing

- Iterate with `mise run test`. Optionally specify a test filter with `-Dtest-filter="<text>"`.
- Run `mise run test-tsan` before pushing to check for data races and cross-task lifetime bugs under ThreadSanitizer.
- Use `testing.builtJig` in any test that spawns the installed `jig` executable so `build.zig` does not block test compilation on installing `jig`.
- Use `testing.TempDir` (`src/testing.zig`) instead of `std.testing.tmpDir` in tests that spawn `jig` or bind Unix sockets, so paths stay under macOS's 104-byte `sun_path` limit in nested workspaces.
- `mise run evidence [FILTER]` writes `zig-out/evidence/<change>.md` for the working-copy change. It holds the lint and test results, ThreadSanitizer when the diff changes Zig code in `src`, and the benchmarks of the parent and the change. FILTER runs only the benchmarks whose names contain it.
- On Linux, `zig build test -Dsingle-cpu` runs the tests on one CPU. One CPU changes the order in which tasks run and exposes races that more CPUs hide.
- A test binary run without `--listen`, as `-Dsingle-cpu` runs it, prints the 10 slowest tests and the total. `JIG_TEST_SLOW_S=N` lists each test that takes more than N seconds. `JIG_TEST_BUDGET_S=N` fails the run when the total is more than N seconds.
- Avoid fixed sleeps in tests. Wait on an `std.Io.Event` or poll the completion condition with a short interval and generous deadline. To test a timer, run the code on `testing.Sim` so the test does not wait real wall time and can check when the timer fired. Keep one short real-time test for each timer path.
- Gate async work on synchronization primitives rather than asserting racy completion counts. When testing values copied across lifetime boundaries, free the caller's buffers before use and assert exact values.
- Keep OOM and stress tests small. `std.testing.allocator` records a stack trace on every allocation, so use the smallest memory limit or input size that exercises the behavior.
- Use `src/base/tripwire.zig` (`tripwire.Module`) to inject errors into multi-resource `errdefer` setup paths (fds, processes, maps, `io.concurrent` tasks). Always pair `defer tw.reset();` with `try tw.end(.reset);` in tests so armed points never leak across tests.
- Use Marionette (`@import("marionette")`, tests only) to run code on a simulated `std.Io`: virtual time, and a disk and network that can crash, tear or reorder writes, drop packets and fail operations. Each run is reproducible from its seed. `src/session/crash_test.zig` loses power after each disk operation in turn. Create a world with `std.heap.smp_allocator`, since `std.testing.allocator` makes it many times slower. Keep `std.testing.allocator` for the code under test. `testing.Sim` (`src/testing/Sim.zig`) creates such a world. Loop over `Sim.seeds()` to run a test body once for each seed. Pass `-Dsim-seeds=N` to run N seeds and `-Dsim-seed=S` to start at seed S, for example to repeat the seed that a failure prints.
- Pass the `Io` to each test helper as a parameter or a field. Use `std.testing.io` only in the body of a test, so that the test can pass the `Io` of a `testing.Sim` instead. `mise run lint` reports other uses.
- To check a change in a running core, use the `jig-driver` skill (`zig build driver`).
- Test each parser of outside input with `testing.growth.expectLinear`, which repeats pairs of short tokens. Fuzzing rarely finds inputs that nest deeply or cost too much.
- A fuzz test calls `std.testing.fuzz`. Without `--fuzz`, it runs only its corpus and an empty input, so `mise run test` runs it as a unit test. `mise run fuzz` searches for failing inputs until you stop it and opens a web UI. For a bounded run, use `zig build test --fuzz=100K -Dfuzz`. With `--fuzz` and without `-Dfuzz`, jig's code is not instrumented and fuzzing stops without running targets. A failing input is saved to `.zig-cache/f/crash`.

## Benchmarks

- `mise run bench` runs every benchmark in `bench/`. Run some of them with `-Dfilter="<text>"`.
- A benchmark is a release build unless you pass `-Doptimize` or `--release`. It prints the CPU time of one iteration and what one iteration allocated.
- Each benchmark belongs to a family in `bench.zig`. Add a short, plain description for each new family. The site shows it above the family's charts.
- `zig build bench -- --jig PATH` also runs the program benchmarks (`bench/program.zig`) on the `jig` executable at PATH. They start a core on the fake model and measure wall time, CPU time and peak memory. Build the executable with `zig build -Doptimize=safe -Dfake-model --prefix zig-out/release`. The `fake-model` option is on by default only in Debug builds.
- `zig build bench -- --json` prints each result as a line of JSON. `--once` runs each benchmark once without timing, for Cachegrind. On Linux, `mise run bench-record` builds a safe release `jig` executable, runs each benchmark and program benchmark under Cachegrind, and writes the counts and executable size as a JSON record to `zig-out/bench.json`. The site's benchmarks page plots these records. CI stores a record for each commit on master.
- `zig build bench -- --write-session STATE CWD MB` writes a synthetic session of about MB megabytes for the project in CWD. Run jig on it with `XDG_STATE_HOME=STATE`.
- `node bench/web.mjs JIG STATE CWD SESSION` times the web UI's replay of a session in headless Chromium.
- `node bench/web-power.mjs JIG` measures the CPU time and the requests of the web UI while it is idle, while an agent works, and while a reply streams. Compare two builds with it.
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
- Wrap mutex-guarded state (and condition waits) in `Locked(T)` (`src/base/locked.zig`) instead of bare `std.Io.Mutex` and `std.Io.Condition`. Do not use `Locked(void)` for in-memory state; put protected fields inside `Locked(T)` (often a local `State` struct). Use `Locked(void)` only to serialize external I/O operations with no single struct to wrap, and justify it with `// lint-ignore: J012 -- <reason>`. Pair every `lock`, `lockCancelable`, or `tryLock` with an immediate `defer guard.unlock(io);`, scoping the critical section in a block (`{ ... }` or `blk: { ... break :blk value; }`) when it does not span the whole function.
- Prefer `std.Io.Event` over sleep-polling, and wake waiters on EOF or early exit. When a wrapper shell starts a background child whose pipe you read, close that descriptor in the wrapper (`exec >&-`) so an early child exit delivers EOF immediately.

## Docs

Ensure docs (`docs/*.md`, `site/content/*.md`), Lua type definitions (`src/lua/jig.lua`), and examples are kept up to date with source changes. Reviews should include documentation reviews that check for stale or out of date content as well as violations of writing style rules.

## Writing

- Use natural, idiomatic technical English. Avoid faux-plain or telegraphic phrasing.
- Do not replace standard technical terms (`determine`, `depend`, `become`, `return`, `specify`, `remove`, `request`) with vague everyday monosyllables (`says`, `lives`, `sits`, `goes`, `turns`, `answers`, `names`).
- Do not compress clauses into stubby nominalizations (`"its start"`, `"a job's end"`, `"the one before"`, `"the page asked for"`). Write "A core's lifetime depends on how it was started", not "A core lives as long as its start says".
- Avoid anthropomorphic verbs in code comments and docs (`say`, `tell`, `hear`, `know`, `forget`, `give`, `sees`, `cares`, `wants`, `thinks`, `remember`). `mise run lint` enforces these across `src/`, `docs/`, and `site/content/`.

## Zig

- Target Zig 0.17 (see `zig-017` skill).

- Use Zig cross platform APIs and avoid `std.posix` and `std.c`. Use `std.Io`. Use comptime to do computation at compile time when possible.

- Follow Tiger Style (see `tiger-style` skill).

- Give each workaround for a Zig bug or a gap in std a `workaround.removeWhen` check (`src/base/workaround.zig`) if a comptime test can detect the fix. Otherwise give it a `workaround.recheckAfter` check.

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

A build with `-Dtrace` also emits signposts: a span for each frame, request, tool call, hook, and Lua call marked with `trace.begin`. The same recording holds them. Run `scripts/profile.py spans jig.trace` to print the count and duration of each span. Run `scripts/profile.py frames jig.trace` to print the TUI frames over 8 ms and the spans in the worst five. Add a `trace.begin` span where sampling cannot show the cost, such as a wait or a single slow frame. A build without `-Dtrace` compiles out all trace code.

To profile jig startup, record all processes with `--all-processes` instead of `--attach` and start jig while the recording runs. Set `JIG_PIDS` to the target process IDs shown by `profile.py samples` to exclude other jig processes.

To profile the core at startup, run `scripts/instruments.sh [session-id]`. It launches the core under the recorder with a fifo carrying `attach`, `subscribe`, `replay`, and `stop` requests, then prints the spans and the busiest functions. Run it from the project the session belongs to, or pass `--cwd`.

To compare two builds, run each on the same workload and compare total samples. CPU frequency scales with load, so a faster build can make spans of unchanged code take longer.
