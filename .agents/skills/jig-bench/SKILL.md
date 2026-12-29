---
name: jig-bench
description: Run, compare, and add jig's benchmarks, including whole-program and web UI benchmarks and synthetic sessions. Use to measure CPU time, allocations, memory, or startup, or to show that a change is faster or not slower.
---

# jig benchmarks

`mise run bench` runs every benchmark in `bench/` and prints the CPU time and
the allocations of one iteration. It is a release build unless you pass
`-Doptimize` or `--release`.

- `-Dfilter="<text>"` runs some of them.
- `zig build bench -- --json` prints each result as a line of JSON.
- `zig build bench -- --once` runs each benchmark once without timing, for
  Cachegrind.

## Add a benchmark

Each benchmark belongs to a family in `bench.zig`. Write a short, plain
description for a new family. The site shows it above the family's charts.

## Whole program

```sh
zig build -Doptimize=safe -Dfake-model --prefix zig-out/release
zig build bench -- --jig zig-out/release/bin/jig
```

This also runs `bench/program.zig`, which starts a core on the fake model and
measures wall time, CPU time, and peak memory. The fake model is on by default
only in Debug builds.

## Large sessions

```sh
zig build bench -- --write-session STATE CWD MB
```

This writes a synthetic session of about MB megabytes for the project in CWD.
Run jig on it with `XDG_STATE_HOME=STATE`.

## Web UI

- `node bench/web.mjs JIG STATE CWD SESSION` times the replay of a session in
  headless Chromium.
- `node bench/web-power.mjs JIG` measures CPU time and requests while the web
  UI is idle, while an agent works, and while a reply streams. Compare two
  builds with it.

## Records

On Linux, `mise run bench-record` runs the benchmarks under Cachegrind and
writes the counts and the executable size to `zig-out/bench.json`. CI stores a
record for each commit on master, and the site plots them.
