export const repo = "https://tangled.org/gpanders.com/jig";
export const commit = __COMMIT__;

/** The URL of a path under src/ at the commit the site was built from. */
export const blob = (path: string) => `${repo}/blob/${commit}/src/${path}`;

/** The URL of a directory under src/ at the commit the site was built from. */
export const tree = (path: string) => `${repo}/tree/${commit}/src/${path}`;
