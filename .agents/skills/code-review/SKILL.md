---
name: code-review
description: Review jig commits, change stacks, or subsystems across Tiger Style, complexity, design, and documentation/writing. Use before pushing changes or when reviewing code in jig.
---

# Code review

Review changes to jig across four lenses: Tiger Style, complexity, design, and documentation and writing. Unlike `design-review` (which updates `site/content/` against commits already on `master`), this skill reviews a change or stack of changes directly and classifies which findings can be fixed autonomously and which require human design input.

## Process

1. Identify the exact revision range or files under review (for example `master@origin..@` or a specific commit).
2. Read the commit descriptions, full diff, and surrounding code needed to judge invariants, lifetimes, and interfaces.
3. Evaluate the change through all four lenses below.
4. Separate findings into **Autonomous fixes** and **Requires human approval** using the scope rules below.
5. Apply autonomous fixes only when asked to fix or clean up the stack, then re-run `mise run check` and `mise run test-tsan` for concurrency changes. Never apply changes that require human approval without explicit consent.

## Lens 1: Tiger Style and safety

Load the `tiger-style` skill and check:

- **Correctness, lifetimes, and concurrency**: single-writer ownership for shared conversation state, no blocking the loop on its own queue or on a worker that depends on the loop (no `waitUncancelable` or `stopTimers(null)` on the `Loop` thread), exact cross-task lifetimes (join tasks or copy to heap before stack variables go out of scope), exhaustive `std.meta.FieldEnum` switches for cross-task snapshots and cross-arena copies (never shallow `dst = src.*`), `lockPointers()` around slices held across mutations, `Borrowed(T)` for worker-borrowed state, `Locked(T)` for mutex-protected fields, `RefCounted` / `RetireQueue` for deferred reclamation, and `Pending` instead of hand-rolled request/reply tables.
- **Deferred reclamation and `= undefined`**: every deferred-reclaim type must assert zero active references (`assertUnreferenced()` / `refs == 0`) in `destroy` and poison `self.* = undefined`. Scrutinize every `= undefined` in a diff (especially on structs passed to `errdefer destroy()` or holding refcounts, atomics, or pointers) to verify it cannot be read before initialization.
- **Bounded control flow and resources**: explicit upper bounds on loops, queues, buffers, and allocations. No unbounded recursion. Keep function length within Tiger Style's 70-line target where practical by extracting clear helpers.
- **Assertions**: useful preconditions, invariants, and postconditions split into separate `std.debug.assert` calls. Do not add ceremonial assertions where Zig's type system already enforces the invariant.
- **Error handling and `ziglint-ignore` justifications**: explicit error propagation, clean `errdefer` teardown (checked with `tripwire` for multi-resource setup where appropriate), and no silent error swallowing. Every new `// ziglint-ignore: <CODE>: <reason>` directive must have a specific justification; reject weak justifications (such as `"best effort"`) on invariant-maintaining state transitions.
- **Performance and platform discipline**: avoid unnecessary runtime work and allocations, prefer `comptime` and cross-platform `std` / `std.Io` APIs, keep platform-specific code behind cross-platform interfaces, and mark every Zig/std workaround with `src/base/workaround.zig`.
- **Tests**: behavior-driven tests covering failure modes and boundaries, no fixed wall-time sleeps (use `std.Io.Event`, polling with generous deadlines, or `testing.Sim`), and small inputs for OOM/stress tests. Tests for deferred reclamation must allocate and free real heap generations (`>= 2` generations) and dereference surviving pointers after reclaim (never stack-allocated no-op mocks), and must drive internal state through real entry points rather than mutating fields like `stale` directly.

## Lens 2: Complexity and over-engineering

Hunt for code that can be deleted, inlined, or simplified. Report each finding with its location, one of the below tags, and a suggested replacement.

Tags:

- `delete:` dead code, unused flexibility, backward-compatibility shims in v0, or speculative handling for rare hypothetical cases.
- `stdlib:` hand-rolled logic that Zig's standard library or an existing jig helper already provides. Name the function or type.
- `native:` code duplicating behavior the platform, OS, or dependency already handles.
- `yagni:` abstraction with one implementation, flag or option with one value, or wrapper layer with one caller.
- `shrink:` same behavior in fewer lines with clearer control flow.
- `special-case:` ad hoc branch or bridge shim checking a concrete variant (such as tool kind, built-in vs extension, root vs child, or `details_json.len`) to work around a missing shared primitive or interface. Unify behind one general interface or composable primitive instead.

### Hand-rolled UI

Do this check for every change that touches `src/tui/` or `src/web/`. For each new or changed UI element, name the toolkit widget, native element, or existing component that provides it. Report the element with the `native:` tag when one exists and the change does not use it. Include this list in the review even when it has no findings.

- **TUI**: build elements from `vxfw` widgets (`SplitView`, `ScrollView`, `ScrollBars`, `Button`, `RichText`) and the shared helpers in `src/tui/view/` (`mouse.clickable`, `row.row`). Search the `vxfw` source before you accept a custom widget. Flag:
  - Cells written directly to a `vaxis.Window` (`writeCell`, `print`, `fill`) to draw an element.
  - Hit tests that compare mouse coordinates with stored rectangles or rows.
  - Custom scrolling, scrollbars, separators, resizing, or drag handling.
  - Clickable elements whose widget does not set `mouse_shape` to `.pointer`.
- **Web UI**: use native HTML elements (`button`, `dialog`, `details`, `input`, `select`), CSS, browser APIs, and the existing Svelte components. Flag:
  - A `div` or `span` with a click handler in place of a `button` or a link.
  - Custom focus traps, overlays, disclosure state, scrollbars, or scroll and layout math that an element, CSS, or a browser API provides.
  - A component that duplicates one in `src/web/src/`.
- **Both**: flag colors that do not come from the theme.

Accept a custom element only when the change states which toolkit feature is missing. If the gap is in `vxfw`, propose the addition to `vxfw`.

Reject ad hoc special cases and bridge shims outright. Whenever two code paths handle the same concept (for example native tools vs Lua tools, root vs child agents, or direct calls vs nested calls), identify the shared interface or composable primitive that unifies them. End this section with an estimate of lines removable if findings are applied, or state that there is nothing to cut.

## Lens 3: Design review

Evaluate the design itself, not only the implementation, against `AGENTS.md` and the architecture guide in `site/content/`:

- **General primitives, no special cases**: Reject ad hoc special cases, type-tag workarounds, or bridge shims that paper over missing abstractions (such as branching on native vs Lua tools, root vs child agents, or empty fields instead of sharing one primitive like `CallOutput` or `Locked`). Treat every special case as a design defect and propose the unified interface or composable primitive that removes it.
- **Core design goals**: small resource footprint, cross-platform interfaces, extensibility through Lua, and a UI-agnostic core that depends only on the protocol (works cleanly for TUI, web UI, and headless clients).
- **Protocol and wire format**: minimal, orthogonal requests, responses, and messages. Keep `protocol.version` at 1 while jig is v0. Do not add v0 backward-compatibility paths. Check the generated core and proxy declarations in `src/web/generated/` against their wire formats.
- **Architecture and module boundaries**: check layer rules in `lint/config.zon`, ownership boundaries (`Core`, `Loop`, `Session`, `Jobs`, `extension.Host`, `app/serve`), and parity across the agent tree.
- **Extension and tool interfaces**: check Lua API naming (lowercase without underscores for functions, `snake_case` for events/hooks and protocol/JSON fields), general composable primitives rather than tool-specific flags or opt-ins, and whether new surface area is truly necessary.
- **User-facing model**: prefer one clear user-facing concept over fragmented commands or modes.

## Lens 4: Documentation and writing

Check commit messages, doc comments (`///`, `//!`), docs (`docs/*.md`), architecture guide (`site/content/*.md`), Lua type definitions (`src/lua/jig.lua`), UI labels, and test descriptions:

- **Accuracy and freshness**: flag any stale or missing updates in `docs/`, `site/content/`, `src/lua/jig.lua`, examples, or doc comments. Doc comments must describe behavior and interfaces only, never implementation details or transient context.
- **Inline comments**: no inline `//` comments in changed code (except `// ziglint-ignore`). Remove leftover narrating comments and lower `lint/comments.zon` baselines when counts drop.
- **Writing style**: plain, direct, natural technical English. Flag overly verbose prose, filler words, and AI writing patterns:
  - Anthropomorphic verbs (`say`, `tell`, `hear`, `know`, `forget`, `give`, `sees`, `cares`, `wants`, `thinks`, `remember`).
  - Faux-plain or telegraphic substitutions (replacing standard terms like `determine`, `depend`, `return`, `specify` with vague monosyllables like `says`, `lives`, `sits`, `goes`, `turns`, `answers`, `names`) and stubby nominalizations (`its start`, `a job's end`, `the one before`).
  - Em dashes, semicolons in prose, `not X but Y`, stacked clauses, `<verb> what the <noun> <verbs>`, `What a <noun> <verbs>` doc comments, `<noun> of a <noun>` where a possessive reads cleaner, and historical comparisons (`now`, `no longer`, `used to`) in timeless docs.
  - Commit messages: concise, lead with the point and state why, never open with "This commit" or "This change", ideally within 72 characters on the subject line.

## Scope: autonomous fixes vs human approval

Classify every finding into one of two buckets.

### Autonomous fixes (safe to apply without asking)

- Unambiguous bugs, race conditions, memory leaks, missing error handling, or missing test coverage.
- Local refactoring, simplifications, dead-code removal, and Tiger Style cleanups that do not alter public interfaces.
- Documentation updates, doc-comment fixes, writing-style edits, inline-comment removals, and `lint/comments.zon` baseline reductions.
- Internal helper naming and commit-message polish.

### Requires human approval (report and wait for a decision)

- Protocol changes (new or altered requests, responses, messages, error codes, or semantics).
- User-facing behavior changes, CLI flags, keybindings, or UI workflow changes.
- Extension or Lua API changes (new functions, hooks, options, tool schemas, or breaking changes to extension contracts).
- Architecture or cross-module interface changes (changing ownership boundaries, adding a new subsystem, or choosing between competing designs with meaningful tradeoffs).
- Removing or substantially redesigning an existing feature or public contract.

## Output format

1. **Verdict**: short summary of the change quality and readiness.
2. **Requires human approval**: numbered list of design, protocol, API, or architecture findings with concrete options and a recommendation for each.
3. **Autonomous fixes**: numbered list grouped by lens (Tiger Style, Complexity, Documentation/Writing), noting exact `file:line` locations and whether each fix was applied or proposed.
4. **Verification**: commands run (`mise run check`, `mise run test-tsan`, live driver/TUI checks) and their status.
