---
name: jig-tests
description: Run and write jig's simulated, fuzz, growth, single-CPU, and fault-injection tests. Use to repeat a failure from a printed seed, hunt for a race, fuzz a parser, find slow tests, or collect the test and benchmark evidence for a change.
---

# jig tests

## Simulated tests

`testing.Sim` (`src/testing/Sim.zig`) runs code on a simulated `std.Io` from
Marionette. It has virtual time, and a disk and a network that can crash,
tear or reorder writes, drop packets, and fail operations. A run is
reproducible from its seed.

- Loop over `Sim.seeds()` to run a test body once for each seed.
- `-Dsim-seeds=N` runs N seeds. `-Dsim-seed=S` starts at seed S, for example
  to repeat the seed that a failure printed.
- Create a world with `std.heap.smp_allocator`, as `Sim` does.
  `std.testing.allocator` makes it many times slower. Keep
  `std.testing.allocator` for the code under test.
- `src/session/crash_test.zig` loses power after each disk operation in turn.
  It creates a Marionette world directly to set the size of a disk sector.

## Fuzz tests

A fuzz test calls `std.testing.fuzz`. `mise run test` runs only its corpus
and an empty input.

- `mise run fuzz` searches for failing inputs until you stop it, and opens a
  web UI.
- `zig build test --fuzz=100K -Dfuzz` is a bounded run. With `--fuzz`
  and without `-Dfuzz`, jig's code is not instrumented and fuzzing stops
  without running targets.
- A failing input is saved to `.zig-cache/f/crash`.

Fuzzing rarely finds inputs that nest deeply or cost too much. Test each
parser of outside input with `testing.growth.expectLinear` too. It repeats
pairs of short tokens.

## Races

- `mise run test-tsan` runs the tests under ThreadSanitizer.
- On Linux, `zig build test -Dsingle-cpu` runs the tests on one CPU. The
  tasks run in a different order, which exposes races that more CPUs hide.

## Slow tests

A test binary that runs without `--listen`, as with `-Dsingle-cpu`, prints the
10 slowest tests and the total.

- `JIG_TEST_SLOW_S=N` lists each test that takes more than N seconds.
- `JIG_TEST_BUDGET_S=N` fails the run when the total is more than N seconds.

`std.testing.allocator` records a stack trace on every allocation, so large
inputs make a test slow.

## Fault injection

`src/base/tripwire.zig` injects errors between the steps of a function that
sets up several resources, such as fds, processes, maps, and tasks. Pair
`defer tw.reset();` with `try tw.end(.reset);` in each test.

## Test environment

- `testing.builtJig` lets the tests compile before `jig` is installed.
- `testing.TempDir` keeps socket paths under the 104-byte limit of macOS.

## Evidence for a change

`mise run evidence [FILTER]` writes `zig-out/evidence/<change>.md` for the
working-copy change. It holds the lint and test results, the ThreadSanitizer
results when the diff changes Zig code in `src`, and the benchmarks of the
parent and the change. FILTER runs only the benchmarks whose names contain it.
