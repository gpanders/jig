# 7. Journal, sessions on disk, and restart

A session must outlive its process. The user can quit and resume later, jig can replace itself with a new build, and the machine can lose power. This section explains how the journal makes that possible.

## An append-only tree

Each agent has a journal: a file of JSON lines. Each line is one record, such as a prompt, a reply, a tool result, or a change of model. A record names its parent record, so the records form a tree. The active conversation is the path from the latest record back to the first.

During active turns, jig only appends to a journal. A new write never modifies a record that is already on disk.

The header holds the lowest format version that can read the file. Before jig appends the first record that needs a newer version, it raises the version in the header. An older jig then refuses the file instead of losing data that it cannot read.

Some records are for UIs only. A tool call made inside a `lua` script, or an image shown with the `display` tool, is in the journal so that a UI can replay it. It is never sent to the model.

## A crash loses at most one record

The journal syncs its file after each record. A crash or a power loss can damage only the record that was being written. When jig opens a journal, it removes a damaged last line: one with no newline at its end, or one that contains a NUL byte, which JSON never does.

The figure below runs the real journal on a simulated disk. The disk writes in 16-byte sectors and can lose power after any operation. A write is pending until the next sync, and a crash can lose, tear, or reorder each pending write. After the crash, the disk restarts and jig opens the journal again. Press play to write the four prompts. Pull the plug at any point, and check that every acknowledged prompt survives. The same scenario runs in jig's tests, for every crash point.

<!-- figure journal-crash -->

## Long sessions stay cheap

A session can grow large. jig never reads all of it into memory to show it.

To replay, jig records where each record of the active path starts. While the journal is open, jig keeps this index and extends it, so a later page does not scan the file again. Jig then parses only the page that the client requested. A page always starts at a step boundary, so a tool result is never shown without its call.

A quiescent child agent can release its conversation from memory (section 4). The journal holds it, and jig reads it back when the child receives more work.

After an agent remains quiescent for 5 minutes (and is not cache-warming), jig trims obsolete provider state and compresses its journal to `.jsonl.gz` in place while keeping the exclusive session lock. Replays read the compressed file directly, and the next write inflates it on demand. If a history query or replay is reading the journal, compression waits for another interval. When a core exits, it also compresses spilled output files and any remaining plain journals for cold storage.

## Restart

A restart has two forms. When only the configuration changed, the core reloads `init.lua`, prompts, and skills in place. Running turns and jobs continue. When the `jig` executable or a setting that affects the whole process changed, the core replaces itself with the new executable and continues the session from the journal.

The core replaces itself only at a safe point, where no agent is in the middle of a turn. If agents are busy, the restart waits. Each busy agent pauses at the end of its current step. A background job that can continue from a saved checkpoint, such as a job that waits for a child agent, does not block the restart (section 8). Other jobs must finish first. The user can cancel the waiting restart, or force it and interrupt the work.

Before it replaces itself, the core writes everything that is only in memory to the journals: queued prompts, waiting posts, and the jobs to resume. Each saved job records the tool name, original arguments, and step state under a unique restart id. The new core reads them, resumes the paused agents, and continues saved jobs with the same ids only when that restart id matches the replacement, so quitting and reopening a session does not replay saved jobs. Connected UIs stay connected and attach again to the new core.

## A crash does not repeat a tool call

If the core crashes, the TUI starts a new core on the same journal. A tool call that was running at the crash gets the result "result unknown: the core stopped". jig does not run it again, because the call may already have changed files or run a command, and a second run could repeat that.

The journal is in [Journal.zig](session/Journal.zig). Replay is in [replay.zig](core/replay.zig). [Getting started](/docs/getting-started#sessions-and-restarts) describes where sessions are stored and how to resume them.
