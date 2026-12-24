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

function buildNodes(parts: Part[], parentKey: string, depth: number): PartNode[] {
  if (depth >= MAX_DEPTH) return [];
  return parts.map((part, index) => {
    const name = part.id != null ? `#${part.id}` : `${index}`;
    const key = JSON.stringify([parentKey, name]);
    const children = part.parts?.length ? buildNodes(part.parts, key, depth + 1) : [];
    const foldable = canFold(part) && (Object.keys(part.bundle ?? {}).length > 0 || children.length > 0);
    return { key, part, foldable, children };
  });
}

/** Builds a keyed node tree from recursive parts. */
export function partTree(parts: Part[]): PartNode[] {
  return buildNodes(parts, "", 0);
}

function canFold(part: Part): boolean {
  return part.fold != null && !!part.title?.text;
}

/** The parts of one body that the user opened or closed. */
export class Folds {
  readonly #chosen = new SvelteMap<string, boolean>();

  isOpen(node: PartNode): boolean {
    return this.#chosen.get(node.key) ?? node.part.fold !== "collapsed";
  }

  set(node: PartNode, open: boolean) {
    this.#chosen.set(node.key, open);
  }

  /** Drops the choices for parts that `parts` does not have. */
  retain(parts: Part[]) {
    if (this.#chosen.size === 0) return;
    const keys = new Set<string>();
    const pending = partTree(parts);
    for (let node = pending.pop(); node; node = pending.pop()) {
      keys.add(node.key);
      pending.push(...node.children);
    }
    for (const key of [...this.#chosen.keys()]) if (!keys.has(key)) this.#chosen.delete(key);
  }
}
