import assert from "node:assert/strict";
import { test } from "node:test";
import { Fade, FADE_MS, SPREAD_MS } from "../src/transcript/fade.ts";

test("the words of an update start to fade in one after another", () => {
  const fade = new Fade();
  assert.equal(fade.grow(100, 0, false), false);
  assert.equal(fade.grow(120, 1000, true), true);
  assert.equal(fade.start, 100);
  assert.deepEqual([99, 100, 110].map((offset) => fade.delay(offset, 1000)), [null, 0, SPREAD_MS / 2]);
});

test("a later update continues the fade of earlier words", () => {
  const fade = new Fade();
  fade.grow(10, 1000, true);
  fade.grow(20, 1060, true);
  assert.deepEqual([0, 10].map((offset) => fade.delay(offset, 1060)), [-60, 0]);
  assert.equal(fade.grow(20, 1000 + FADE_MS + SPREAD_MS, false), true);
  assert.equal(fade.start, 10);
  assert.equal(fade.grow(20, 1060 + FADE_MS + SPREAD_MS, false), false);
});

test("text that shows at once does not fade in", () => {
  const fade = new Fade();
  assert.equal(fade.grow(500, 0, false), false);
  assert.equal(fade.delay(400, 0), null);
});
