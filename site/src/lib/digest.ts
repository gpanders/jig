import { repo } from "./links.ts";
import type { Facts } from "./map.ts";

/** A commit on master. */
export type Commit = { id: string; date: string; subject: string; body: string };

export type Pair = { from: string; to: string };

export type FactsDiff = {
  links: { added: Pair[]; removed: Pair[] };
  layers: { name: string; added: string[]; removed: string[] }[];
  exceptions: { added: Pair[]; removed: Pair[] };
  files: { added: string[]; removed: string[] };
  modules: { name: string; lines: [number, number]; tests: [number, number] }[];
};

/** A stored daily digest. */
export type Digest = {
  date: string;
  from: string | undefined;
  to: string;
  commits: Commit[];
  summary: string;
};

/** One digest in the list of digests. */
export type IndexEntry = { date: string; commits: number; subject: string };

/** The state that the next digest starts from. */
export type Last = { commit: string; facts: Facts };

export const system = [
  "You summarize one day of changes to jig as a set of release notes, a coding agent harness written in Zig.",
  "Write for a maintainer who did not read the commits.",
  "Start with an executive summary in plain prose, of at most three sentences and 60 words, that names the most important changes. Do not put a label or a heading in front of it.",
  `Then use these sections, and leave out a section that has no items:

## Breaking Changes

User-facing breaking changes, e.g. changes to the extension API, protocol, journal format, etc.

## Features

New features or capabilities.

## Fixes

Bug fixes.

## Testing and Verification

Improvements or changes to testing and verification processes.

## Documentation

Significant changes to documentation.

## Misc

Anything else.
`,
  "Each section is a list with one bullet for each item, and each bullet is one sentence of at most 30 words. Group the commits that make one change into one bullet.",
  `End each bullet with a link to the commit that made the change, in this form: ([1a2b3c4d](${repo}/commit/1a2b3c4d)). The id is the one printed before the commit subject in the input. Use it in both the link text and the URL.`,
  "State only what the commits and the structure changes show. Do not mention structure changes when there are none.",
  "Do not use em dashes.",
].join("\n");

/** Returns the commits newer than `last`, newest first. Without `last` in the list, returns the newest `limit` commits. */
export function newCommits(commits: Commit[], last: string | undefined, limit: number): Commit[] {
  const end = last === undefined ? -1 : commits.findIndex((commit) => commit.id === last);
  return commits.slice(0, end === -1 ? limit : Math.min(end, limit));
}

const pairKey = (pair: Pair) => `${pair.from}\0${pair.to}`;

/** The first 8 characters of a commit id, which tangled.org resolves in a commit URL. */
const shortId = (commit: Commit) => commit.id.slice(0, 8);

function pairsDiff(before: Pair[], after: Pair[]) {
  const old = new Set(before.map(pairKey));
  const now = new Set(after.map(pairKey));
  const plain = ({ from, to }: Pair) => ({ from, to });
  return {
    added: after.filter((pair) => !old.has(pairKey(pair))).map(plain),
    removed: before.filter((pair) => !now.has(pairKey(pair))).map(plain),
  };
}

const moduleOf = (path: string) => path.split("/")[0];

function moduleSizes(facts: Facts) {
  const sizes = new Map<string, { lines: number; tests: number }>();
  for (const file of facts.files) {
    const size = sizes.get(moduleOf(file.path)) ?? { lines: 0, tests: 0 };
    size.lines += file.lines;
    size.tests += file.tests;
    sizes.set(moduleOf(file.path), size);
  }
  return sizes;
}

/** Compares the structure of two builds. */
export function diffFacts(before: Facts, after: Facts): FactsDiff {
  const oldLayers = new Map(before.imports.layers.map((layer) => [layer.name, layer.may_import]));
  const newLayers = new Map(after.imports.layers.map((layer) => [layer.name, layer.may_import]));
  const layers: FactsDiff["layers"] = [];
  for (const name of [...new Set([...oldLayers.keys(), ...newLayers.keys()])].sort()) {
    const old = oldLayers.get(name) ?? [];
    const now = newLayers.get(name) ?? [];
    const added = now.filter((target) => !old.includes(target));
    const removed = old.filter((target) => !now.includes(target));
    if (added.length > 0 || removed.length > 0) layers.push({ name, added, removed });
  }

  const oldFiles = new Set(before.files.map((file) => file.path));
  const newFiles = new Set(after.files.map((file) => file.path));

  const oldSizes = moduleSizes(before);
  const newSizes = moduleSizes(after);
  const modules: FactsDiff["modules"] = [];
  for (const name of [...new Set([...oldSizes.keys(), ...newSizes.keys()])].sort()) {
    const old = oldSizes.get(name) ?? { lines: 0, tests: 0 };
    const now = newSizes.get(name) ?? { lines: 0, tests: 0 };
    if (old.lines === now.lines && old.tests === now.tests) continue;
    modules.push({ name, lines: [old.lines, now.lines], tests: [old.tests, now.tests] });
  }

  return {
    links: pairsDiff(before.imports.links, after.imports.links),
    layers,
    exceptions: pairsDiff(before.imports.exceptions, after.imports.exceptions),
    files: {
      added: [...newFiles].filter((path) => !oldFiles.has(path)).sort(),
      removed: [...oldFiles].filter((path) => !newFiles.has(path)).sort(),
    },
    modules,
  };
}

/** Lists the structure changes as lines of text. */
export function diffLines(diff: FactsDiff): string[] {
  const lines: string[] = [];
  for (const link of diff.links.added) lines.push(`import added: ${link.from} -> ${link.to}`);
  for (const link of diff.links.removed) lines.push(`import removed: ${link.from} -> ${link.to}`);
  for (const layer of diff.layers) {
    if (layer.added.length > 0) lines.push(`${layer.name} may also import: ${layer.added.join(", ")}`);
    if (layer.removed.length > 0) lines.push(`${layer.name} may no longer import: ${layer.removed.join(", ")}`);
  }
  for (const pair of diff.exceptions.added) lines.push(`import exception added: ${pair.from} -> ${pair.to}`);
  for (const pair of diff.exceptions.removed) lines.push(`import exception removed: ${pair.from} -> ${pair.to}`);
  for (const path of diff.files.added) lines.push(`file added: ${path}`);
  for (const path of diff.files.removed) lines.push(`file removed: ${path}`);
  for (const module of diff.modules) {
    lines.push(
      `${module.name}: ${module.lines[0]} -> ${module.lines[1]} lines, ${module.tests[0]} -> ${module.tests[1]} in tests`,
    );
  }
  return lines;
}

/** Builds the model input for one digest, at most `limit` characters. Commit bodies are cut first. */
export function prompt(commits: Commit[], diff: FactsDiff, limit: number): string {
  const structure = diffLines(diff);
  const head = [
    "Structure changes:",
    ...(structure.length > 0 ? structure.map((line) => `- ${line}`) : ["- none"]),
    "",
    "Commits, newest first:",
  ].join("\n");
  const subjects = commits.map((commit) => `\n- ${shortId(commit)} ${commit.subject}`);
  let budget = limit - head.length - subjects.reduce((total, subject) => total + subject.length, 0);
  let text = head;
  for (const [index, commit] of commits.entries()) {
    text += subjects[index];
    const body = commit.body.trim().replace(/\n/g, "\n  ");
    if (body.length === 0 || budget <= 3) continue;
    const kept = body.length + 3 <= budget ? body : body.slice(0, budget - 4) + "…";
    text += `\n  ${kept}`;
    budget -= kept.length + 3;
  }
  return text.slice(0, limit);
}

/** Returns the text of a model reply in the chat completions shape or the plain response shape. */
export function replyText(output: Record<string, unknown>): string {
  const choices = output.choices as { message?: { content?: unknown } }[] | undefined;
  const text = choices?.[0]?.message?.content ?? output.response;
  if (typeof text !== "string" || text.trim().length === 0) throw new Error("no reply text in the model output");
  return text.trim();
}
