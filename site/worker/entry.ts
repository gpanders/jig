import site from "../.svelte-kit/cloudflare/worker/index.js";

import { serveMarkdown } from "./markdown.ts";

export { Digest } from "./digest.ts";

export default {
  fetch: (request, env, ctx) => serveMarkdown(request, env.ASSETS, (forwarded) => site.fetch(forwarded, env, ctx)),
  async scheduled(controller, env) {
    const date = new Date(controller.scheduledTime).toISOString().slice(0, 10);
    const existing = await env.DIGEST.get(date).catch(() => undefined);
    if (existing) return;
    await env.DIGEST.create({ id: date, params: { date } });
  },
} satisfies ExportedHandler<Env>;
