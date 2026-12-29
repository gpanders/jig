---
name: jig-profile
description: Profile a running jig, its startup, or its TUI frames on macOS with Instruments and scripts/profile.py. Use to find the cause of high CPU use, slow frames, or slow startup.
---

# Profile jig on macOS

## Sample a running process

```sh
xcrun xctrace record --template 'Time Profiler' --attach "$(pgrep -n jig)" --output jig.trace --time-limit 30s
scripts/profile.py samples jig.trace
scripts/profile.py callers jig.trace Transcript.places
```

## Spans

A build with `-Dtrace` also records a span for each frame, request, tool call,
hook, and Lua call. The same recording holds them.

- `scripts/profile.py spans jig.trace` prints the count and duration of each
  span.
- `scripts/profile.py frames jig.trace` prints the TUI frames over 8 ms and
  the spans in the worst five.

Add a `trace.begin` span where samples cannot show the cost, such as a wait or
a single slow frame. A build without `-Dtrace` has no trace code.

## Startup

- For all of jig, record with `--all-processes` instead of `--attach`, and
  start jig during the recording. Set `JIG_PIDS` to the process IDs that
  `profile.py samples` prints to leave out other jig processes.
- For the core, run `scripts/instruments.sh [session-id]` from the session's
  project, or pass `--cwd`. It starts the core under the recorder,
  attaches, stops it, and prints the spans and the busiest functions. With a
  session ID, it also replays the session.

## Compare two builds

Run both on the same workload and compare the total samples. The CPU frequency
changes with load, so spans of unchanged code can take longer in a faster
build.
