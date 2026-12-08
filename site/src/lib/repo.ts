import { blobAt, treeAt } from "./links.ts";

export { repo } from "./links.ts";
export const commit = __COMMIT__;

/** The URL of a path under src/ at the commit the site was built from. */
export const blob = (path: string) => blobAt(commit, path);

/** The URL of a directory under src/ at the commit the site was built from. */
export const tree = (path: string) => treeAt(commit, path);
