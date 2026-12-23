declare const __COMMIT__: string;

declare module "$facts" {
  import type { Facts } from "#lib/map.ts";
  import type { Protocol } from "#lib/protocol.ts";
  const facts: Facts & { protocol: Protocol };
  export default facts;
}

declare module "$pages" {
  import type { Pages } from "#lib/pages.ts";
  const pages: Pages;
  export default pages;
}

declare module "$pages-nav" {
  import type { Heading } from "#lib/pages.ts";
  const pages: { sections: { slug: string; title: string; headings: Heading[] }[] };
  export default pages;
}

declare module "$docs" {
  import type { Docs } from "#lib/pages.ts";
  const docs: Docs;
  export default docs;
}

declare module "$docs-nav" {
  import type { Heading } from "#lib/pages.ts";
  const docs: { intro: { headings: Heading[] }; pages: { slug: string; title: string; headings: Heading[] }[] };
  export default docs;
}

declare module "$markdown" {
  const markdown: Record<string, string>;
  export default markdown;
}

declare module "$commits" {
  import type { HistoryCommit } from "#lib/digest.ts";
  const commits: HistoryCommit[];
  export default commits;
}

declare module "$machine" {
  import type { Graph, Layout } from "#lib/machine.ts";
  const machine: { graph: Graph; layout: Layout; events: string[] };
  export default machine;
}

declare module "$agentWasm?url" {
  const url: string;
  export default url;
}

declare module "$outboxWasm?url" {
  const url: string;
  export default url;
}

declare module "$treeWasm?url" {
  const url: string;
  export default url;
}

declare module "$journalWasm?url" {
  const url: string;
  export default url;
}

declare module "cloudflare:workers" {
  export const env: {
    DIGESTS: {
      get<T>(key: string, type: "json"): Promise<T | null>;
      get<T>(keys: string[], type: "json"): Promise<Map<string, T | null>>;
      put(key: string, value: string): Promise<void>;
      list(options: { prefix: string; cursor?: string }): Promise<
        { keys: { name: string }[] } & ({ list_complete: true } | { list_complete: false; cursor: string })
      >;
    };
  };
}
