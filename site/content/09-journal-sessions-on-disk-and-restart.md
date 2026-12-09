# 9. Journal, sessions on disk, and restart

## Journal

A journal is an append-only JSONL file storing a conversation tree. Line 1 is the header containing the session id and starting directory. Each subsequent line is a record with an incrementing integer id (starting at 0) and a parent id. The active conversation is the path from the latest record back to the root. Record types are `user`, `event`, `assistant`, `tool_result`, `nested_call`, `display`, `selection`, `usage`, `compaction`, `cwd`, `title`, and `restart`. `nested_call` persists a tool call invoked inside another tool for UI replay while excluding it from model requests. `display` persists user-facing visual parts for UI replay while excluding them from model requests.

The journal syncs its file after each record, and syncs the directories when it creates a file. A power loss or system crash then damages at most the record being written. Opening a journal cuts a damaged last line: one that ends without a newline, or one that holds a NUL byte, which JSON never does.

The figure below runs the real journal on a simulated disk. The disk writes in 16-byte sectors and can lose power after any operation. A write is pending until the next sync, and a crash can lose, tear or reorder each pending write. After the crash, the disk restarts and jig opens the journal again. Press play to write the four prompts. Pull the plug at any point, and check that every acknowledged prompt survives. The same scenario runs in jig's tests, for every crash point.

<!-- figure journal-crash -->

A new session creates its journal file on its first record, so an empty session writes nothing to disk. Under `--no-session`, the journal stays strictly in memory.

Opening a journal streams it line by line. Replay reads the file directly. [`Journal.readFileIndex`](session/Journal.zig:readFileIndex) scans the file once with a fixed buffer to build byte offsets for the active branch. `replay.fromFile` parses only the requested page and expands backward to a turn boundary so tool results stay paired with their calls. It also clamps each page to a 4 MiB byte budget while keeping at least the final turn. Long sessions are never loaded completely into memory for replay.

## Sessions on disk

Sessions are stored under `$XDG_STATE_HOME/jig/sessions` (defaulting to `~/.local/state/jig/sessions`). Each project gets a directory named from its canonical path, replacing characters outside letters, digits, `_`, `.`, and `-` with `-`. Long names, or names colliding with another path, append 16 hex digits of the path's SHA-256 hash. Each project directory holds a `path` file, session journals, `<session id>/agents/<n>.jsonl` for child agents, `<session id>/output/` for retained job output, and `<session id>/artifacts/` for files saved by the `display` tool and cached conversions from `jig.converter`. A file lock prevents concurrent writers from corrupting a session.

When a core exits, [`Journal.compressSession`](session/Journal.zig:compressSession) trims and compresses its files. Trimming removes provider state that future requests cannot reuse (replies off the active branch or before the latest compaction). Each journal, output file, and non-image artifact is compressed into a `.gz` file replacing the uncompressed file. Already-compressed raster images stay uncompressed. Opening a session reads the plain file first, falling back to inflating `.gz`. On resume, if the saved directory does not exist, jig falls back to the last recorded working directory, then the current directory, then the nearest existing parent, and moves the session to that project directory.

## Restart

`restart` reloads configuration, extensions, prompts, skills, and UI options in place when the `jig` executable on disk and process-level settings (`sandbox`, `mcp`, `providers`, `auth`) have not changed, sending refreshed `ui_options` without interrupting active turns or background jobs (`outcome = .reloaded`). When the executable or a process-level setting changed, or when `mode = .force`, `restart` replaces the core process with the binary on disk while preserving the session. At a safe point (no active run, no manual compaction, no non-tracker background job), the core responds with `outcome = .restarting` and execs immediately. Otherwise it latches the restart (`outcome = .pending`), broadcasts `restart_pending` (`state = .waiting` or `.forcing`, with `reason`), pauses active agents at turn boundaries, yields waiting background jobs at safe points once non-yieldable jobs clear, and execs at the next safe point. A latched restart can be cancelled with `mode = .cancel` before exec begins (`outcome = .cancelled`). Setting `mode = .force` interrupts active work instead. Before exec, the core flushes queued prompts and waiting events to each agent's journal, followed by a `restart` record (carrying `resume` and active child tracking jobs). When that record sets `resume`, the new core continues the paused runs.

Connected UIs detach and reattach over the same connection, receiving the next attach response from the new core. The TUI restarts via `jig attach fd://N` and reloads its `init.lua`. `--no-session` sessions do not survive a restart.

If the core crashes during a saved session, the TUI spawns a replacement core and resumes from the journal. Any interrupted tool call receives `"result unknown: the core stopped"` and is not re-executed.

**Why it is this way**

- Appending records keeps journal writes simple and crash-safe while the core runs.
- A sync after each record limits the loss from a power loss to one record. A turn writes few records, so the cost is small.
- Offset-indexed replay avoids loading full session histories into memory.
- Restarts stay safe at any point: `ctrl+shift+r` latches and waits for background jobs, while only explicit `force` interrupts active work.
- Restart state is stored in the journal with a `resume` flag rather than a `--resume` CLI flag.
- Runtime directories are keyed by session id.
- Project directories have readable names.
- Journal formats may evolve without backward-compatibility shims while jig is in v0.
