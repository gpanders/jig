export const repo = "https://tangled.org/gpanders.com/jig";

/** The URL of a path under src/ at `commit`, and of one line of it when `line` is given. */
export const blobAt = (commit: string, path: string, line?: number) =>
  `${repo}/blob/${commit}/src/${path}${line === undefined ? "" : `#L${line}`}`;

/** The URL of a file in the repository at `commit`. */
export const fileAt = (commit: string, path: string) => `${repo}/blob/${commit}/${path}`;

/** The URL of a directory under src/ at `commit`. */
export const treeAt = (commit: string, path: string) => `${repo}/tree/${commit}/src/${path}`;

/** The URL of a commit. */
export const commitAt = (commit: string) => `${repo}/commit/${commit}`;
