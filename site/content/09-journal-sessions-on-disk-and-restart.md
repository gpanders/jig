# 9. Journal, sessions on disk and restart

## Journal

A journal is an append-only JSONL file that stores one conversation tree. Line 1 is the header, with the session id and the starting directory. Each later line is a record with an id that counts up from 0 and a parent id. The active conversation is the path from the last record back to the root. Record types are `user`, `event`, `assistant`, `tool_result`, `nested_call`, `selection`, `usage`, `compaction`, `cwd`, `title` and `restart`. `nested_call` keeps a call made inside another tool for replay, and is excluded from model requests.

A new session's file appears with its first record, so an empty session leaves no file. Under `--no-session` the journal lives in memory.

Opening a journal streams it line by line. Replay reads the file directly. [`Journal.readFileIndex`](session/Journal.zig:readFileIndex) scans it once with a fixed buffer into the byte offsets of the active branch. `replay.fromFile` then parses only the records of the page asked for, extended back to a turn boundary so results stay with their calls. A long session is never loaded whole for a replay.

## Sessions on disk

Sessions live under `$XDG_STATE_HOME/jig/sessions`, or `~/.local/state/jig/sessions`. Each project gets a directory named after its real path, with every character other than letters, digits, `_`, `.` and `-` turned into `-`. A long name, or one that another path already holds, ends with 16 hex digits of the path's SHA-256. The directory holds a `path` file, the session journals, `<session id>/agents/<n>.jsonl` for child agents and `<session id>/output/` for kept job output. A lock keeps one process writing to a session. For now, `openDir` also renames an old hashed directory to its readable name.

When a core ends, [`Journal.compressSession`](session/Journal.zig:compressSession) trims and compresses its files. Trim drops provider state that no later request can use: replies off the active branch and those before the last compaction. Each journal and output file is then written as `.gz` next to the plain file, which it replaces. Opening a session reads the plain file first, else inflates the `.gz`. On resume, if the saved directory is gone, jig picks the last recorded cwd, then the current directory, then the nearest parent that exists, and moves the session to that project.

## Restart

`restart` replaces the core process with the binary on disk and keeps the session. At a safe point the core answers `pending = false` and execs at once. A safe point has no run, no manual compaction and no running job. Otherwise the core latches the restart, sends `restart_pending` with the reason, and execs at the next safe point. `force` interrupts live work instead. Before the exec, the core writes the queued root prompts and waiting root events to the journal, then a `restart` record. When that record has `resume` set, the new core continues the interrupted run.

The UI detaches and attaches again on the same connection, and the next attach answer comes from the new core. The TUI restarts too, with `jig attach fd://N`, and reloads its init.lua. A `--no-session` session is lost on restart.

If the core dies during a saved session, the TUI starts a new core and resumes from the journal. An unfinished call gets "result unknown: the core stopped" and does not run again.

**Why it is this way**

- The journal only grows while its core runs. A change appends a record.
- Replays read journal records. A paginated replay reads an offset index and makes no full copy.
- A restart is safe at any time, even mid-run. ctrl+shift+r latches it, it waits for background jobs, and only an explicit force interrupts.
- Restarts go in the journal with a resume flag. There is no `--resume` flag.
- Runtime directories are keyed by session id.
- Session directories have readable names. The rename of old hashed directories goes once Greg has moved his sessions.
- Journal formats may change, with no backward compatibility code yet (Greg).
