declare const __COMMIT__: string;

declare module "$facts" {
  import type { Facts } from "#lib/map.ts";
  const facts: Facts;
  export default facts;
}
