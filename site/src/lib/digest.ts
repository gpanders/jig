import { repo } from "./links.ts";
import type { Facts } from "./map.ts";

/** A commit on master. */
export type Commit = { id: string; date: string; subject: string; body: string };

export type HistoryCommit = Commit & { parents: string[] };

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
export type IndexEntry = { date: string; commits: number; summary?: string };

/** The state that the next digest starts from. */
export type Last = { commit: string; facts: Facts };

export const system = [
  "You summarize one day of changes to jig as a set of release notes, a coding agent harness written in Zig.",
  "Write for a maintainer who did not read the commits.",
  "Start with one plain-text sentence of at most 30 words that describes the most important changes. It appears in the Changes index. Do not use Markdown, links, or a heading in this sentence.",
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

/** Returns the deployed commits outside the previous tip’s ancestry, in log order. */
export function newCommits(commits: HistoryCommit[], last: string | undefined): HistoryCommit[] {
  if (last === undefined) return commits;
  if (commits[0]?.id === last) return [];

  const parents = new Map(commits.map((commit) => [commit.id, commit.parents]));
  const seen = new Set<string>();
  const pending = [last];
  while (pending.length > 0) {
    const id = pending.pop()!;
    if (seen.has(id)) continue;
    const ancestors = parents.get(id);
    if (ancestors === undefined) throw new Error(`deployed history is missing commit ${id}`);
    seen.add(id);
    for (const parent of ancestors) pending.push(parent);
  }
  return commits.filter((commit) => !seen.has(commit.id));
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

export function* batchInputs(parts: Iterable<string>, limit: number): Generator<string> {
  let batch = "";
  for (const part of parts) {
    if (part.length > limit) throw new Error("digest input exceeds the batch size");
    if (batch.length + 2 + part.length > limit && batch) {
      yield batch;
      batch = "";
    }
    batch = batch ? `${batch}\n\n${part}` : part;
  }
  if (batch) yield batch;
}

function* inputParts(label: string, text: string, limit: number): Generator<string> {
  const length = limit - label.length;
  if (length < 2) throw new Error("digest input limit is too small");
  let start = 0;
  do {
    let end = Math.min(start + length, text.length);
    if (end < text.length && /[\uDC00-\uDFFF]/.test(text[end])) end -= 1;
    yield label + text.slice(start, end);
    start = end;
  } while (start < text.length);
}

function* digestParts(commits: Commit[], diff: FactsDiff, limit: number): Generator<string> {
  for (const line of diffLines(diff)) yield* inputParts("Structure change: ", line, limit);
  for (const commit of commits) {
    const text = commit.body ? `${commit.subject}\n${commit.body}` : commit.subject;
    yield* inputParts(`- ${shortId(commit)} `, text, limit);
  }
}

/** Batches the complete commit messages and structure changes for the model. */
export function prompts(commits: Commit[], diff: FactsDiff, limit: number): Generator<string> {
  return batchInputs(digestParts(commits, diff, limit), limit);
}

const sentences = new Intl.Segmenter("en", { granularity: "sentence" });

/** Returns the opening sentence of a digest. */
export function digestSentence(summary: string): string {
  const paragraph = summary.trim().split(/\r?\n\s*\r?\n/, 1)[0];
  const sentence = sentences.segment(paragraph).containing(0)?.segment ?? "";
  return sentence.replace(/\s+/g, " ").trim();
}

/** Returns the text of a model reply in the chat completions shape or the plain response shape. */
export function replyText(output: Record<string, unknown>): string {
  const choice = (output.choices as { message?: { content?: unknown }; finish_reason?: string }[] | undefined)?.[0];
  if (choice?.finish_reason === "length" || choice?.finish_reason === "content_filter") {
    throw new Error("incomplete digest model output");
  }
  const text = choice?.message?.content ?? output.response;
  if (typeof text !== "string" || text.trim().length === 0) throw new Error("no reply text in the model output");
  return text.trim();
}
