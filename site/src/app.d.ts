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
