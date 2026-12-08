import { readFileSync, writeFileSync } from "node:fs";

const path = ".svelte-kit/cloudflare/worker/wrangler.json";
const config = JSON.parse(readFileSync(path, "utf8"));
config.main = "../../../worker/entry.ts";
config.no_bundle = false;
writeFileSync(path, JSON.stringify(config, null, 2));
