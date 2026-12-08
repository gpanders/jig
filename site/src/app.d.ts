declare const __COMMIT__: string;

declare module "$facts" {
  import type { Facts } from "#lib/map.ts";
  const facts: Facts;
  export default facts;
}

declare module "$pages" {
  import type { Pages } from "#lib/pages.ts";
  const pages: Pages;
  export default pages;
}

declare module "$commits" {
  import type { Commit } from "#lib/digest.ts";
  const commits: Commit[];
  export default commits;
}

declare module "cloudflare:workers" {
  export const env: {
    DIGESTS: { get<T>(key: string, type: "json"): Promise<T | null> };
  };
}
