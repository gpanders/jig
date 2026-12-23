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

/** Nests the flat parts of a body by level. */
export function partTree(parts: Part[]): PartNode[] {
  const roots: PartNode[] = [];
  const open: { level: number; node: PartNode }[] = [];
  for (const part of parts) {
    const level = part.level ?? 0;
    while (open.length > 0 && open[open.length - 1].level >= level) open.pop();
    const parent = open[open.length - 1]?.node;
    const siblings = parent?.children ?? roots;
    const name = part.id != null ? `#${part.id}` : `${siblings.length}`;
    const node: PartNode = {
      key: JSON.stringify([parent?.key ?? "", name]),
      part,
      foldable: canFold(part) && Object.keys(part.bundle ?? {}).length > 0,
      children: [],
    };
    if (parent && canFold(parent.part)) parent.foldable = true;
    siblings.push(node);
    open.push({ level, node });
  }
  return roots;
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
