import { SvelteMap } from "svelte/reactivity";
import type { Part } from "$protocol";

/** A part with the parts it contains. */
export interface PartNode {
  /** Identifies the part in its body, from its id and the ids of the parts that contain it. */
  key: string;
  part: Part;
  /** Whether the user can fold the part. */
  foldable: boolean;
  children: PartNode[];
}

const MAX_DEPTH = 16;

function buildNodes(parts: Part[], parentKey: string, depth: number, inTabs: boolean): PartNode[] {
  if (depth >= MAX_DEPTH) return [];
  return parts.map((part, index) => {
    const name = part.id != null ? `#${part.id}` : `${index}`;
    const key = JSON.stringify([parentKey, name]);
    const isTabs = part.layout === "tabs";
    const children = part.parts?.length ? buildNodes(part.parts, key, depth + 1, isTabs) : [];
    const hides = Object.keys(part.bundle ?? {}).length > 0 || children.length > 0 || part.deferred != null;
    const foldable = !inTabs && canFold(part) && hides;
    return { key, part, foldable, children };
  });
}

/** Builds a keyed node tree from recursive parts. */
export function partTree(parts: Part[]): PartNode[] {
  return buildNodes(parts, "", 0, false);
}

/** The keys of all parts in a body, with nested parts. */
export function partKeys(parts: Part[]): Set<string> {
  const keys = new Set<string>();
  const pending = partTree(parts);
  for (let node = pending.pop(); node; node = pending.pop()) {
    keys.add(node.key);
    pending.push(...node.children);
  }
  return keys;
}

function canFold(part: Part): boolean {
  return part.fold != null && !!part.title?.text;
}

/** The parts of one body that the user opened or closed. */
export class Folds {
  readonly #chosen = new SvelteMap<string, boolean>();

  /** How many parts the user opened or closed. */
  get size() {
    return this.#chosen.size;
  }

  isOpen(node: PartNode): boolean {
    return this.#chosen.get(node.key) ?? node.part.fold !== "collapsed";
  }

  set(node: PartNode, open: boolean) {
    this.#chosen.set(node.key, open);
  }

  /** Drops the choices for parts that `parts` does not have. */
  retain(parts: Part[]) {
    if (this.#chosen.size === 0) return;
    const keys = partKeys(parts);
    for (const key of [...this.#chosen.keys()]) if (!keys.has(key)) this.#chosen.delete(key);
  }
}

/** Active tab selections for `layout = "tabs"` containers in one body. */
export class Tabs {
  readonly #selected = new SvelteMap<string, string>();

  /** How many containers have a selected tab. */
  get size() {
    return this.#selected.size;
  }

  active(containerKey: string, children: PartNode[]): PartNode | undefined {
    if (children.length === 0) return undefined;
    const saved = this.#selected.get(containerKey);
    if (saved != null) {
      const found = children.find((child) => child.key === saved);
      if (found) return found;
    }
    return children[0];
  }

  select(containerKey: string, childKey: string) {
    this.#selected.set(containerKey, childKey);
  }

  /** Drops selections for containers or tabs that `parts` no longer contain. */
  retain(parts: Part[]) {
    if (this.#selected.size === 0) return;
    const valid = new Map<string, Set<string>>();
    const pending = partTree(parts);
    for (let node = pending.pop(); node; node = pending.pop()) {
      if (node.part.layout === "tabs" && node.children.length > 0) {
        valid.set(node.key, new Set(node.children.map((child) => child.key)));
      }
      pending.push(...node.children);
    }
    for (const [containerKey, childKey] of [...this.#selected.entries()]) {
      if (!valid.get(containerKey)?.has(childKey)) this.#selected.delete(containerKey);
    }
  }
}
