import assert from "node:assert/strict";
import { test } from "node:test";
import { cacheHit, sumUsage } from "../src/usage.ts";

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
