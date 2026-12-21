import assert from "node:assert/strict";
import { test } from "node:test";
import { cacheHit, contextMeter, sumUsage } from "../src/usage.ts";

test("cache hit is the share of prompt tokens read from a cache", () => {
  assert.equal(cacheHit({ input: 500, output: 50, cache_read: 400, cache_write: 100 }), 0.4);
});

test("cache hit is null without prompt tokens", () => {
  assert.equal(cacheHit({ input: 0, output: 10, cache_read: 0, cache_write: 0 }), null);
});

test("usage of every model sums to one total", () => {
  assert.deepEqual(
    sumUsage({
      "a/one": { input: 1, output: 2, cache_read: 3, cache_write: 4 },
      "b/two": { input: 10, output: 20, cache_read: 30, cache_write: 40 },
    }),
    { input: 11, output: 22, cache_read: 33, cache_write: 44 },
  );
});

test("context meter returns null without a positive context window", () => {
  assert.equal(contextMeter(null), null);
  assert.equal(contextMeter({ context_tokens: 100, context_window: 0 }), null);
});

test("context meter computes clamped fill, severity level, and tooltip text", () => {
  assert.deepEqual(contextMeter({ context_tokens: 0, context_window: 200_000 }), {
    percent: 0,
    fill: 0,
    level: "normal",
    title: "Context: 0% (0k of 200k tokens)",
  });
  assert.deepEqual(contextMeter({ context_tokens: 500, context_window: 200_000 }), {
    percent: 0,
    fill: 4,
    level: "normal",
    title: "Context: 0% (1k of 200k tokens)",
  });
  assert.deepEqual(contextMeter({ context_tokens: 100_000, context_window: 200_000 }), {
    percent: 50,
    fill: 50,
    level: "normal",
    title: "Context: 50% (100k of 200k tokens)",
  });
  assert.deepEqual(contextMeter({ context_tokens: 150_000, context_window: 200_000 }), {
    percent: 75,
    fill: 75,
    level: "warning",
    title: "Context: 75% (150k of 200k tokens)",
  });
  assert.deepEqual(contextMeter({ context_tokens: 190_000, context_window: 200_000 }), {
    percent: 95,
    fill: 95,
    level: "error",
    title: "Context: 95% (190k of 200k tokens)",
  });
  assert.deepEqual(contextMeter({ context_tokens: 250_000, context_window: 200_000 }), {
    percent: 100,
    fill: 100,
    level: "error",
    title: "Context: 100% (250k of 200k tokens)",
  });
});
