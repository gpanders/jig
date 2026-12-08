import site from "../.svelte-kit/cloudflare/worker/index.js";

export { Digest } from "./digest.ts";

export default {
  fetch: site.fetch,
  async scheduled(controller, env) {
    const date = new Date(controller.scheduledTime).toISOString().slice(0, 10);
    const existing = await env.DIGEST.get(date).catch(() => undefined);
    if (existing) return;
    await env.DIGEST.create({ id: date, params: { date } });
  },
} satisfies ExportedHandler<Env>;
