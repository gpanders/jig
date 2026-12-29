# Agent instructions for working on Jig

## Design goals

Weigh every tradeoff against these goals.

1. **Small resource footprint.** Avoid unnecessary allocations, optimize CPU-bound code, and do work at compile time when possible.
2. **Cross platform.** Use `std.Io` and other cross-platform `std` APIs instead of `std.posix` and `std.c`. Put platform-specific code behind a cross-platform interface, with conditional compilation at `comptime`.
3. **Extensible.** Keep the core small and extensible with Lua. The core must run headless. It sends events to the attached UIs, which render them.
4. **UI-agnostic core.** The core depends only on the protocol, and the protocol must work for any UI. The TUI and the web UI are two reference clients.

## Workflow

- Run tasks with `mise`: `build`, `test`, `lint`, and `check`, which runs all checks. Run some of the tests with `mise run test -Dtest-filter="<text>"`.
- Run `mise run lint` before you commit. `mise run lint-fix` applies automatic fixes.
- Run `mise run test-tsan` before you push.
- Check changes to the core, the protocol, or a tool in a running core with the `jig-driver` skill.
- Update the docs (`docs/*.md`, `site/content/*.md`), the Lua types (`src/lua/jig.lua`), and the examples in the same change as the code. Review them for stale content and for the rules in [Writing](#writing).
- Use the `jig-tests` skill for simulated, fuzz, and single-CPU tests, `jig-bench` for benchmarks, and `jig-profile` for profiles.
- To change the web UI, see [Changing the web UI](examples/web/README.md#changing-the-web-ui).

## Tests

- Test behavior and interfaces. Write the test first and show that it fails without the change. Describe the behavior in plain technical English.
- Do not use fixed sleeps. Wait on an `std.Io.Event`, or poll with a short interval and a generous deadline.
- Test timers on `testing.Sim`, and keep one short real-time test for each timer path. Test crashes in a Marionette world.
- Pass the `Io` to test helpers. Use `std.testing.io` only in the body of a test.
- Synchronize async work instead of asserting counts that depend on timing.
- To test values that are copied across a lifetime boundary, free the caller's buffers first, then assert exact values.
- Use the smallest input or memory limit that exercises the behavior in OOM and stress tests.
- Bound memory with `CountingAllocator`.
- Cover `errdefer` paths that release several resources with `tripwire.Module`.
- Test each parser of outside input with `testing.growth.expectLinear`.
- In tests that spawn the installed `jig`, use `testing.builtJig`. In tests that spawn `jig` or bind Unix sockets, use `testing.TempDir`.

## Zig

- Target Zig 0.17 (`zig-017` skill) and follow Tiger Style (`tiger-style` skill).
- Do not add inline comments (`//`), and remove them from code you change. Keep `// ziglint-ignore` and `// lint-ignore` directives, with a reason after `--`.
- Use doc comments (`///`) only for public interfaces. Module comments (`//!`) are allowed. Describe behavior briefly and literally. Leave out implementation details and particular callers, and keep examples generic.
- Outside tests, handle null explicitly instead of using `.?` or `orelse unreachable`.
- Give each workaround for a Zig bug or a gap in std a `workaround.removeWhen` check, or `workaround.recheckAfter` if no comptime test can detect the fix.
- Guard a pointer or slice into an `ArrayList` or `HashMap` with `lockPointers()` and `defer unlockPointers()` while other calls can change the container. The container must have a single owner or a mutex.

## Concurrency

- Give shared conversation state one writer, and route updates from other tasks through it. The writer must not block on its own queue or on a task that needs it.
- Complete each accepted request exactly once, by ID. Fail pending requests when the connection closes. Use `Pending` for these tables.
- On shutdown, refuse new work and cancel pending waits. Keep the tasks that settle those waits running until the callers finish, and join the callers before you free state that they can access.
- When another task has a pointer to a local variable, use a `defer` in the same scope to join the task (`await` or `cancel`), or to acquire and release the mutex that the task holds while it uses the pointer. If the task can outlive the scope, allocate on the heap with an explicit owner.
- Build snapshots and deep copies for other tasks with an exhaustive `switch` on `std.meta.FieldEnum(T)`. Do not copy the struct and patch its fields. The lifetime of each new field must be handled explicitly.
- Keep caches in an arena self-contained: copy borrowed slices into the arena, and clear exposed pointers when it resets.
- Keep shared state inside `Locked(T)`, not next to a bare mutex or a `Locked(void)`. Follow each lock with `defer guard.unlock(io);` in the smallest scope that works.
- Wait on an `std.Io.Event` instead of polling with sleeps. Wake waiters on EOF and early exit. If a wrapper shell starts a background child whose pipe you read, close the pipe in the wrapper with `exec >&-`.

## Lua API

- Name functions in lowercase without underscores: `jig.crypto.randomuuid`.
- Name events and hooks in snake_case: `tool_call`. Fields that hold protocol or JSON data keep their snake_case names: `is_error`.

## Writing

- Use natural, idiomatic technical English. Avoid faux-plain or telegraphic phrasing.
- Use standard technical terms (`determine`, `depend`, `become`, `return`, `specify`, `remove`, `request`), not vague short words (`says`, `lives`, `sits`, `goes`, `turns`, `answers`, `names`).
- Do not compress clauses into noun phrases such as "its start" or "the one before". Write "A core's lifetime depends on how it was started", not "A core lives as long as its start says".
- Do not use anthropomorphic verbs in comments and docs (`say`, `tell`, `hear`, `know`, `forget`, `give`, `sees`, `cares`, `wants`, `thinks`, `remember`).
