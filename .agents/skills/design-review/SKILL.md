---
name: design-review
description: Review recent changes to jig against its design and keep the architecture guide in site/content true to the code. Use for the daily design review, or after a change to code that the guide describes.
---

# Design review

The architecture guide is the Markdown pages in `site/content/`. The site
in `site/` serves them at jig.gpanders.com/docs/architecture. The guide
describes how jig works on master. A design review keeps the guide
correct and finds design problems in new code.

## Steps

1. Find the commits to review. The last review is the newest commit on
   master that changed `site/content`:

   ```sh
   jj log -r 'latest(::master@origin & files("site/content"))'
   jj log -r '<that commit>..master@origin'
   ```

   Stop when there are no new commits.

2. Read each commit's description and diff.
3. Read the pages that describe the changed code. Correct each statement
   that is false. Add new behavior to the section that describes that
   part of jig.
4. Look for design problems in the new code. Examples: a broken design
   rule from section 1, an import that the layer table does not allow,
   a doc comment that does not match its code, two code paths for root
   and child agents. Report each problem to the person who asked for the
   review. Do not write problems on the pages. Do not change code under
   `src/`.
5. Check the pages against the writing rules below. Correct each
   sentence you changed, and each sentence near it that breaks a rule.
6. Run the checks:

   ```sh
   mise run lint
   mise run test-site
   mise run review-facts && pnpm --dir site run build
   ```

   The build fails when a code reference or a section reference does not
   resolve. Correct the page, not the reference rules.

7. Commit the page changes as one change, "Update the architecture
   guide", with a body that lists the pages that changed.

## Pages

- `index.md` is the introduction. Each section is `NN-slug.md`. Its
  first line is `# N. Title`. Its address is `/docs/architecture/slug`.
- A section ends with a list under `**Why it is this way**`. Each item
  gives the reason for one design choice.
- `<!-- module-map -->` shows the interactive module map at that place.

## References

- A code span with a Zig path under `src/` links to the file:
  `` `core/Loop.zig` ``. Write the full path, never only the file name.
- A link to a symbol keeps its text and links to the line that declares
  it: `` [`Loop.startChild`](core/Loop.zig:startChild) ``. When a name
  is declared more than once in a file, name its container:
  `core/core.zig:Doorbell.select`. A symbol is a function, a constant or
  a variable. A struct field is not a symbol. Write a field as a plain
  code span.
- "section 9" links to that section.

## Content

- Describe the code on master as it is. Do not describe history, earlier
  versions, plans, work in progress or open tasks.
- Do not put findings, review notes, task lists, or decision and task
  names or IDs on the pages. Do not mention or link to task
  trackers or planning tools.
- Describe jig's design only. Do not describe lint rules, code style,
  comment rules or project tooling.
- Do not name people. Write "a maintainer" where a person approves
  something.
- Say "agent". Never say "subagent". Where behavior depends on the
  relation, say "child agent" and "parent agent".
- Name enum and union variants with their type: `Run.Command.check`,
  not `.check`.

## Writing rules

Follow the Writing section in `AGENTS.md`. Write natural technical
English with standard technical terms. `mise run lint` checks the word
list on the pages. Also apply these rules:

- Describe the code as it is. Do not use words that compare it with an
  earlier state, such as "no longer", "now" or "used to".
- Do not use em dashes or semicolons in prose.
- Keep facts, conditions, scope, code, commands and identifiers exact.
- Give a reason under **Why it is this way** only when the code, its doc
  comments or a recorded decision supports it.
